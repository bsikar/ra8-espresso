//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Acaia Lunar / Pearl BLE binary framing parser, heartbeat, and tare encoder (zero heap).
//! Framing: [0xEF, 0xDD, msg_type, payload..., chk_even, chk_odd].

const std = @import("std");

pub const service_uuid16: u16 = 0x1820;
pub const char_uuid16: u16 = 0x2A80;

pub const header_0: u8 = 0xEF;
pub const header_1: u8 = 0xDD;

pub const MsgType = struct {
    pub const system: u8 = 0x00;
    pub const tare: u8 = 0x04;
    pub const ident: u8 = 0x0B;
    pub const event: u8 = 0x0C;
};

pub const AcaiaSample = struct {
    weight_g: f32,
    is_stable: bool,
};

pub const ChecksumPair = struct {
    even: u8,
    odd: u8,
};

pub fn computeChecksum(payload: []const u8) ChecksumPair {
    var even: u16 = 0;
    var odd: u16 = 0;
    for (payload, 0..) |b, i| {
        if ((i & 1) == 0) {
            even += b;
        } else {
            odd += b;
        }
    }
    return .{
        .even = @intCast(even & 0xFF),
        .odd = @intCast(odd & 0xFF),
    };
}

/// Encode 7-byte Acaia heartbeat command (must be sent periodically to keep scale streaming).
pub fn encodeHeartbeat(out: *[7]u8) []const u8 {
    const payload = [_]u8{ 0x02, 0x00 };
    const chk = computeChecksum(&payload);
    out.* = .{ header_0, header_1, MsgType.system, payload[0], payload[1], chk.even, chk.odd };
    return out[0..7];
}

/// Encode 6-byte Acaia tare command.
pub fn encodeTare(out: *[6]u8) []const u8 {
    const payload = [_]u8{0x00};
    const chk = computeChecksum(&payload);
    out.* = .{ header_0, header_1, MsgType.tare, payload[0], chk.even, chk.odd };
    return out[0..6];
}

/// Parse Acaia event notification frame containing a weight event (`sub_type == 0x05`).
/// Expected layout: [0xEF, 0xDD, 0x0C, len, 0x05, w0, w1, w2, w3, unit, flags, chk_even, chk_odd].
pub fn parseNotification(frame: []const u8) ?AcaiaSample {
    if (frame.len < 13) return null;
    if (frame[0] != header_0 or frame[1] != header_1) return null;
    if (frame[2] != MsgType.event) return null;

    const body = frame[3 .. frame.len - 2];
    const chk = computeChecksum(body);
    if (chk.even != frame[frame.len - 2] or chk.odd != frame[frame.len - 1]) return null;

    if (body.len < 8 or body[1] != 0x05) return null;
    const raw_u32 = std.mem.readInt(u32, body[2..6], .little);
    const unit_code = body[6];
    const flags = body[7];

    const divisor: f32 = switch (unit_code) {
        1 => 10.0,
        2 => 100.0,
        3 => 1000.0,
        4 => 10000.0,
        else => return null,
    };

    var weight_g: f32 = @as(f32, @floatFromInt(raw_u32)) / divisor;
    if ((flags & 0x02) != 0) weight_g = -weight_g;
    return .{
        .weight_g = weight_g,
        .is_stable = (flags & 0x01) != 0,
    };
}

/// Construct a valid 13-byte Acaia Lunar/Pearl weight notification for deterministic CI tests.
pub fn encodeNotificationForTest(weight_g: f32, is_stable: bool) [13]u8 {
    var buf: [13]u8 = @splat(0);
    buf[0] = header_0;
    buf[1] = header_1;
    buf[2] = MsgType.event;
    buf[3] = 8; // event payload len
    buf[4] = 0x05; // weight event
    const mag_cg: u32 = @intFromFloat(@round(@abs(weight_g) * 100.0));
    std.mem.writeInt(u32, buf[5..9], mag_cg, .little);
    buf[9] = 2; // divisor 100 -> 0.01 g resolution
    var flags: u8 = 0;
    if (is_stable) flags |= 0x01;
    if (weight_g < 0.0) flags |= 0x02;
    buf[10] = flags;
    const chk = computeChecksum(buf[3..11]);
    buf[11] = chk.even;
    buf[12] = chk.odd;
    return buf;
}

test "Acaia parser validates dual checksum, unit scaling, heartbeat, and tare" {
    const f = encodeNotificationForTest(35.82, true);
    const s = parseNotification(&f) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f32, 35.82), s.weight_g, 0.01);
    try std.testing.expect(s.is_stable);

    var bad = f;
    bad[12] ^= 0x55;
    try std.testing.expectEqual(@as(?AcaiaSample, null), parseNotification(&bad));

    var hb: [7]u8 = undefined;
    const hb_slice = encodeHeartbeat(&hb);
    try std.testing.expectEqual(@as(usize, 7), hb_slice.len);
    try std.testing.expectEqual(@as(u8, 0x02), hb_slice[5]);

    var tb: [6]u8 = undefined;
    const tare_slice = encodeTare(&tb);
    try std.testing.expectEqual(@as(usize, 6), tare_slice.len);
    try std.testing.expectEqual(MsgType.tare, tare_slice[2]);
}
