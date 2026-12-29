//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Bookoo Themis Mini BLE scale binary frame parser & command encoder (zero heap).
//! Service UUID: 0x0FFE, Notify Char: 0xFF11, Command Char: 0xFF12.

const std = @import("std");

pub const service_uuid16: u16 = 0x0FFE;
pub const notify_uuid16: u16 = 0xFF11;
pub const command_uuid16: u16 = 0xFF12;

pub const weight_frame_len: usize = 20;
pub const cmd_frame_len: usize = 6;

pub const BookooSample = struct {
    weight_g: f32,
    flow_g_per_s: f32,
    battery_pct: u8,
    timer_running: bool,
};

pub fn xorChecksum(bytes: []const u8) u8 {
    var acc: u8 = 0;
    for (bytes) |b| acc ^= b;
    return acc;
}

/// Encode 6-byte Bookoo tare command: [0x03, 0x0A, 0x01, 0x00, 0x00, xor].
pub fn encodeTare(out: *[cmd_frame_len]u8) []const u8 {
    out.* = .{ 0x03, 0x0A, 0x01, 0x00, 0x00, 0x00 };
    out[5] = xorChecksum(out[0..5]);
    return out[0..cmd_frame_len];
}

/// Encode Bookoo start-timer command: [0x03, 0x0A, 0x04, 0x00, 0x00, xor].
pub fn encodeStartTimer(out: *[cmd_frame_len]u8) []const u8 {
    out.* = .{ 0x03, 0x0A, 0x04, 0x00, 0x00, 0x00 };
    out[5] = xorChecksum(out[0..5]);
    return out[0..cmd_frame_len];
}

/// Parse 20-byte Bookoo Themis Mini weight/flow notification frame.
pub fn parseNotification(frame: []const u8) ?BookooSample {
    if (frame.len != weight_frame_len) return null;
    if (frame[0] != 0x03 or frame[1] != 0x0B) return null;
    if (xorChecksum(frame[0..19]) != frame[19]) return null;

    const w_raw: u32 = (@as(u32, frame[7]) << 16) | (@as(u32, frame[8]) << 8) | @as(u32, frame[9]);
    var weight_g: f32 = @as(f32, @floatFromInt(w_raw)) / 100.0;
    if (frame[6] == '-') weight_g = -weight_g;

    const f_raw: u16 = (@as(u16, frame[11]) << 8) | @as(u16, frame[12]);
    var flow_g_per_s: f32 = @as(f32, @floatFromInt(f_raw)) / 100.0;
    if (frame[10] == '-') flow_g_per_s = -flow_g_per_s;

    return .{
        .weight_g = weight_g,
        .flow_g_per_s = flow_g_per_s,
        .battery_pct = @min(frame[13], 100),
        .timer_running = frame[4] != 0,
    };
}

/// Construct a valid 20-byte Bookoo notification frame for deterministic CI tests.
pub fn encodeNotificationForTest(weight_g: f32, flow_g_per_s: f32, battery_pct: u8, timer_running: bool) [weight_frame_len]u8 {
    var buf: [weight_frame_len]u8 = @splat(0);
    buf[0] = 0x03;
    buf[1] = 0x0B;
    buf[4] = if (timer_running) 1 else 0;
    buf[6] = if (weight_g < 0.0) '-' else '+';
    const w_cg: u32 = @intFromFloat(@round(@abs(weight_g) * 100.0));
    buf[7] = @intCast((w_cg >> 16) & 0xFF);
    buf[8] = @intCast((w_cg >> 8) & 0xFF);
    buf[9] = @intCast(w_cg & 0xFF);
    buf[10] = if (flow_g_per_s < 0.0) '-' else '+';
    const f_cg: u16 = @intFromFloat(@round(@abs(flow_g_per_s) * 100.0));
    buf[11] = @intCast((f_cg >> 8) & 0xFF);
    buf[12] = @intCast(f_cg & 0xFF);
    buf[13] = @min(battery_pct, 100);
    buf[19] = xorChecksum(buf[0..19]);
    return buf;
}

test "Bookoo parser round-trips weight/flow and rejects corrupted XOR checksum" {
    const f = encodeNotificationForTest(36.25, 2.15, 88, true);
    const s = parseNotification(&f) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f32, 36.25), s.weight_g, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 2.15), s.flow_g_per_s, 0.01);
    try std.testing.expectEqual(@as(u8, 88), s.battery_pct);
    try std.testing.expect(s.timer_running);

    var bad = f;
    bad[19] ^= 0xFF;
    try std.testing.expectEqual(@as(?BookooSample, null), parseNotification(&bad));

    var tare_buf: [cmd_frame_len]u8 = undefined;
    const tare = encodeTare(&tare_buf);
    try std.testing.expectEqual(@as(u8, 0x08), tare[5]);
}
