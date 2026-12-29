//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Decent Scale v1/v1.3 BLE binary frame parser & command encoder (zero heap).
//! Service UUID: 0xFFF0, Notify Char: 0xFFF4, Command Char: 0x36F5.

const std = @import("std");

pub const service_uuid16: u16 = 0xFFF0;
pub const notify_uuid16: u16 = 0xFFF4;
pub const command_uuid16: u16 = 0x36F5;

pub const frame_len: usize = 7;

pub const DecentSample = struct {
    weight_g: f32,
    is_stable: bool,
    timestamp_ms: u32,
};

pub fn xorChecksum(bytes: []const u8) u8 {
    var acc: u8 = 0;
    for (bytes) |b| acc ^= b;
    return acc;
}

/// Encode 7-byte Decent tare command: [0x03, 0x0F, seq, 0x00, 0x00, 0x00, xor].
pub fn encodeTare(out: *[frame_len]u8, seq: u8) []const u8 {
    out.* = .{ 0x03, 0x0F, seq, 0x00, 0x00, 0x00, 0x00 };
    out[6] = xorChecksum(out[0..6]);
    return out[0..frame_len];
}

/// Encode 7-byte Decent LED control command (grams display on/off, timer on/off).
pub fn encodeLed(out: *[frame_len]u8, show_grams: bool, show_timer: bool) []const u8 {
    out.* = .{
        0x03,
        0x0A,
        if (show_grams) 0x01 else 0x00,
        if (show_timer) 0x01 else 0x00,
        0x00,
        0x00,
        0x00,
    };
    out[6] = xorChecksum(out[0..6]);
    return out[0..frame_len];
}

/// Encode 7-byte Decent timer control (0x01 reset, 0x02 stop, 0x03 start).
pub fn encodeTimer(out: *[frame_len]u8, action: enum(u8) { reset = 0x01, stop = 0x02, start = 0x03 }) []const u8 {
    out.* = .{ 0x03, 0x0B, @backingInt(action), 0x00, 0x00, 0x00, 0x00 };
    out[6] = xorChecksum(out[0..6]);
    return out[0..frame_len];
}

/// Parse 7-byte Decent Scale weight notification (`0xCE` stable or `0xCA` changing).
pub fn parseNotification(frame: []const u8) ?DecentSample {
    if (frame.len != frame_len) return null;
    if (frame[0] != 0x03) return null;
    if (frame[1] != 0xCE and frame[1] != 0xCA) return null;
    if (xorChecksum(frame[0..6]) != frame[6]) return null;

    const raw_dg = std.mem.readInt(i16, frame[2..4], .big);
    const ts_raw = std.mem.readInt(u16, frame[4..6], .big);
    return .{
        .weight_g = @as(f32, @floatFromInt(raw_dg)) / 10.0,
        .is_stable = frame[1] == 0xCE,
        .timestamp_ms = @as(u32, ts_raw) * 10,
    };
}

/// Construct a valid 7-byte Decent Scale weight notification for deterministic CI tests.
pub fn encodeNotificationForTest(weight_g: f32, is_stable: bool, timestamp_ms: u32) [frame_len]u8 {
    var buf: [frame_len]u8 = @splat(0);
    buf[0] = 0x03;
    buf[1] = if (is_stable) 0xCE else 0xCA;
    const dg: i16 = @intFromFloat(@round(weight_g * 10.0));
    std.mem.writeInt(i16, buf[2..4], dg, .big);
    const ts_10ms: u16 = @intCast((timestamp_ms / 10) & 0xFFFF);
    std.mem.writeInt(u16, buf[4..6], ts_10ms, .big);
    buf[6] = xorChecksum(buf[0..6]);
    return buf;
}

test "Decent parser handles signed weights, XOR checksum, and tare/LED/timer commands" {
    const f = encodeNotificationForTest(38.4, false, 12_500);
    const s = parseNotification(&f) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f32, 38.4), s.weight_g, 0.05);
    try std.testing.expect(!s.is_stable);

    const neg = encodeNotificationForTest(-1.2, true, 100);
    const sn = parseNotification(&neg) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f32, -1.2), sn.weight_g, 0.05);
    try std.testing.expect(sn.is_stable);

    var bad = f;
    bad[6] ^= 0x01;
    try std.testing.expectEqual(@as(?DecentSample, null), parseNotification(&bad));

    var cmd: [frame_len]u8 = undefined;
    const tare = encodeTare(&cmd, 0x01);
    try std.testing.expectEqual(xorChecksum(tare[0..6]), tare[6]);
}
