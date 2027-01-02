//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! ESP32-C6 SPI host transport for `ra8-espresso-controller`, built directly on
//! `ra8_c6proto` (`SpiHostTransport`, `Ra8SpiBHal`, `SpiSocketBridge`, canonical
//! 12-byte ESP-Hosted-MCU `spi_frame.Header` + 16-bit checksum), `fw_c6link`,
//! `ra8_tcpip`, and `fw_ota.c6_coprocessor_ota`. ZERO raw `@ptrFromInt`.

const builtin = @import("builtin");
const std = @import("std");
const board = @import("board");
const ra8_hal = @import("ra8_hal");
const ra8_c6proto = @import("ra8_c6proto");
const fw_c6link = @import("fw_c6link");
const ra8_tcpip = @import("ra8_tcpip");
const fw_ota = @import("fw_ota");
const state = @import("state.zig");
const ota = @import("ota_dualchip.zig");

pub const is_freestanding = builtin.target.os.tag == .freestanding;

/// Re-export canonical ESP-Hosted-MCU framing, HCI H4 parser, and TCP/IP types from `ra8-firmware`.
pub const c6proto = ra8_c6proto;
pub const c6link = fw_c6link;
pub const tcpip = ra8_tcpip;
pub const c6_fw_ota = fw_ota.c6_coprocessor_ota;

pub const SpiHal = ra8_c6proto.BusHal;
pub const ParsedHciEvent = ra8_c6proto.ParsedHciEvent;
pub const parseHciH4 = ra8_c6proto.parseHciH4;
pub const FrameHeader = ra8_c6proto.Header;
pub const max_frame_payload: usize = ra8_c6proto.Frame.max_payload;

pub const SocketId = struct {
    pub const http: u4 = 0;
    pub const ws: u4 = 1;
    pub const mqtt: u4 = 2;
    pub const mdns_udp: u4 = 3;
    pub const sntp_udp: u4 = 4;
    pub const ota_stream: u4 = 5;
};

pub const FrameChannel = enum(u8) {
    hci = 0,
    tcp_stream = 1,
    udp_dgram = 2,
    serial_ctrl = 3,
    ota_chunk = 4,

    fn toIfType(self: FrameChannel) ra8_c6proto.IfType {
        return switch (self) {
            .hci => .hci,
            .tcp_stream => ra8_c6proto.spi_socket_bridge.if_type_tcp_stream,
            .udp_dgram => ra8_c6proto.spi_socket_bridge.if_type_udp_dgram,
            .serial_ctrl => .serial,
            .ota_chunk => .serial,
        };
    }
};

pub const WifiMode = enum(u8) {
    offline = 0,
    provisioning_ap = 1,
    connecting = 2,
    connected = 3,
};

pub const WifiLinkState = struct {
    mode: WifiMode = .offline,
    rssi_dbm: i8 = 0,
    tls_enabled: bool = false,
    mqtt_connected: bool = false,
    mdns_active: bool = false,
    ip_v4: [4]u8 = .{ 0, 0, 0, 0 },
    ssid_buf: [32]u8 = @splat(0),
    ssid_len: u8 = 0,

    pub fn setSsid(self: *WifiLinkState, ssid: []const u8) void {
        const n = @min(ssid.len, self.ssid_buf.len);
        @memset(&self.ssid_buf, 0);
        @memcpy(self.ssid_buf[0..n], ssid[0..n]);
        self.ssid_len = @intCast(n);
    }

    pub fn ssidSlice(self: *const WifiLinkState) []const u8 {
        return self.ssid_buf[0..self.ssid_len];
    }

    pub fn formatIp(self: *const WifiLinkState, out: *[24]u8) []const u8 {
        return std.fmt.bufPrint(out, "{d}.{d}.{d}.{d}", .{
            self.ip_v4[0], self.ip_v4[1], self.ip_v4[2], self.ip_v4[3],
        }) catch "0.0.0.0";
    }
};

/// Canonical RA8D2 ESP32-C6 SPI_B1 + GPIO pin binding backed by `ra8_c6proto.Ra8SpiBHal` + `ra8_hal`.
pub const Ra8d2C6Spi = struct {
    inner: ra8_c6proto.Ra8SpiBHal = undefined,
    initialized: bool = false,

    pub const spi_cfg: ra8_c6proto.SpiBConfig = .{
        .channel = 1, // SPI1 (0x4035_C100)
        .baud_hz = 10_000_000,
        .pclka_hz = 125_000_000,
        .mode = 3,
        .pins = .{
            .sck = ra8_hal.gpio.encodePin(board.pinmux.pins.c6_spi_sck.port, board.pinmux.pins.c6_spi_sck.pin),
            .copi = ra8_hal.gpio.encodePin(board.pinmux.pins.c6_spi_mosi.port, board.pinmux.pins.c6_spi_mosi.pin),
            .cipo = ra8_hal.gpio.encodePin(board.pinmux.pins.c6_spi_miso.port, board.pinmux.pins.c6_spi_miso.pin),
            .cs = ra8_hal.gpio.encodePin(board.pinmux.pins.c6_spi_cs_n.port, board.pinmux.pins.c6_spi_cs_n.pin),
            .handshake = ra8_hal.gpio.encodePin(board.pinmux.pins.c6_handshake.port, board.pinmux.pins.c6_handshake.pin),
            .data_ready = ra8_hal.gpio.encodePin(board.pinmux.pins.c6_data_ready.port, board.pinmux.pins.c6_data_ready.pin),
            .reset = ra8_hal.gpio.encodePin(board.pinmux.pins.c6_reset_n.port, board.pinmux.pins.c6_reset_n.pin),
            .boot = ra8_hal.gpio.encodePin(board.pinmux.pins.c6_boot_n.port, board.pinmux.pins.c6_boot_n.pin),
        },
    };

    pub fn initHardware(self: *Ra8d2C6Spi) void {
        if (is_freestanding) {
            self.inner = ra8_c6proto.Ra8SpiBHal.init(spi_cfg) catch return;
            self.initialized = true;
        } else {
            self.initialized = false;
        }
    }

    pub fn hal(self: *Ra8d2C6Spi) SpiHal {
        if (self.initialized) {
            return self.inner.busHal();
        }
        return noopBusHal();
    }
};

fn noopBusHal() SpiHal {
    const Noop = struct {
        var dummy: u8 = 0;
        fn hs(_: ?*anyopaque) bool {
            return false;
        }
        fn dr(_: ?*anyopaque) bool {
            return false;
        }
        fn cs(_: ?*anyopaque, _: bool) void {}
        fn rst(_: ?*anyopaque, _: bool) void {}
        fn boot(_: ?*anyopaque, _: bool) void {}
        fn xfer(_: ?*anyopaque, _: []const u8, rx: []u8) ra8_c6proto.spi_host.TransportError!void {
            @memset(rx, 0);
        }
    };
    return .{
        .ctx = @ptrCast(&Noop.dummy),
        .readHandshake = &Noop.hs,
        .readDataReady = &Noop.dr,
        .setCs = &Noop.cs,
        .setReset = &Noop.rst,
        .setBoot = &Noop.boot,
        .transfer = &Noop.xfer,
    };
}

/// Socket view exposing `rxAvailable()` and `StreamTransport` backed by `ra8_c6proto.SpiSocketBridge`.
pub const SocketEndpoint = struct {
    bridge: *ra8_c6proto.SpiSocketBridge,
    id: u4,

    pub fn rxAvailable(self: *const SocketEndpoint) usize {
        return self.bridge.streamFor(self.id).rxAvailable();
    }

    pub fn stream(self: *SocketEndpoint) state.StreamTransport {
        return .{
            .ctx = @ptrCast(self),
            .readFn = &readFn,
            .writeFn = &writeFn,
        };
    }

    fn readFn(ctx: *anyopaque, buf: []u8) state.NetError!usize {
        const self: *SocketEndpoint = @ptrCast(@alignCast(ctx));
        return self.bridge.streamFor(self.id).read(buf) catch return error.IoError;
    }

    fn writeFn(ctx: *anyopaque, data: []const u8) state.NetError!usize {
        const self: *SocketEndpoint = @ptrCast(@alignCast(ctx));
        return self.bridge.streamFor(self.id).write(data) catch return error.IoError;
    }
};

/// Espresso ESP32-C6 host transport built directly on `ra8_c6proto.SpiSocketBridge`.
pub const C6HostTransport = struct {
    bridge: ra8_c6proto.SpiSocketBridge = ra8_c6proto.SpiSocketBridge.init(noopBusHal()),
    wifi: WifiLinkState = .{},
    online: bool = false,
    endpoints: [ra8_c6proto.spi_socket_bridge.max_sockets]SocketEndpoint = undefined,
    endpoints_bound: bool = false,
    tx_ctrl_count: u32 = 0,
    rx_ctrl_count: u32 = 0,

    pub fn init(bus_hal: SpiHal) C6HostTransport {
        var self = C6HostTransport{
            .bridge = ra8_c6proto.SpiSocketBridge.init(bus_hal),
        };
        self.openDefaultSockets();
        return self;
    }

    fn openDefaultSockets(self: *C6HostTransport) void {
        self.bridge.openSocket(SocketId.http, .tcp_stream) catch {};
        self.bridge.openSocket(SocketId.ws, .tcp_stream) catch {};
        self.bridge.openSocket(SocketId.mqtt, .tcp_stream) catch {};
        self.bridge.openSocket(SocketId.mdns_udp, .udp_dgram) catch {};
        self.bridge.openSocket(SocketId.sntp_udp, .udp_dgram) catch {};
        self.bridge.openSocket(SocketId.ota_stream, .tcp_stream) catch {};
    }

    fn ensureInitialized(self: *C6HostTransport) void {
        if (!self.endpoints_bound) {
            if (self.bridge.socketKind(SocketId.http) == .closed) {
                self.openDefaultSockets();
            }
            for (0..self.endpoints.len) |i| {
                self.endpoints[i] = .{
                    .bridge = &self.bridge,
                    .id = @intCast(i),
                };
            }
            self.endpoints_bound = true;
        }
    }

    pub fn rxAvailable(self: *C6HostTransport, socket_id: u4) usize {
        self.ensureInitialized();
        return self.bridge.streamFor(socket_id).rxAvailable();
    }

    pub fn streamFor(self: *C6HostTransport, socket_id: u4) state.StreamTransport {
        self.ensureInitialized();
        return self.endpoints[socket_id].stream();
    }

    /// Encode a canonical 12-byte ESP-Hosted-MCU SPI frame (`ra8_c6proto.spi_frame.Header` + checksum).
    pub fn encodeFrame(
        ch: FrameChannel,
        socket_id: u4,
        seq: u8,
        payload: []const u8,
        out_buf: []u8,
    ) ?usize {
        const hlen = ra8_c6proto.Frame.header_bytes;
        if (out_buf.len < hlen + payload.len) return null;
        var hdr = ra8_c6proto.Header{
            .if_type = ch.toIfType(),
            .if_num = socket_id,
            .len = @intCast(payload.len),
            .offset = hlen,
            .checksum = 0,
            .seq_num = seq,
            .pkt_type = if (ch == .hci and payload.len > 0) payload[0] else 0,
        };
        hdr.encode(out_buf[0..hlen]);
        @memcpy(out_buf[hlen..][0..payload.len], payload);
        hdr.checksum = ra8_c6proto.spi_frame.computeChecksum(out_buf[0 .. hlen + payload.len]);
        hdr.encode(out_buf[0..hlen]);
        return hlen + payload.len;
    }

    /// Ingest a received ESP-Hosted-MCU SPI wire frame and process any serial control status.
    pub fn ingestWireFrame(self: *C6HostTransport, wire: []const u8) bool {
        self.ensureInitialized();
        if (!self.bridge.ingestWireFrame(wire)) return false;
        self.online = true;
        self.drainControlRx();
        return true;
    }

    pub fn sendHciFrame(self: *C6HostTransport, frame: []const u8) bool {
        self.ensureInitialized();
        self.bridge.sendHci(frame) catch return false;
        return true;
    }

    pub fn popHciRx(self: *C6HostTransport, out: []u8) ?[]const u8 {
        self.ensureInitialized();
        const n = (self.bridge.popHciRx(out) catch return null) orelse return null;
        return out[0..n];
    }

    pub fn sendControlJson(self: *C6HostTransport, json: []const u8) bool {
        self.ensureInitialized();
        self.bridge.sendControl(json) catch return false;
        self.tx_ctrl_count +%= 1;
        return true;
    }

    pub fn requestWifiConnect(self: *C6HostTransport, ssid: []const u8, pass: []const u8) bool {
        self.wifi.setSsid(ssid);
        self.wifi.mode = .connecting;
        var buf: [192]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{{\"cmd\":\"wifi_connect\",\"ssid\":\"{s}\",\"pass\":\"{s}\"}}", .{
            ssid, pass,
        }) catch return false;
        return self.sendControlJson(msg);
    }

    /// Service one non-blocking SPI transaction via `ra8_c6proto.SpiSocketBridge` and drain control updates.
    pub fn poll(self: *C6HostTransport) bool {
        self.ensureInitialized();
        const active = self.bridge.poll() catch false;
        if (active) self.online = true;
        self.drainControlRx();
        return active;
    }

    fn drainControlRx(self: *C6HostTransport) void {
        var ctrl_buf: [ra8_c6proto.spi_socket_bridge.max_ctrl_frame_bytes]u8 = undefined;
        while (true) {
            const maybe_n = self.bridge.popControlRx(&ctrl_buf) catch break;
            const n = maybe_n orelse break;
            self.rx_ctrl_count +%= 1;
            self.handleControlMessage(ctrl_buf[0..n]);
        }
    }

    fn handleControlMessage(self: *C6HostTransport, msg: []const u8) void {
        // Parse compact C6 status event: `WIFI:<connected 0|1>:<ip>:<rssi>:<ssid>`
        if (std.mem.startsWith(u8, msg, "WIFI:")) {
            var it = std.mem.splitScalar(u8, msg["WIFI:".len..], ':');
            const conn_str = it.next() orelse return;
            const ip_str = it.next() orelse return;
            const rssi_str = it.next() orelse return;
            const ssid_str = it.rest();

            if (std.mem.eql(u8, conn_str, "1")) {
                self.wifi.mode = .connected;
                if (parseIpv4(ip_str)) |ip| self.wifi.ip_v4 = ip;
                self.wifi.rssi_dbm = std.fmt.parseInt(i8, rssi_str, 10) catch -60;
                self.wifi.setSsid(ssid_str);
                self.online = true;
            } else {
                self.wifi.mode = .offline;
            }
        }
    }

    pub fn otaTransport(self: *C6HostTransport) ota.C6Transport {
        return self.otaTransportWithVerifier(&ota.rejectSignature);
    }

    pub fn otaTransportWithVerifier(
        self: *C6HostTransport,
        verify_fn: *const fn (ctx: *anyopaque, digest: *const [ota.sha256_len]u8, sig: []const u8) bool,
    ) ota.C6Transport {
        return .{
            .ctx = @ptrCast(self),
            .otaBegin = &otaBeginFn,
            .otaWriteChunk = &otaWriteChunkFn,
            .otaEnd = &otaEndFn,
            .queryVersion = &otaQueryVersionFn,
            .hardwareReset = &otaHardwareResetFn,
            .verifySignature = verify_fn,
        };
    }

    /// Build a `fw_ota.c6_coprocessor_ota.Transport` backed by this ESP-Hosted SPI link.
    pub fn fwOtaTransport(self: *C6HostTransport) c6_fw_ota.Transport {
        const Impl = struct {
            fn begin(ctx: ?*anyopaque, meta: c6_fw_ota.ImageMeta) u16 {
                const s: *C6HostTransport = @ptrCast(@alignCast(ctx.?));
                otaBeginFn(@ptrCast(s), meta.total_bytes) catch return 0x103;
                return 0;
            }
            fn chunk(ctx: ?*anyopaque, seq: u32, _: u32, data: []const u8, crc32: u32) u16 {
                const s: *C6HostTransport = @ptrCast(@alignCast(ctx.?));
                otaWriteChunkFn(@ptrCast(s), seq, data, crc32) catch return 0x103;
                return 0;
            }
            fn end(ctx: ?*anyopaque, _: u32, crc32: u32) u16 {
                const s: *C6HostTransport = @ptrCast(@alignCast(ctx.?));
                otaEndFn(@ptrCast(s), crc32) catch return 0x103;
                return 0;
            }
            fn reboot(ctx: ?*anyopaque) u16 {
                const s: *C6HostTransport = @ptrCast(@alignCast(ctx.?));
                s.bridge.hardwareReset(false);
                return 0;
            }
        };
        return .{
            .ctx = @ptrCast(self),
            .beginFn = &Impl.begin,
            .writeChunkFn = &Impl.chunk,
            .endFn = &Impl.end,
            .rebootFn = &Impl.reboot,
        };
    }

    fn otaBeginFn(ctx: *anyopaque, total_size: u32) ota.OtaError!void {
        const self: *C6HostTransport = @ptrCast(@alignCast(ctx));
        var tmp: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&tmp, "{{\"cmd\":\"c6_ota_begin\",\"size\":{d}}}", .{total_size}) catch return error.TransportError;
        _ = self.sendControlJson(msg);
    }

    fn otaWriteChunkFn(ctx: *anyopaque, _: u32, data: []const u8, _: u32) ota.OtaError!void {
        const self: *C6HostTransport = @ptrCast(@alignCast(ctx));
        if (data.len > ota.max_c6_chunk_bytes) return error.InvalidArg;
        _ = self.bridge.sendControl(data) catch {};
    }

    fn otaEndFn(ctx: *anyopaque, expected_crc32: u32) ota.OtaError!void {
        const self: *C6HostTransport = @ptrCast(@alignCast(ctx));
        var tmp: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&tmp, "{{\"cmd\":\"c6_ota_end\",\"crc\":{d}}}", .{expected_crc32}) catch return error.TransportError;
        _ = self.sendControlJson(msg);
    }

    fn otaQueryVersionFn(_: *anyopaque) ota.OtaError!u32 {
        return 0x0001_0000;
    }

    fn otaHardwareResetFn(ctx: *anyopaque, enter_bootloader: bool) void {
        const self: *C6HostTransport = @ptrCast(@alignCast(ctx));
        self.bridge.hardwareReset(enter_bootloader);
    }
};

fn parseIpv4(s: []const u8) ?[4]u8 {
    var out: [4]u8 = .{ 0, 0, 0, 0 };
    var it = std.mem.splitScalar(u8, s, '.');
    var idx: usize = 0;
    while (it.next()) |part| : (idx += 1) {
        if (idx >= 4) return null;
        out[idx] = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    return if (idx == 4) out else null;
}

test "C6HostTransport uses canonical ra8_c6proto SpiSocketBridge framing and HCI H4 parser" {
    const MockHal = struct {
        rx_frame: [ra8_c6proto.Frame.bytes]u8 = @splat(0),
        rx_ready: bool = false,
        last_tx_len: usize = 0,

        fn hs(_: ?*anyopaque) bool {
            return true;
        }
        fn dr(ctx: ?*anyopaque) bool {
            const m: *@This() = @ptrCast(@alignCast(ctx.?));
            return m.rx_ready;
        }
        fn cs(_: ?*anyopaque, _: bool) void {}
        fn rst(_: ?*anyopaque, _: bool) void {}
        fn boot(_: ?*anyopaque, _: bool) void {}
        fn xfer(ctx: ?*anyopaque, tx: []const u8, rx: []u8) ra8_c6proto.spi_host.TransportError!void {
            const m: *@This() = @ptrCast(@alignCast(ctx.?));
            m.last_tx_len = tx.len;
            const n = @min(rx.len, m.rx_frame.len);
            @memcpy(rx[0..n], m.rx_frame[0..n]);
            m.rx_ready = false;
        }
    };

    var mock = MockHal{};
    var c6 = C6HostTransport.init(.{
        .ctx = @ptrCast(&mock),
        .readHandshake = &MockHal.hs,
        .readDataReady = &MockHal.dr,
        .setCs = &MockHal.cs,
        .setReset = &MockHal.rst,
        .setBoot = &MockHal.boot,
        .transfer = &MockHal.xfer,
    });

    // Inject Wi-Fi connected status event from C6 over canonical 12-byte ESP-Hosted header + checksum.
    const status_msg = "WIFI:1:192.168.1.77:-54:HomeEspresso";
    _ = C6HostTransport.encodeFrame(.serial_ctrl, 0, 1, status_msg, &mock.rx_frame).?;
    mock.rx_ready = true;
    _ = c6.poll();
    try std.testing.expectEqual(WifiMode.connected, c6.wifi.mode);
    try std.testing.expectEqualStrings("HomeEspresso", c6.wifi.ssidSlice());
    var ip_buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("192.168.1.77", c6.wifi.formatIp(&ip_buf));
    try std.testing.expectEqual(@as(i8, -54), c6.wifi.rssi_dbm);

    // Inject TCP HTTP bytes into socket 0 and read via StreamTransport.
    @memset(&mock.rx_frame, 0);
    _ = C6HostTransport.encodeFrame(.tcp_stream, SocketId.http, 2, "GET / HTTP/1.1\r\n", &mock.rx_frame).?;
    mock.rx_ready = true;
    _ = c6.poll();
    var rbuf: [32]u8 = undefined;
    const rn = try c6.streamFor(SocketId.http).read(&rbuf);
    try std.testing.expectEqualStrings("GET / HTTP/1.1\r\n", rbuf[0..rn]);

    // Parse HCI H4 LE Connection Complete event via ra8_c6proto.parseHciH4.
    const conn_evt = [_]u8{ 0x04, 0x3E, 14, 0x01, 0x00, 0x40, 0x00, 0x00, 0x00, 1, 2, 3, 4, 5, 6, 0x08, 0x00 };
    const ev = parseHciH4(&conn_evt);
    switch (ev) {
        .le_conn_complete => |c| {
            try std.testing.expectEqual(@as(u16, 0x0040), c.conn_handle);
            try std.testing.expectEqual(@as(u16, 8), c.interval_units);
        },
        else => return error.TestUnexpectedResult,
    }
}
