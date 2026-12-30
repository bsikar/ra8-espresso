//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Modular BLE coffee scale adapter facade (Bookoo, Decent, Acaia):
//!   - Auto-tare encoding on shot start
//!   - Acaia post-CCCD IDENT + notification-configuration handshake
//!   - >=10 Hz weight ingestion + EMA-filtered cup flow rate (g/s)
//!   - Periodic Acaia heartbeat scheduling
//!   - Null-safe disconnect and staleness tracking

const std = @import("std");
const bookoo = @import("scale_bookoo.zig");
const decent = @import("scale_decent.zig");
const acaia = @import("scale_acaia.zig");

pub const ScaleKind = enum(u8) {
    bookoo = 1,
    decent = 2,
    acaia = 3,

    pub fn serviceUuid16(self: ScaleKind) u16 {
        return switch (self) {
            .bookoo => bookoo.service_uuid16,
            .decent => decent.service_uuid16,
            .acaia => acaia.service_uuid16,
        };
    }

    pub fn pyxisServiceUuid128(self: ScaleKind) ?[16]u8 {
        return switch (self) {
            .acaia => acaia.pyxis_service_uuid128,
            else => null,
        };
    }

    pub fn displayName(self: ScaleKind) []const u8 {
        return switch (self) {
            .bookoo => "Bookoo Themis",
            .decent => "Decent Scale",
            .acaia => "Acaia Lunar/Pearl",
        };
    }
};

pub const ScaleReading = struct {
    weight_g: f32 = 0.0,
    flow_g_per_s: f32 = 0.0,
    battery_pct: ?u8 = null,
    timestamp_ms: u32 = 0,
    is_stable: bool = false,
};

pub const ScaleAdapter = struct {
    kind: ?ScaleKind = null,
    connected: bool = false,
    last_reading: ?ScaleReading = null,
    prev_weight_g: f32 = 0.0,
    prev_ts_ms: u32 = 0,
    has_prev: bool = false,
    flow_ema_g_per_s: f32 = 0.0,
    flow_alpha: f32 = 0.35,
    tare_seq: u8 = 0,
    acaia_handshake_step: u8 = 0,
    last_heartbeat_ms: u32 = 0,
    heartbeat_period_ms: u32 = 2_000,
    stale_timeout_ms: u32 = 1_500,
    sample_count: u32 = 0,

    pub fn attach(self: *ScaleAdapter, kind: ScaleKind, now_ms: u32) void {
        self.kind = kind;
        self.connected = true;
        self.last_reading = null;
        self.has_prev = false;
        self.flow_ema_g_per_s = 0.0;
        self.acaia_handshake_step = 0;
        self.last_heartbeat_ms = now_ms;
    }

    pub fn detach(self: *ScaleAdapter) void {
        self.connected = false;
        self.last_reading = null;
        self.has_prev = false;
        self.flow_ema_g_per_s = 0.0;
        self.acaia_handshake_step = 0;
    }

    pub fn resetFlowEstimator(self: *ScaleAdapter) void {
        self.has_prev = false;
        self.flow_ema_g_per_s = 0.0;
    }

    /// Encode post-connect vendor handshake commands (Acaia IDENT followed by notification request).
    pub fn pollHandshake(self: *ScaleAdapter, out: *[24]u8) ?[]const u8 {
        if (!self.connected) return null;
        const k = self.kind orelse return null;
        if (k != .acaia) return null;
        switch (self.acaia_handshake_step) {
            0 => {
                self.acaia_handshake_step = 1;
                return acaia.encodeIdent(out[0..20]);
            },
            1 => {
                self.acaia_handshake_step = 2;
                return acaia.encodeNotificationRequest(out[0..14]);
            },
            else => return null,
        }
    }

    /// Encode vendor-specific auto-tare command into `out`. Returns slice or null if disconnected.
    pub fn encodeAutoTare(self: *ScaleAdapter, out: *[16]u8) ?[]const u8 {
        if (!self.connected) return null;
        const k = self.kind orelse return null;
        self.tare_seq +%= 1;
        self.resetFlowEstimator();
        return switch (k) {
            .bookoo => bookoo.encodeTare(out[0..bookoo.cmd_frame_len]),
            .decent => decent.encodeTare(out[0..decent.frame_len], self.tare_seq),
            .acaia => acaia.encodeTare(out[0..6]),
        };
    }

    /// Encode periodic heartbeat if required by active scale (Acaia).
    pub fn pollHeartbeat(self: *ScaleAdapter, now_ms: u32, out: *[16]u8) ?[]const u8 {
        if (!self.connected) return null;
        const k = self.kind orelse return null;
        if (k != .acaia) return null;
        if ((now_ms -% self.last_heartbeat_ms) < self.heartbeat_period_ms) return null;
        self.last_heartbeat_ms = now_ms;
        return acaia.encodeHeartbeat(out[0..7]);
    }

    /// Decode incoming BLE notification payload and update EMA cup flow rate.
    pub fn ingestNotification(self: *ScaleAdapter, payload: []const u8, now_ms: u32) ?ScaleReading {
        if (!self.connected) return null;
        const k = self.kind orelse return null;

        var weight_g: f32 = 0.0;
        var native_flow: ?f32 = null;
        var battery: ?u8 = null;
        var stable = false;

        switch (k) {
            .bookoo => {
                const s = bookoo.parseNotification(payload) orelse return null;
                weight_g = s.weight_g;
                native_flow = s.flow_g_per_s;
                battery = s.battery_pct;
                stable = @abs(s.flow_g_per_s) < 0.05;
            },
            .decent => {
                const s = decent.parseNotification(payload) orelse return null;
                weight_g = s.weight_g;
                stable = s.is_stable;
            },
            .acaia => {
                const s = acaia.parseNotification(payload) orelse return null;
                weight_g = s.weight_g;
                stable = s.is_stable;
            },
        }

        // Compute finite-difference cup flow with EMA smoothing (handles >=10 Hz streams).
        var inst_flow: f32 = native_flow orelse 0.0;
        if (self.has_prev) {
            const dt_ms = now_ms -% self.prev_ts_ms;
            if (dt_ms >= 20 and dt_ms <= 1_000) {
                const dt_s = @as(f32, @floatFromInt(dt_ms)) / 1000.0;
                const dw = weight_g - self.prev_weight_g;
                // Ignore large negative jumps caused by tare reset.
                if (dw > -2.0) {
                    const computed = @max(dw / dt_s, 0.0);
                    inst_flow = if (native_flow) |nf| (0.5 * @max(nf, 0.0) + 0.5 * computed) else computed;
                    self.flow_ema_g_per_s = self.flow_alpha * inst_flow + (1.0 - self.flow_alpha) * self.flow_ema_g_per_s;
                } else {
                    self.flow_ema_g_per_s = 0.0;
                }
            }
        } else {
            self.flow_ema_g_per_s = @max(inst_flow, 0.0);
            self.has_prev = true;
        }
        self.prev_weight_g = weight_g;
        self.prev_ts_ms = now_ms;
        self.sample_count +%= 1;

        const reading = ScaleReading{
            .weight_g = weight_g,
            .flow_g_per_s = self.flow_ema_g_per_s,
            .battery_pct = battery,
            .timestamp_ms = now_ms,
            .is_stable = stable,
        };
        self.last_reading = reading;
        return reading;
    }

    /// Return current valid reading, or null if disconnected or stale (> stale_timeout_ms).
    pub fn currentReading(self: *const ScaleAdapter, now_ms: u32) ?ScaleReading {
        if (!self.connected) return null;
        const r = self.last_reading orelse return null;
        if ((now_ms -% r.timestamp_ms) > self.stale_timeout_ms) return null;
        return r;
    }
};

test "ScaleAdapter tracks >=10 Hz EMA flow, Acaia handshake, and returns null safely on disconnect/staleness" {
    var ad = ScaleAdapter{};
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), ad.encodeAutoTare(&buf));

    ad.attach(.decent, 0);
    try std.testing.expect(ad.encodeAutoTare(&buf) != null);

    // Feed 10 Hz frames at 2.0 g/s for 1 second.
    var t: u32 = 100;
    var w: f32 = 0.2;
    while (t <= 1_000) : ({
        t += 100;
        w += 0.2;
    }) {
        const frame = decent.encodeNotificationForTest(w, false, t);
        _ = ad.ingestNotification(&frame, t) orelse return error.TestUnexpectedResult;
    }
    const r = ad.currentReading(1_050) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), r.flow_g_per_s, 0.25);

    // Stale after >1500 ms -> null-safe!
    try std.testing.expectEqual(@as(?ScaleReading, null), ad.currentReading(3_000));

    ad.detach();
    try std.testing.expectEqual(@as(?ScaleReading, null), ad.currentReading(1_050));

    // Acaia handshake emits IDENT (20B) then notification request (14B).
    ad.attach(.acaia, 100);
    var hs_buf: [24]u8 = undefined;
    const hs0 = ad.pollHandshake(&hs_buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 20), hs0.len);
    const hs1 = ad.pollHandshake(&hs_buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 14), hs1.len);
    try std.testing.expectEqual(@as(?[]const u8, null), ad.pollHandshake(&hs_buf));
}
