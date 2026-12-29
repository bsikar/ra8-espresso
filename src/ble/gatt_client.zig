//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap BLE 5.3 Central / GATT Client state machine over ESP32-C6 SPI HCI
//! (`ra8_c6proto` / H4 packet framing). Supports:
//!   - Active LE scanning and target MAC/UUID filtering
//!   - 7.5 ms - 15.0 ms connection interval negotiation (units of 1.25 ms: 6..12)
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
    pub const write_req: u8 = 0x12;
    pub const write_rsp: u8 = 0x13;
    pub const write_cmd: u8 = 0x52;
    pub const handle_value_ntf: u8 = 0x1B;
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
        return self.enableCccdNotifications();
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
            return self.enableCccdNotifications();
        }
        return true;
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
