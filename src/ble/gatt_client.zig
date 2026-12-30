//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap BLE 5.3 Central / GATT Client state machine over ESP32-C6 SPI HCI
//! (`ra8_c6proto` / H4 packet framing). Supports:
//!   - Active LE scanning with 16-bit and 128-bit service UUID filtering
//!   - 7.5 ms - 15.0 ms connection interval negotiation (units of 1.25 ms: 6..12)
//!   - Dynamic GATT primary-service, characteristic, and CCCD (0x2902) discovery
//!   - CCCD notification subscription (0x0001) and GATT write/notify transport
//!   - Bounded exponential-backoff auto-reconnect on supervision timeout / power-off
//!   - Deterministic mock HCI loopback for host CI verification

const std = @import("std");

/// BLE HCI H4 packet indicator bytes (Bluetooth Core Spec Vol 4 Part A).
pub const HciPacketType = enum(u8) {
    command = 0x01,
    acl_data = 0x02,
    event = 0x04,
};

/// Standard Bluetooth LE HCI command opcodes used by Central role.
pub const HciOpcode = struct {
    pub const disconnect: u16 = 0x0406;
    pub const le_set_scan_enable: u16 = 0x200C;
    pub const le_create_connection: u16 = 0x200D;
    pub const le_connection_update: u16 = 0x2013;
};

/// Standard ATT opcodes (Bluetooth Core Spec Vol 3 Part F).
pub const AttOpcode = struct {
    pub const error_rsp: u8 = 0x01;
    pub const find_info_req: u8 = 0x04;
    pub const find_info_rsp: u8 = 0x05;
    pub const read_by_type_req: u8 = 0x08;
    pub const read_by_type_rsp: u8 = 0x09;
    pub const read_by_group_type_req: u8 = 0x10;
    pub const read_by_group_type_rsp: u8 = 0x11;
    pub const write_req: u8 = 0x12;
    pub const write_rsp: u8 = 0x13;
    pub const write_cmd: u8 = 0x52;
    pub const handle_value_ntf: u8 = 0x1B;
};

/// Standard GATT attribute declaration UUIDs.
pub const GattUuid = struct {
    pub const primary_service: u16 = 0x2800;
    pub const characteristic: u16 = 0x2803;
    pub const cccd: u16 = 0x2902;
};

/// GATT Characteristic Properties bitmask (Bluetooth Core Spec Vol 3 Part G).
pub const CharProp = struct {
    pub const write_without_rsp: u8 = 0x04;
    pub const write: u8 = 0x08;
    pub const notify: u8 = 0x10;
};

/// Connection interval limits in 1.25 ms units (RA8FW-2087: 7.5 ms .. 15.0 ms).
pub const min_conn_interval_units: u16 = 6; // 6 * 1.25 ms = 7.5 ms
pub const max_conn_interval_units: u16 = 12; // 12 * 1.25 ms = 15.0 ms
pub const default_supervision_timeout_10ms: u16 = 200; // 2000 ms

pub const ClientState = enum(u8) {
    idle = 0,
    scanning = 1,
    connecting = 2,
    negotiating_interval = 3,
    enabling_cccd = 4,
    ready = 5,
    reconnecting = 6,
    discovering_services = 7,
    discovering_chars = 8,
    discovering_cccd = 9,
};

pub const GattHandles = struct {
    notify_value_handle: u16 = 0x0012,
    cccd_handle: u16 = 0x0013,
    command_write_handle: u16 = 0x0015,
};

pub const ClientConfig = struct {
    conn_interval_min_units: u16 = min_conn_interval_units,
    conn_interval_max_units: u16 = max_conn_interval_units,
    supervision_timeout_10ms: u16 = default_supervision_timeout_10ms,
    reconnect_base_ms: u32 = 500,
    reconnect_max_ms: u32 = 8_000,
    /// When true, perform ATT service/characteristic/CCCD discovery after connection
    /// interval negotiation instead of assuming pre-configured handles.
    discover_handles: bool = false,
    handles: GattHandles = .{},
};

pub const HciFrame = struct {
    len: u8 = 0,
    data: [64]u8 = @splat(0),

    pub fn slice(self: *const HciFrame) []const u8 {
        return self.data[0..self.len];
    }
};

pub const NotificationEvent = struct {
    conn_handle: u16,
    attr_handle: u16,
    len: u8,
    payload: [32]u8,

    pub fn slice(self: *const NotificationEvent) []const u8 {
        return self.payload[0..self.len];
    }
};

pub const GattClient = struct {
    cfg: ClientConfig = .{},
    state: ClientState = .idle,
    conn_handle: u16 = 0,
    negotiated_interval_units: u16 = 0,
    peer_addr: [6]u8 = @splat(0),
    has_peer: bool = false,
    reconnect_attempts: u8 = 0,
    next_reconnect_ms: u32 = 0,
    notifications_rx: u32 = 0,
    disconnect_count: u32 = 0,

    // Dynamic GATT discovery state.
    service_start_handle: u16 = 0x0001,
    service_end_handle: u16 = 0xFFFF,
    discovered_notify_handle: u16 = 0,
    discovered_write_handle: u16 = 0,
    discovered_cccd_handle: u16 = 0,
    handles_discovered: bool = false,

    // Fixed-capacity zero-heap TX queue for ESP32-C6 SPI HCI frames.
    tx_ring: [16]HciFrame = @splat(.{}),
    tx_head: usize = 0,
    tx_tail: usize = 0,
    tx_count: usize = 0,

    pub fn init(cfg: ClientConfig) GattClient {
        var clamped = cfg;
        clamped.conn_interval_min_units = std.math.clamp(
            cfg.conn_interval_min_units,
            min_conn_interval_units,
            max_conn_interval_units,
        );
        clamped.conn_interval_max_units = std.math.clamp(
            cfg.conn_interval_max_units,
            clamped.conn_interval_min_units,
            max_conn_interval_units,
        );
        return .{ .cfg = clamped };
    }

    pub fn isReady(self: *const GattClient) bool {
        return self.state == .ready;
    }

    pub fn intervalMs(self: *const GattClient) f32 {
        return @as(f32, @floatFromInt(self.negotiated_interval_units)) * 1.25;
    }

    pub fn startScan(self: *GattClient) bool {
        var f = HciFrame{};
        f.data[0] = @backingInt(HciPacketType.command);
        std.mem.writeInt(u16, f.data[1..3], HciOpcode.le_set_scan_enable, .little);
        f.data[3] = 2; // param len
        f.data[4] = 1; // scan enable
        f.data[5] = 1; // filter duplicates
        f.len = 6;
        if (!self.enqueueTx(f)) return false;
        self.state = .scanning;
        return true;
    }

    pub fn onScanResult(self: *GattClient, addr: [6]u8, service_uuid16: u16, expected_uuid16: u16) bool {
        if (self.state != .scanning) return false;
        if (service_uuid16 != expected_uuid16) return false;
        self.peer_addr = addr;
        self.has_peer = true;
        return self.sendCreateConnection(addr);
    }

    /// Match a 128-bit advertised service UUID (e.g. Acaia Pyxis / Lunar 2021).
    pub fn onScanResultUuid128(
        self: *GattClient,
        addr: [6]u8,
        service_uuid128: [16]u8,
        expected_uuid128: [16]u8,
    ) bool {
        if (self.state != .scanning) return false;
        if (!std.mem.eql(u8, &service_uuid128, &expected_uuid128)) return false;
        self.peer_addr = addr;
        self.has_peer = true;
        return self.sendCreateConnection(addr);
    }

    fn sendCreateConnection(self: *GattClient, addr: [6]u8) bool {
        var f = HciFrame{};
        f.data[0] = @backingInt(HciPacketType.command);
        std.mem.writeInt(u16, f.data[1..3], HciOpcode.le_create_connection, .little);
        f.data[3] = 14;
        @memcpy(f.data[4..10], &addr);
        std.mem.writeInt(u16, f.data[10..12], self.cfg.conn_interval_min_units, .little);
        std.mem.writeInt(u16, f.data[12..14], self.cfg.conn_interval_max_units, .little);
        std.mem.writeInt(u16, f.data[14..16], 0, .little); // latency = 0
        std.mem.writeInt(u16, f.data[16..18], self.cfg.supervision_timeout_10ms, .little);
        f.len = 18;
        if (!self.enqueueTx(f)) return false;
        self.state = .connecting;
        return true;
    }

    pub fn onConnectionComplete(self: *GattClient, conn_handle: u16, interval_units: u16) bool {
        if (self.state != .connecting) return false;
        self.conn_handle = conn_handle;
        self.negotiated_interval_units = interval_units;
        self.reconnect_attempts = 0;

        if (interval_units < self.cfg.conn_interval_min_units or interval_units > self.cfg.conn_interval_max_units) {
            return self.requestConnectionUpdate();
        }
        return self.proceedAfterConnection();
    }

    fn requestConnectionUpdate(self: *GattClient) bool {
        var f = HciFrame{};
        f.data[0] = @backingInt(HciPacketType.command);
        std.mem.writeInt(u16, f.data[1..3], HciOpcode.le_connection_update, .little);
        f.data[3] = 10;
        std.mem.writeInt(u16, f.data[4..6], self.conn_handle, .little);
        std.mem.writeInt(u16, f.data[6..8], self.cfg.conn_interval_min_units, .little);
        std.mem.writeInt(u16, f.data[8..10], self.cfg.conn_interval_max_units, .little);
        std.mem.writeInt(u16, f.data[10..12], 0, .little);
        std.mem.writeInt(u16, f.data[12..14], self.cfg.supervision_timeout_10ms, .little);
        f.len = 14;
        if (!self.enqueueTx(f)) return false;
        self.state = .negotiating_interval;
        return true;
    }

    pub fn onConnectionUpdateComplete(self: *GattClient, conn_handle: u16, interval_units: u16) bool {
        if (conn_handle != self.conn_handle) return false;
        self.negotiated_interval_units = interval_units;
        if (self.state == .negotiating_interval) {
            return self.proceedAfterConnection();
        }
        return true;
    }

    fn proceedAfterConnection(self: *GattClient) bool {
        if (self.cfg.discover_handles) {
            return self.startServiceDiscovery();
        }
        return self.enableCccdNotifications();
    }

    /// Issue ATT Read By Group Type Request (0x10) to discover primary GATT services.
    pub fn startServiceDiscovery(self: *GattClient) bool {
        self.discovered_notify_handle = 0;
        self.discovered_write_handle = 0;
        self.discovered_cccd_handle = 0;
        self.handles_discovered = false;
        if (!self.sendAttRangeUuidReq(AttOpcode.read_by_group_type_req, 0x0001, 0xFFFF, GattUuid.primary_service)) {
            return false;
        }
        self.state = .discovering_services;
        return true;
    }

    /// Record matching service handle range and advance to characteristic discovery (ATT 0x08).
    pub fn onServiceDiscovered(self: *GattClient, conn_handle: u16, start_handle: u16, end_handle: u16) bool {
        if (conn_handle != self.conn_handle or self.state != .discovering_services) return false;
        if (start_handle == 0 or end_handle < start_handle) return false;
        self.service_start_handle = start_handle;
        self.service_end_handle = end_handle;
        if (!self.sendAttRangeUuidReq(AttOpcode.read_by_type_req, start_handle, end_handle, GattUuid.characteristic)) {
            return false;
        }
        self.state = .discovering_chars;
        return true;
    }

    /// Record a discovered characteristic's value handle and GATT property bitmask.
    pub fn onCharacteristicDiscovered(self: *GattClient, conn_handle: u16, value_handle: u16, properties: u8) bool {
        if (conn_handle != self.conn_handle or self.state != .discovering_chars) return false;
        if (value_handle == 0) return false;
        if ((properties & CharProp.notify) != 0) {
            self.discovered_notify_handle = value_handle;
            self.cfg.handles.notify_value_handle = value_handle;
        }
        if ((properties & (CharProp.write | CharProp.write_without_rsp)) != 0) {
            self.discovered_write_handle = value_handle;
            self.cfg.handles.command_write_handle = value_handle;
        }
        return true;
    }

    /// Complete characteristic enumeration and issue ATT Find Information Request (0x04) for CCCD.
    pub fn finishCharacteristicDiscovery(self: *GattClient, conn_handle: u16) bool {
        if (conn_handle != self.conn_handle or self.state != .discovering_chars) return false;
        if (self.discovered_notify_handle == 0) return false;
        const start_h: u16 = self.discovered_notify_handle +| 1;
        const end_h: u16 = @max(start_h, self.service_end_handle);
        if (!self.sendAttFindInfoReq(start_h, end_h)) return false;
        self.state = .discovering_cccd;
        return true;
    }

    /// Record discovered CCCD (0x2902) descriptor handle and immediately enable notifications.
    pub fn onCccdDiscovered(self: *GattClient, conn_handle: u16, cccd_handle: u16) bool {
        if (conn_handle != self.conn_handle or self.state != .discovering_cccd) return false;
        if (cccd_handle == 0) return false;
        self.discovered_cccd_handle = cccd_handle;
        self.cfg.handles.cccd_handle = cccd_handle;
        self.handles_discovered = true;
        return self.enableCccdNotifications();
    }

    fn sendAttRangeUuidReq(self: *GattClient, opcode: u8, start_handle: u16, end_handle: u16, uuid16: u16) bool {
        var f = HciFrame{};
        const att_len: u16 = 7;
        const acl_len: u16 = att_len + 4;
        f.data[0] = @backingInt(HciPacketType.acl_data);
        std.mem.writeInt(u16, f.data[1..3], self.conn_handle & 0x0FFF, .little);
        std.mem.writeInt(u16, f.data[3..5], acl_len, .little);
        std.mem.writeInt(u16, f.data[5..7], att_len, .little);
        std.mem.writeInt(u16, f.data[7..9], 0x0004, .little);
        f.data[9] = opcode;
        std.mem.writeInt(u16, f.data[10..12], start_handle, .little);
        std.mem.writeInt(u16, f.data[12..14], end_handle, .little);
        std.mem.writeInt(u16, f.data[14..16], uuid16, .little);
        f.len = 16;
        return self.enqueueTx(f);
    }

    fn sendAttFindInfoReq(self: *GattClient, start_handle: u16, end_handle: u16) bool {
        var f = HciFrame{};
        const att_len: u16 = 5;
        const acl_len: u16 = att_len + 4;
        f.data[0] = @backingInt(HciPacketType.acl_data);
        std.mem.writeInt(u16, f.data[1..3], self.conn_handle & 0x0FFF, .little);
        std.mem.writeInt(u16, f.data[3..5], acl_len, .little);
        std.mem.writeInt(u16, f.data[5..7], att_len, .little);
        std.mem.writeInt(u16, f.data[7..9], 0x0004, .little);
        f.data[9] = AttOpcode.find_info_req;
        std.mem.writeInt(u16, f.data[10..12], start_handle, .little);
        std.mem.writeInt(u16, f.data[12..14], end_handle, .little);
        f.len = 14;
        return self.enqueueTx(f);
    }

    fn enableCccdNotifications(self: *GattClient) bool {
        const cccd_enable = [2]u8{ 0x01, 0x00 };
        if (!self.writeCharacteristic(self.cfg.handles.cccd_handle, &cccd_enable, true)) return false;
        self.state = .enabling_cccd;
        return true;
    }

    pub fn onAttWriteResponse(self: *GattClient, conn_handle: u16) bool {
        if (conn_handle != self.conn_handle) return false;
        if (self.state == .enabling_cccd) {
            self.state = .ready;
            return true;
        }
        return false;
    }

    /// Encode an ATT Write Request or Write Command over HCI ACL (L2CAP CID 0x0004).
    pub fn writeCharacteristic(
        self: *GattClient,
        attr_handle: u16,
        payload: []const u8,
        with_response: bool,
    ) bool {
        if (payload.len > 48) return false;
        var f = HciFrame{};
        const att_len: u16 = @intCast(3 + payload.len);
        const acl_len: u16 = att_len + 4;
        f.data[0] = @backingInt(HciPacketType.acl_data);
        std.mem.writeInt(u16, f.data[1..3], self.conn_handle & 0x0FFF, .little);
        std.mem.writeInt(u16, f.data[3..5], acl_len, .little);
        std.mem.writeInt(u16, f.data[5..7], att_len, .little);
        std.mem.writeInt(u16, f.data[7..9], 0x0004, .little); // ATT fixed CID
        f.data[9] = if (with_response) AttOpcode.write_req else AttOpcode.write_cmd;
        std.mem.writeInt(u16, f.data[10..12], attr_handle, .little);
        @memcpy(f.data[12 .. 12 + payload.len], payload);
        f.len = @intCast(12 + payload.len);
        return self.enqueueTx(f);
    }

    /// Parse an incoming HCI ACL ATT Handle Value Notification (0x1B).
    pub fn onAclRx(self: *GattClient, frame: []const u8) ?NotificationEvent {
        if (self.state != .ready) return null;
        if (frame.len < 12) return null;
        if (frame[0] != @backingInt(HciPacketType.acl_data)) return null;
        const handle = std.mem.readInt(u16, frame[1..3], .little) & 0x0FFF;
        if (handle != self.conn_handle) return null;
        const cid = std.mem.readInt(u16, frame[7..9], .little);
        if (cid != 0x0004) return null;
        if (frame[9] != AttOpcode.handle_value_ntf) return null;
        const attr_handle = std.mem.readInt(u16, frame[10..12], .little);
        const payload = frame[12..];
        if (payload.len > 32) return null;

        var ev = NotificationEvent{
            .conn_handle = handle,
            .attr_handle = attr_handle,
            .len = @intCast(payload.len),
            .payload = @splat(0),
        };
        @memcpy(ev.payload[0..payload.len], payload);
        self.notifications_rx +%= 1;
        return ev;
    }

    pub fn onDisconnect(self: *GattClient, now_ms: u32) void {
        self.conn_handle = 0;
        self.negotiated_interval_units = 0;
        self.disconnect_count +%= 1;
        if (self.has_peer) {
            const shift: u5 = @intCast(@min(self.reconnect_attempts, 4));
            const backoff = @min(self.cfg.reconnect_base_ms << shift, self.cfg.reconnect_max_ms);
            self.next_reconnect_ms = now_ms +% backoff;
            self.reconnect_attempts +|= 1;
            self.state = .reconnecting;
        } else {
            self.state = .idle;
        }
    }

    pub fn tickReconnect(self: *GattClient, now_ms: u32) bool {
        if (self.state != .reconnecting or !self.has_peer) return false;
        const diff: i32 = @bitCast(now_ms -% self.next_reconnect_ms);
        if (diff < 0) return false;
        return self.sendCreateConnection(self.peer_addr);
    }

    pub fn popTx(self: *GattClient) ?HciFrame {
        if (self.tx_count == 0) return null;
        const f = self.tx_ring[self.tx_tail];
        self.tx_tail = (self.tx_tail + 1) % self.tx_ring.len;
        self.tx_count -= 1;
        return f;
    }

    fn enqueueTx(self: *GattClient, f: HciFrame) bool {
        if (self.tx_count >= self.tx_ring.len) return false;
        self.tx_ring[self.tx_head] = f;
        self.tx_head = (self.tx_head + 1) % self.tx_ring.len;
        self.tx_count += 1;
        return true;
    }
};

/// Build a synthetic HCI ACL ATT Handle Value Notification frame for deterministic CI tests.
pub fn buildNotificationAclFrame(conn_handle: u16, attr_handle: u16, payload: []const u8) HciFrame {
    var f = HciFrame{};
    const att_len: u16 = @intCast(3 + payload.len);
    const acl_len: u16 = att_len + 4;
    f.data[0] = @backingInt(HciPacketType.acl_data);
    std.mem.writeInt(u16, f.data[1..3], conn_handle & 0x0FFF, .little);
    std.mem.writeInt(u16, f.data[3..5], acl_len, .little);
    std.mem.writeInt(u16, f.data[5..7], att_len, .little);
    std.mem.writeInt(u16, f.data[7..9], 0x0004, .little);
    f.data[9] = AttOpcode.handle_value_ntf;
    std.mem.writeInt(u16, f.data[10..12], attr_handle, .little);
    @memcpy(f.data[12 .. 12 + payload.len], payload);
    f.len = @intCast(12 + payload.len);
    return f;
}

test "GattClient negotiates 7.5-15 ms interval, enables CCCD, receives notify, and auto-reconnects" {
    var cli = GattClient.init(.{});
    try std.testing.expect(cli.startScan());
    try std.testing.expectEqual(ClientState.scanning, cli.state);
    _ = cli.popTx();

    const mac = [6]u8{ 0xAA, 0xBB, 0xCC, 0x11, 0x22, 0x33 };
    try std.testing.expect(!cli.onScanResult(mac, 0x180F, 0x0FFE)); // wrong UUID ignored
    try std.testing.expect(cli.onScanResult(mac, 0x0FFE, 0x0FFE));
    try std.testing.expectEqual(ClientState.connecting, cli.state);
    _ = cli.popTx();

    // Peripheral connects at slow 40 ms (32 units) -> client negotiates 7.5-15 ms update!
    try std.testing.expect(cli.onConnectionComplete(0x0040, 32));
    try std.testing.expectEqual(ClientState.negotiating_interval, cli.state);
    const upd = cli.popTx() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(HciOpcode.le_connection_update, std.mem.readInt(u16, upd.data[1..3], .little));

    // Connection update succeeds at 10 ms (8 units, inside 7.5..15 ms).
    try std.testing.expect(cli.onConnectionUpdateComplete(0x0040, 8));
    try std.testing.expectEqual(ClientState.enabling_cccd, cli.state);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), cli.intervalMs(), 0.01);
    _ = cli.popTx();

    try std.testing.expect(cli.onAttWriteResponse(0x0040));
    try std.testing.expect(cli.isReady());

    // Receive GATT notification.
    const ntf_payload = [_]u8{ 0x03, 0xCE, 0x01, 0x2C, 0x00, 0x00, 0xE0 };
    const acl = buildNotificationAclFrame(0x0040, cli.cfg.handles.notify_value_handle, &ntf_payload);
    const ev = cli.onAclRx(acl.slice()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &ntf_payload, ev.slice());

    // Disconnect triggers exponential-backoff auto-reconnect.
    cli.onDisconnect(1_000);
    try std.testing.expectEqual(ClientState.reconnecting, cli.state);
    try std.testing.expect(!cli.tickReconnect(1_200));
    try std.testing.expect(cli.tickReconnect(1_500));
    try std.testing.expectEqual(ClientState.connecting, cli.state);
}

test "GattClient dynamically discovers non-default service, characteristic, and CCCD handles" {
    var cli = GattClient.init(.{ .discover_handles = true });
    try std.testing.expect(cli.startScan());
    _ = cli.popTx();

    const uuid128 = [16]u8{
        0x55, 0xE4, 0x05, 0xD2, 0xAF, 0x9F, 0xA9, 0x8F,
        0xE5, 0x4A, 0x7D, 0xFE, 0x43, 0x53, 0x53, 0x49,
    };
    const mac = [6]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66 };
    try std.testing.expect(cli.onScanResultUuid128(mac, uuid128, uuid128));
    _ = cli.popTx();

    try std.testing.expect(cli.onConnectionComplete(0x0055, 8));
    try std.testing.expectEqual(ClientState.discovering_services, cli.state);
    const svc_req = cli.popTx() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(AttOpcode.read_by_group_type_req, svc_req.data[9]);

    try std.testing.expect(cli.onServiceDiscovered(0x0055, 0x0020, 0x0030));
    try std.testing.expectEqual(ClientState.discovering_chars, cli.state);
    const char_req = cli.popTx() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(AttOpcode.read_by_type_req, char_req.data[9]);

    try std.testing.expect(cli.onCharacteristicDiscovered(0x0055, 0x0024, CharProp.notify));
    try std.testing.expect(cli.onCharacteristicDiscovered(0x0055, 0x0028, CharProp.write | CharProp.write_without_rsp));
    try std.testing.expect(cli.finishCharacteristicDiscovery(0x0055));
    try std.testing.expectEqual(ClientState.discovering_cccd, cli.state);
    const cccd_req = cli.popTx() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(AttOpcode.find_info_req, cccd_req.data[9]);

    try std.testing.expect(cli.onCccdDiscovered(0x0055, 0x0025));
    try std.testing.expectEqual(ClientState.enabling_cccd, cli.state);
    const cccd_wr = cli.popTx() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(AttOpcode.write_req, cccd_wr.data[9]);
    try std.testing.expectEqual(@as(u16, 0x0025), std.mem.readInt(u16, cccd_wr.data[10..12], .little));

    try std.testing.expect(cli.onAttWriteResponse(0x0055));
    try std.testing.expect(cli.isReady());
    try std.testing.expect(cli.handles_discovered);
    try std.testing.expectEqual(@as(u16, 0x0024), cli.cfg.handles.notify_value_handle);
    try std.testing.expectEqual(@as(u16, 0x0025), cli.cfg.handles.cccd_handle);
    try std.testing.expectEqual(@as(u16, 0x0028), cli.cfg.handles.command_write_handle);
}
