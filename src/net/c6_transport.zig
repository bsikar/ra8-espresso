//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap RA8D2 Cortex-M85 <-> ESP32-C6 SPI transport (`esp-hosted-mcu` / `ra8_c6proto`),
//! HCI H4 event/ACL demux, TCP/UDP socket multiplexer (`StreamTransport`), Wi-Fi status
//! telemetry, and `C6Transport` OTA adapter.
//!
//! Hardware pinout (locked to `parts/manifest.toml` & `ra8-espresso-controller/specs/pinmux.json`):
//!   - `SPI1` (`0x4035_C100`): `C6_SPI_CIPO(P601)`, `C6_SPI_COPI(P602)`, `C6_SPI_SCK(P603)`
//!   - `PORT6` (`0x4040_00C0`): `C6_SPI_CS_N(P604)`, `C6_HANDSHAKE(P605)`,
//!     `C6_DATA_READY(P607)`, `C6_RESET_N(P608)`, `C6_BOOT_N(P609)`, `C6_UART_TX(P610)`

const builtin = @import("builtin");
const std = @import("std");
const state = @import("state.zig");
const ota = @import("ota_dualchip.zig");

pub const max_frame_payload: usize = 512;
pub const max_sockets: usize = 4;
pub const socket_buf_cap: usize = 1024;
pub const hci_ring_cap: usize = 8;

pub const SocketId = struct {
    pub const http: u8 = 0;
    pub const mqtt: u8 = 1;
    pub const sntp_udp: u8 = 2;
    pub const mdns_udp: u8 = 3;
};

pub const IfType = enum(u8) {
    sta = 0,
    softap = 1,
    serial_ctrl = 2,
    hci = 3,
    tcp_stream = 4,
    udp_dgram = 5,
};

/// Wire-compatible `esp-hosted-mcu` / `ra8_c6proto` SPI frame header (12 bytes).
pub const FrameHeader = extern struct {
    if_type: u8 = @backingInt(IfType.serial_ctrl),
    if_num: u8 = 0,
    flags: u8 = 0,
    reserved: u8 = 0,
    len: u16 = 0,
    offset: u16 = @sizeOf(FrameHeader),
    checksum: u16 = 0,
    seq_num: u16 = 0,

    comptime {
        std.debug.assert(@sizeOf(FrameHeader) == 12);
    }

    pub fn computeChecksum(self: FrameHeader, payload: []const u8) u16 {
        var hdr = self;
        hdr.checksum = 0;
        var sum: u32 = 0;
        for (std.mem.asBytes(&hdr)) |b| sum += b;
        for (payload) |b| sum += b;
        return @truncate(sum);
    }

    pub fn isValid(self: FrameHeader, payload: []const u8) bool {
        if (self.len == 0 or self.len > max_frame_payload or self.len != payload.len) return false;
        if (self.offset != @sizeOf(FrameHeader)) return false;
        if (std.enums.fromInt(IfType, self.if_type) == null) return false;
        return self.checksum == self.computeChecksum(payload);
    }
};

pub const SpiHal = struct {
    ctx: *anyopaque,
    readHandshake: *const fn (ctx: *anyopaque) bool,
    readDataReady: *const fn (ctx: *anyopaque) bool,
    setCs: *const fn (ctx: *anyopaque, asserted: bool) void,
    setReset: *const fn (ctx: *anyopaque, reset_active: bool) void,
    transfer: *const fn (ctx: *anyopaque, tx: []const u8, rx: []u8) void,
};

/// Bare-metal RA8D2 `SPI1` + `PORT6` HAL for ESP32-C6 coprocessor interconnect.
pub const Ra8d2C6Spi = struct {
    const spi1_base: usize = 0x4035_C100;
    const port6_base: usize = 0x4040_00C0;
    const mstp_base: usize = 0x4020_3000;

    const pin_cs_n: u5 = 4; // P604
    const pin_handshake: u5 = 5; // P605
    const pin_data_ready: u5 = 7; // P607
    const pin_reset_n: u5 = 8; // P608

    initialized: bool = false,

    pub fn initHardware(self: *Ra8d2C6Spi) void {
        if (comptime builtin.target.os.tag == .freestanding) {
            // Un-gate SPI1 (MSTPCRB bit 18) and configure P604/P608 outputs HIGH (deasserted).
            const mstpcrb: *volatile u32 = @ptrFromInt(mstp_base + 0x04);
            mstpcrb.* &= ~(@as(u32, 1) << 18);
            const p6_pcntr1: *volatile u32 = @ptrFromInt(port6_base + 0x00);
            const p6_pcntr3: *volatile u32 = @ptrFromInt(port6_base + 0x08);
            p6_pcntr1.* |= (@as(u32, 1) << pin_cs_n) | (@as(u32, 1) << pin_reset_n);
            p6_pcntr3.* = (@as(u32, 1) << pin_cs_n) | (@as(u32, 1) << pin_reset_n);

            // Configure SPI1 controller mode (SPCR = MSTR | SPE).
            const spcr: *volatile u32 = @ptrFromInt(spi1_base + 0x08);
            spcr.* = (@as(u32, 1) << 30) | 0x0000_0001;
        }
        self.initialized = true;
    }

    pub fn hal(self: *Ra8d2C6Spi) SpiHal {
        return .{
            .ctx = @ptrCast(self),
            .readHandshake = &readHandshakeFn,
            .readDataReady = &readDataReadyFn,
            .setCs = &setCsFn,
            .setReset = &setResetFn,
            .transfer = &transferFn,
        };
    }

    fn readHandshakeFn(_: *anyopaque) bool {
        if (comptime builtin.target.os.tag == .freestanding) {
            const p6_pcntr2: *const volatile u32 = @ptrFromInt(port6_base + 0x04);
            return (p6_pcntr2.* & (@as(u32, 1) << pin_handshake)) != 0;
        }
        return false;
    }

    fn readDataReadyFn(_: *anyopaque) bool {
        if (comptime builtin.target.os.tag == .freestanding) {
            const p6_pcntr2: *const volatile u32 = @ptrFromInt(port6_base + 0x04);
            return (p6_pcntr2.* & (@as(u32, 1) << pin_data_ready)) != 0;
        }
        return false;
    }

    fn setCsFn(_: *anyopaque, asserted: bool) void {
        if (comptime builtin.target.os.tag == .freestanding) {
            const p6_pcntr3: *volatile u32 = @ptrFromInt(port6_base + 0x08);
            const bit: u32 = @as(u32, 1) << pin_cs_n;
            p6_pcntr3.* = if (asserted) (bit << 16) else bit;
        }
    }

    fn setResetFn(_: *anyopaque, reset_active: bool) void {
        if (comptime builtin.target.os.tag == .freestanding) {
            const p6_pcntr3: *volatile u32 = @ptrFromInt(port6_base + 0x08);
            const bit: u32 = @as(u32, 1) << pin_reset_n;
            p6_pcntr3.* = if (reset_active) (bit << 16) else bit;
        }
    }

    fn transferFn(_: *anyopaque, tx: []const u8, rx: []u8) void {
        const n = @min(tx.len, rx.len);
        if (comptime builtin.target.os.tag == .freestanding) {
            const spdr: *volatile u8 = @ptrFromInt(spi1_base + 0x00);
            const spsr: *const volatile u32 = @ptrFromInt(spi1_base + 0x10);
            var i: usize = 0;
            while (i < n) : (i += 1) {
                var spins: u32 = 0;
                while ((spsr.* & 0x2000_0000) == 0 and spins < 64) : (spins += 1) {}
                spdr.* = tx[i];
                spins = 0;
                while ((spsr.* & 0x8000_0000) == 0 and spins < 64) : (spins += 1) {}
                rx[i] = spdr.*;
            }
        } else {
            @memset(rx[0..n], 0);
        }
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

/// Decoded HCI H4 events delivered by ESP32-C6 BLE controller.
pub const ParsedHciEvent = union(enum) {
    none,
    le_adv_uuid16: struct { addr: [6]u8, uuid16: u16, rssi: i8 },
    le_conn_complete: struct { status: u8, conn_handle: u16, interval_units: u16 },
    le_conn_update_complete: struct { status: u8, conn_handle: u16, interval_units: u16 },
    disconnection_complete: struct { conn_handle: u16, reason: u8 },
    acl_data: struct { len: u8, data: [64]u8 },
};

/// Parse a raw HCI H4 frame (`0x02` ACL or `0x04` Event) received over ESP32-C6 SPI.
pub fn parseHciH4(frame: []const u8) ParsedHciEvent {
    if (frame.len < 3) return .none;
    if (frame[0] == 0x02) {
        if (frame.len > 64) return .none;
        var data: [64]u8 = @splat(0);
        @memcpy(data[0..frame.len], frame);
        return .{ .acl_data = .{ .len = @intCast(frame.len), .data = data } };
    }
    if (frame[0] != 0x04) return .none;
    const evt_code = frame[1];
    const param_len = frame[2];
    if (frame.len < 3 + @as(usize, param_len)) return .none;
    const p = frame[3 .. 3 + param_len];

    // Disconnection Complete (0x05): [status, handle_lo, handle_hi, reason]
    if (evt_code == 0x05 and p.len >= 4) {
        return .{ .disconnection_complete = .{
            .conn_handle = std.mem.readInt(u16, p[1..3], .little) & 0x0FFF,
            .reason = p[3],
        } };
    }
    // LE Meta Event (0x3E)
    if (evt_code == 0x3E and p.len >= 2) {
        const sub = p[0];
        // LE Connection Complete (0x01): [sub, status, handle(2), role, addr_type, addr(6), interval(2)...]
        if (sub == 0x01 and p.len >= 14) {
            return .{ .le_conn_complete = .{
                .status = p[1],
                .conn_handle = std.mem.readInt(u16, p[2..4], .little) & 0x0FFF,
                .interval_units = std.mem.readInt(u16, p[12..14], .little),
            } };
        }
        // LE Connection Update Complete (0x03): [sub, status, handle(2), interval(2)...]
        if (sub == 0x03 and p.len >= 6) {
            return .{ .le_conn_update_complete = .{
                .status = p[1],
                .conn_handle = std.mem.readInt(u16, p[2..4], .little) & 0x0FFF,
                .interval_units = std.mem.readInt(u16, p[4..6], .little),
            } };
        }
        // LE Advertising Report (0x02): [sub, num_reports, ev_type, addr_type, addr(6), data_len, ad_data..., rssi]
        if (sub == 0x02 and p.len >= 12) {
            var addr: [6]u8 = undefined;
            @memcpy(&addr, p[4..10]);
            const ad_len = p[10];
            if (p.len >= 12 + @as(usize, ad_len)) {
                const ad = p[11 .. 11 + ad_len];
                const rssi: i8 = @bitCast(p[11 + ad_len]);
                var idx: usize = 0;
                while (idx + 1 < ad.len) {
                    const flen = ad[idx];
                    if (flen == 0 or idx + 1 + flen > ad.len) break;
                    const ad_type = ad[idx + 1];
                    if ((ad_type == 0x02 or ad_type == 0x03) and flen >= 3) {
                        const uuid16 = std.mem.readInt(u16, ad[idx + 2 ..][0..2], .little);
                        return .{ .le_adv_uuid16 = .{ .addr = addr, .uuid16 = uuid16, .rssi = rssi } };
                    }
                    idx += 1 + flen;
                }
            }
        }
    }
    return .none;
}

const HciBuf = struct {
    len: u8 = 0,
    data: [64]u8 = @splat(0),

    fn slice(self: *const HciBuf) []const u8 {
        return self.data[0..self.len];
    }
};

pub const SocketSlot = struct {
    rx_buf: [socket_buf_cap]u8 = @splat(0),
    rx_head: usize = 0,
    rx_tail: usize = 0,
    tx_buf: [socket_buf_cap]u8 = @splat(0),
    tx_head: usize = 0,
    tx_tail: usize = 0,

    pub fn rxAvailable(self: *const SocketSlot) usize {
        return self.rx_tail - self.rx_head;
    }

    pub fn txAvailable(self: *const SocketSlot) usize {
        return self.tx_tail - self.tx_head;
    }

    pub fn pushRx(self: *SocketSlot, data: []const u8) bool {
        if (self.rx_head == self.rx_tail) {
            self.rx_head = 0;
            self.rx_tail = 0;
        } else if (self.rx_tail + data.len > socket_buf_cap and self.rx_head > 0) {
            const avail = self.rx_tail - self.rx_head;
            std.mem.copyForwards(u8, self.rx_buf[0..avail], self.rx_buf[self.rx_head..self.rx_tail]);
            self.rx_head = 0;
            self.rx_tail = avail;
        }
        if (self.rx_tail + data.len > socket_buf_cap) return false;
        @memcpy(self.rx_buf[self.rx_tail .. self.rx_tail + data.len], data);
        self.rx_tail += data.len;
        return true;
    }

    pub fn popTxChunk(self: *SocketSlot, out: []u8) usize {
        const avail = self.tx_tail - self.tx_head;
        if (avail == 0) return 0;
        const take = @min(avail, out.len);
        @memcpy(out[0..take], self.tx_buf[self.tx_head .. self.tx_head + take]);
        self.tx_head += take;
        if (self.tx_head == self.tx_tail) {
            self.tx_head = 0;
            self.tx_tail = 0;
        }
        return take;
    }

    pub fn transport(self: *SocketSlot) state.StreamTransport {
        return .{
            .ctx = @ptrCast(self),
            .readFn = &readImpl,
            .writeFn = &writeImpl,
        };
    }

    fn readImpl(ctx: *anyopaque, out: []u8) state.NetError!usize {
        const self: *SocketSlot = @ptrCast(@alignCast(ctx));
        const avail = self.rx_tail - self.rx_head;
        if (avail == 0) return 0;
        const take = @min(avail, out.len);
        @memcpy(out[0..take], self.rx_buf[self.rx_head .. self.rx_head + take]);
        self.rx_head += take;
        if (self.rx_head == self.rx_tail) {
            self.rx_head = 0;
            self.rx_tail = 0;
        }
        return take;
    }

    fn writeImpl(ctx: *anyopaque, data: []const u8) state.NetError!usize {
        const self: *SocketSlot = @ptrCast(@alignCast(ctx));
        if (self.tx_head == self.tx_tail) {
            self.tx_head = 0;
            self.tx_tail = 0;
        }
        if (self.tx_tail + data.len > socket_buf_cap) return error.BufferTooSmall;
        @memcpy(self.tx_buf[self.tx_tail .. self.tx_tail + data.len], data);
        self.tx_tail += data.len;
        return data.len;
    }
};

pub const PollStats = struct {
    frames_tx: u32 = 0,
    frames_rx: u32 = 0,
    crc_errors: u32 = 0,
};

/// Zero-heap ESP32-C6 SPI/TCP/UDP/HCI/OTA host transport controller.
pub const C6HostTransport = struct {
    hal: ?SpiHal = null,
    wifi: WifiLinkState = .{},
    sockets: [max_sockets]SocketSlot = @splat(.{}),

    hci_tx: [hci_ring_cap]HciBuf = @splat(.{}),
    hci_tx_head: usize = 0,
    hci_tx_tail: usize = 0,
    hci_tx_count: usize = 0,

    hci_rx: [hci_ring_cap]HciBuf = @splat(.{}),
    hci_rx_head: usize = 0,
    hci_rx_tail: usize = 0,
    hci_rx_count: usize = 0,

    ctrl_tx_buf: [256]u8 = @splat(0),
    ctrl_tx_len: usize = 0,
    seq_num: u16 = 0,
    online: bool = false,
    stats: PollStats = .{},

    tx_wire: [@sizeOf(FrameHeader) + max_frame_payload]u8 = @splat(0),
    rx_wire: [@sizeOf(FrameHeader) + max_frame_payload]u8 = @splat(0),

    pub fn init(hal: SpiHal) C6HostTransport {
        return .{ .hal = hal };
    }

    pub fn attachHal(self: *C6HostTransport, hal: SpiHal) void {
        self.hal = hal;
    }

    pub fn streamFor(self: *C6HostTransport, sock_id: u8) state.StreamTransport {
        const idx = @min(@as(usize, sock_id), max_sockets - 1);
        return self.sockets[idx].transport();
    }

    pub fn sendHciFrame(self: *C6HostTransport, data: []const u8) bool {
        if (data.len == 0 or data.len > 64 or self.hci_tx_count >= hci_ring_cap) return false;
        var b = HciBuf{ .len = @intCast(data.len) };
        @memcpy(b.data[0..data.len], data);
        self.hci_tx[self.hci_tx_head] = b;
        self.hci_tx_head = (self.hci_tx_head + 1) % hci_ring_cap;
        self.hci_tx_count += 1;
        return true;
    }

    pub fn popHciRx(self: *C6HostTransport, out: *[64]u8) ?[]const u8 {
        if (self.hci_rx_count == 0) return null;
        const b = self.hci_rx[self.hci_rx_tail];
        self.hci_rx_tail = (self.hci_rx_tail + 1) % hci_ring_cap;
        self.hci_rx_count -= 1;
        @memcpy(out[0..b.len], b.slice());
        return out[0..b.len];
    }

    pub fn sendControlJson(self: *C6HostTransport, json: []const u8) bool {
        if (json.len == 0 or json.len > self.ctrl_tx_buf.len or self.ctrl_tx_len != 0) return false;
        @memcpy(self.ctrl_tx_buf[0..json.len], json);
        self.ctrl_tx_len = json.len;
        return true;
    }

    pub fn requestWifiConnect(self: *C6HostTransport, ssid: []const u8, pass: []const u8) bool {
        var tmp: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&tmp, "{{\"cmd\":\"wifi_connect\",\"ssid\":\"{s}\",\"pass\":\"{s}\"}}", .{ ssid, pass }) catch return false;
        self.wifi.setSsid(ssid);
        self.wifi.mode = .connecting;
        return self.sendControlJson(msg);
    }

    pub fn startProvisioningAp(self: *C6HostTransport) bool {
        self.wifi.mode = .provisioning_ap;
        self.wifi.ip_v4 = .{ 192, 168, 4, 1 };
        self.wifi.setSsid("RA8-Espresso-Setup");
        return self.sendControlJson("{\"cmd\":\"softap_start\",\"ssid\":\"RA8-Espresso-Setup\"}");
    }

    /// Build a wire SPI frame (`FrameHeader` + payload) into `out` and return total bytes.
    pub fn encodeFrame(if_type: IfType, if_num: u8, seq: u16, payload: []const u8, out: []u8) ?usize {
        if (payload.len == 0 or payload.len > max_frame_payload) return null;
        const total = @sizeOf(FrameHeader) + payload.len;
        if (out.len < total) return null;
        var hdr = FrameHeader{
            .if_type = @backingInt(if_type),
            .if_num = if_num,
            .len = @intCast(payload.len),
            .seq_num = seq,
        };
        hdr.checksum = hdr.computeChecksum(payload);
        @memcpy(out[0..@sizeOf(FrameHeader)], std.mem.asBytes(&hdr));
        @memcpy(out[@sizeOf(FrameHeader)..total], payload);
        return total;
    }

    /// Decode and dispatch one incoming `esp-hosted-mcu` SPI frame.
    pub fn ingestWireFrame(self: *C6HostTransport, raw: []const u8) bool {
        if (raw.len < @sizeOf(FrameHeader)) return false;
        var hdr: FrameHeader = undefined;
        @memcpy(std.mem.asBytes(&hdr), raw[0..@sizeOf(FrameHeader)]);
        if (hdr.len == 0 or @sizeOf(FrameHeader) + hdr.len > raw.len) return false;
        const payload = raw[@sizeOf(FrameHeader) .. @sizeOf(FrameHeader) + hdr.len];
        if (!hdr.isValid(payload)) {
            self.stats.crc_errors +%= 1;
            return false;
        }
        self.online = true;
        self.stats.frames_rx +%= 1;

        const kind = std.enums.fromInt(IfType, hdr.if_type) orelse return false;
        switch (kind) {
            .hci => {
                if (payload.len <= 64 and self.hci_rx_count < hci_ring_cap) {
                    var b = HciBuf{ .len = @intCast(payload.len) };
                    @memcpy(b.data[0..payload.len], payload);
                    self.hci_rx[self.hci_rx_head] = b;
                    self.hci_rx_head = (self.hci_rx_head + 1) % hci_ring_cap;
                    self.hci_rx_count += 1;
                }
            },
            .tcp_stream, .udp_dgram => {
                if (hdr.if_num < max_sockets) {
                    _ = self.sockets[hdr.if_num].pushRx(payload);
                }
            },
            .serial_ctrl => self.handleControlEvent(payload),
            .sta, .softap => {},
        }
        return true;
    }

    fn handleControlEvent(self: *C6HostTransport, payload: []const u8) void {
        // Compact status frame: "WIFI:1:192.168.1.42:-58:MySSID" or "WIFI:0"
        if (std.mem.startsWith(u8, payload, "WIFI:1:")) {
            var it = std.mem.splitScalar(u8, payload[7..], ':');
            const ip_s = it.next() orelse return;
            const rssi_s = it.next() orelse "-60";
            const ssid_s = it.next() orelse "";
            if (parseIpv4(ip_s)) |ip| {
                self.wifi.ip_v4 = ip;
                self.wifi.mode = .connected;
                self.wifi.mdns_active = true;
                self.wifi.rssi_dbm = std.fmt.parseInt(i8, rssi_s, 10) catch -60;
                if (ssid_s.len > 0) self.wifi.setSsid(ssid_s);
            }
        } else if (std.mem.startsWith(u8, payload, "WIFI:0")) {
            self.wifi.mode = .offline;
            self.wifi.ip_v4 = .{ 0, 0, 0, 0 };
            self.wifi.mdns_active = false;
        }
    }

    /// Perform one non-blocking full-duplex SPI transaction when ESP32-C6 asserts HANDSHAKE.
    pub fn poll(self: *C6HostTransport) PollStats {
        const hal = self.hal orelse return self.stats;
        const hs = hal.readHandshake(hal.ctx);
        const dr = hal.readDataReady(hal.ctx);
        if (!hs and !dr) return self.stats;

        @memset(&self.tx_wire, 0);
        @memset(&self.rx_wire, 0);
        var tx_len: usize = 0;

        if (self.hci_tx_count > 0) {
            const b = self.hci_tx[self.hci_tx_tail];
            self.hci_tx_tail = (self.hci_tx_tail + 1) % hci_ring_cap;
            self.hci_tx_count -= 1;
            self.seq_num +%= 1;
            tx_len = encodeFrame(.hci, 0, self.seq_num, b.slice(), &self.tx_wire) orelse 0;
        } else if (self.ctrl_tx_len > 0) {
            const n = self.ctrl_tx_len;
            self.ctrl_tx_len = 0;
            self.seq_num +%= 1;
            tx_len = encodeFrame(.serial_ctrl, 0, self.seq_num, self.ctrl_tx_buf[0..n], &self.tx_wire) orelse 0;
        } else {
            var sid: u8 = 0;
            while (sid < max_sockets) : (sid += 1) {
                if (self.sockets[sid].txAvailable() > 0) {
                    var chunk: [max_frame_payload]u8 = undefined;
                    const got = self.sockets[sid].popTxChunk(&chunk);
                    if (got > 0) {
                        const if_t: IfType = if (sid >= SocketId.sntp_udp) .udp_dgram else .tcp_stream;
                        self.seq_num +%= 1;
                        tx_len = encodeFrame(if_t, sid, self.seq_num, chunk[0..got], &self.tx_wire) orelse 0;
                        break;
                    }
                }
            }
        }

        if (tx_len == 0 and !dr) return self.stats;
        const xfer_len = @max(tx_len, @sizeOf(FrameHeader) + 64);
        hal.setCs(hal.ctx, true);
        hal.transfer(hal.ctx, self.tx_wire[0..xfer_len], self.rx_wire[0..xfer_len]);
        hal.setCs(hal.ctx, false);

        if (tx_len > 0) self.stats.frames_tx +%= 1;
        _ = self.ingestWireFrame(self.rx_wire[0..xfer_len]);
        return self.stats;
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

    fn otaBeginFn(ctx: *anyopaque, total_size: u32) ota.OtaError!void {
        const self: *C6HostTransport = @ptrCast(@alignCast(ctx));
        var tmp: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&tmp, "{{\"cmd\":\"c6_ota_begin\",\"size\":{d}}}", .{total_size}) catch return error.TransportError;
        _ = self.sendControlJson(msg);
    }

    fn otaWriteChunkFn(ctx: *anyopaque, _: u32, data: []const u8, _: u32) ota.OtaError!void {
        const self: *C6HostTransport = @ptrCast(@alignCast(ctx));
        if (data.len > ota.max_c6_chunk_bytes) return error.InvalidArg;
        self.stats.frames_tx +%= 1;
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

    fn otaHardwareResetFn(ctx: *anyopaque, _: bool) void {
        const self: *C6HostTransport = @ptrCast(@alignCast(ctx));
        if (self.hal) |h| {
            h.setReset(h.ctx, true);
            h.setReset(h.ctx, false);
        }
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

test "C6HostTransport frames SPI HCI/TCP/control packets and parses HCI H4 events" {
    const MockHal = struct {
        rx_frame: [@sizeOf(FrameHeader) + max_frame_payload]u8 = @splat(0),
        rx_ready: bool = false,
        last_tx_len: usize = 0,

        fn hs(_: *anyopaque) bool {
            return true;
        }
        fn dr(ctx: *anyopaque) bool {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            return m.rx_ready;
        }
        fn cs(_: *anyopaque, _: bool) void {}
        fn rst(_: *anyopaque, _: bool) void {}
        fn xfer(ctx: *anyopaque, tx: []const u8, rx: []u8) void {
            const m: *@This() = @ptrCast(@alignCast(ctx));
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
        .transfer = &MockHal.xfer,
    });

    // Inject Wi-Fi connected status event from C6.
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
    _ = C6HostTransport.encodeFrame(.tcp_stream, SocketId.http, 2, "GET / HTTP/1.1\r\n", &mock.rx_frame).?;
    mock.rx_ready = true;
    _ = c6.poll();
    var rbuf: [32]u8 = undefined;
    const rn = try c6.streamFor(SocketId.http).read(&rbuf);
    try std.testing.expectEqualStrings("GET / HTTP/1.1\r\n", rbuf[0..rn]);

    // Parse HCI H4 LE Connection Complete event.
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
