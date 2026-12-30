//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Acaia Lunar / Pearl / Pyxis (2021+) BLE binary framing parser, IDENT handshake,
//! notification subscription, heartbeat, and tare encoder (zero heap).
//! Framing: [0xEF, 0xDD, msg_type, payload..., chk_even, chk_odd].

const std = @import("std");

/// Legacy Acaia Pearl/Lunar 16-bit GATT service and characteristic UUIDs.
pub const service_uuid16: u16 = 0x1820;
pub const char_uuid16: u16 = 0x2A80;

/// Acaia Pyxis / Lunar 2021+ 128-bit GATT UUIDs (BLE little-endian wire order).
/// Service: 49535343-FE7D-4AE5-8FA9-9FAFD205E455
pub const pyxis_service_uuid128 = [16]u8{
    0x55, 0xE4, 0x05, 0xD2, 0xAF, 0x9F, 0xA9, 0x8F,
    0xE5, 0x4A, 0x7D, 0xFE, 0x43, 0x53, 0x53, 0x49,
};
/// Write Char: 49535343-8841-43F4-A8D4-ECBE34729BB3
pub const pyxis_write_char_uuid128 = [16]u8{
    0xB3, 0x9B, 0x72, 0x34, 0xBE, 0xEC, 0xD4, 0xA8,
    0xF4, 0x43, 0x41, 0x88, 0x43, 0x53, 0x53, 0x49,
};
/// Notify Char: 49535343-1E4D-4BD9-BA61-23C647249616
pub const pyxis_notify_char_uuid128 = [16]u8{
    0x16, 0x96, 0x24, 0x47, 0xC6, 0x23, 0x61, 0xBA,
    0xD9, 0x4B, 0x4D, 0x1E, 0x43, 0x53, 0x53, 0x49,
};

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

/// Encode 20-byte Acaia IDENT handshake frame (required before Lunar/Pyxis streams weights).
pub fn encodeIdent(out: *[20]u8) []const u8 {
    const payload = [15]u8{
        0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
        0x38, 0x39, 0x30, 0x31, 0x32, 0x33, 0x34,
    };
    const chk = computeChecksum(&payload);
    out[0] = header_0;
    out[1] = header_1;
    out[2] = MsgType.ident;
    @memcpy(out[3..18], &payload);
    out[18] = chk.even;
    out[19] = chk.odd;
    return out[0..20];
}

/// Encode 14-byte Acaia notification configuration request enabling weight, battery, timer, and key events.
pub fn encodeNotificationRequest(out: *[14]u8) []const u8 {
    const payload = [9]u8{ 0x09, 0x00, 0x01, 0x01, 0x02, 0x02, 0x05, 0x03, 0x04 };
    const chk = computeChecksum(&payload);
    out[0] = header_0;
    out[1] = header_1;
    out[2] = MsgType.event;
    @memcpy(out[3..12], &payload);
    out[12] = chk.even;
    out[13] = chk.odd;
    return out[0..14];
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

/// Parse Acaia event notification frame containing a weight event (`sub_type == 0x05`),
/// including batched multi-event frames (`0x0C` carrying timer/battery/ack + weight).
/// Expected layout: [0xEF, 0xDD, 0x0C, len, sub_events..., chk_even, chk_odd].
pub fn parseNotification(frame: []const u8) ?AcaiaSample {
    if (frame.len < 13) return null;
    if (frame[0] != header_0 or frame[1] != header_1) return null;
    if (frame[2] != MsgType.event) return null;

    const body = frame[3 .. frame.len - 2];
    const chk = computeChecksum(body);
    if (chk.even != frame[frame.len - 2] or chk.odd != frame[frame.len - 1]) return null;

    if (body.len < 8) return null;
    var pos: usize = 1; // body[0] is event length byte
    while (pos < body.len) {
        const sub_type = body[pos];
        switch (sub_type) {
            0x05 => {
                if (pos + 7 > body.len) return null;
                const raw_u32 = std.mem.readInt(u32, body[pos + 1 .. pos + 5][0..4], .little);
                const unit_code = body[pos + 5];
                const flags = body[pos + 6];

                const divisor: f32 = switch (unit_code) {
                    1 => 10.0,
                    2 => 100.0,
                    3 => 1000.0,
                    4 => 10000.0,
                    else => return null,
                };

                var weight_g: f32 = @as(f32, @floatFromInt(raw_u32)) / divisor;
                if ((flags & 0x02) != 0) weight_g = -weight_g;
                // Acaia protocol: bit 0 == 1 indicates unstable reading, bit 0 == 0 indicates stable.
                return .{
                    .weight_g = weight_g,
                    .is_stable = (flags & 0x01) == 0,
                };
            },
            0x06 => pos += 2, // battery
            0x07 => pos += 4, // timer
            0x08 => pos += 2, // key
            0x0B => pos += 3, // ack
            else => return null,
        }
    }
    return null;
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
    if (!is_stable) flags |= 0x01;
    if (weight_g < 0.0) flags |= 0x02;
    buf[10] = flags;
    const chk = computeChecksum(buf[3..11]);
    buf[11] = chk.even;
    buf[12] = chk.odd;
    return buf;
}

test "Acaia parser validates dual checksum, stability bit, batched events, IDENT, notify req, heartbeat, and tare" {
    const f = encodeNotificationForTest(35.82, true);
    try std.testing.expectEqual(@as(u8, 0x00), f[10] & 0x01); // bit 0 == 0 means stable
    const s = parseNotification(&f) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f32, 35.82), s.weight_g, 0.01);
    try std.testing.expect(s.is_stable);

    const unstable_f = encodeNotificationForTest(-1.25, false);
    const unstable_s = parseNotification(&unstable_f) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f32, -1.25), unstable_s.weight_g, 0.01);
    try std.testing.expect(!unstable_s.is_stable);

    // Batched event frame: timer (0x07, 4 bytes) followed by weight (0x05, 7 bytes).
    var batched: [17]u8 = @splat(0);
    batched[0] = header_0;
    batched[1] = header_1;
    batched[2] = MsgType.event;
    batched[3] = 12;
    batched[4] = 0x07; // timer sub-event
    batched[5] = 0;
    batched[6] = 12;
    batched[7] = 5;
    batched[8] = 0x05; // weight sub-event
    std.mem.writeInt(u32, batched[9..13], 1850, .little);
    batched[13] = 2; // /100 -> 18.50 g
    batched[14] = 0; // stable positive
    const bchk = computeChecksum(batched[3..15]);
    batched[15] = bchk.even;
    batched[16] = bchk.odd;
    const bs = parseNotification(&batched) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f32, 18.50), bs.weight_g, 0.01);
    try std.testing.expect(bs.is_stable);

    var bad = f;
    bad[12] ^= 0x55;
    try std.testing.expectEqual(@as(?AcaiaSample, null), parseNotification(&bad));

    var id_buf: [20]u8 = undefined;
    const id_slice = encodeIdent(&id_buf);
    try std.testing.expectEqual(@as(usize, 20), id_slice.len);
    try std.testing.expectEqual(MsgType.ident, id_slice[2]);

    var ntf_buf: [14]u8 = undefined;
    const ntf_slice = encodeNotificationRequest(&ntf_buf);
    try std.testing.expectEqual(@as(usize, 14), ntf_slice.len);
    try std.testing.expectEqual(MsgType.event, ntf_slice[2]);

    var hb: [7]u8 = undefined;
    const hb_slice = encodeHeartbeat(&hb);
    try std.testing.expectEqual(@as(usize, 7), hb_slice.len);
    try std.testing.expectEqual(@as(u8, 0x02), hb_slice[5]);

    var tb: [6]u8 = undefined;
    const tare_slice = encodeTare(&tb);
    try std.testing.expectEqual(@as(usize, 6), tare_slice.len);
    try std.testing.expectEqual(MsgType.tare, tare_slice[2]);
}
