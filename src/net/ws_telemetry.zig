//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding RFC 6455 WebSocket upgrade handshake, frame
//! encoder/decoder (with client->server masking and ping/pong/close control
//! frames), and 10-20 Hz live espresso shot telemetry pusher.

const std = @import("std");
const state = @import("state.zig");

pub const ws_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
pub const accept_key_len: usize = 28; // Base64(SHA-1(20 bytes)) = 28 bytes
pub const max_telemetry_json_bytes: usize = 512;
pub const default_push_interval_ms: u32 = 50; // 20 Hz
pub const min_push_interval_ms: u32 = 50; // 20 Hz max rate
pub const max_push_interval_ms: u32 = 100; // 10 Hz min rate

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,

    pub fn fromU4(v: u4) ?Opcode {
        return switch (v) {
            0x0 => .continuation,
            0x1 => .text,
            0x2 => .binary,
            0x8 => .close,
            0x9 => .ping,
            0xA => .pong,
            else => null,
        };
    }

    pub fn isControl(self: Opcode) bool {
        return @backingInt(self) >= 0x8;
    }
};

pub const FrameHeader = struct {
    fin: bool = true,
    opcode: Opcode = .text,
    masked: bool = false,
    mask_key: [4]u8 = .{ 0, 0, 0, 0 },
    payload_len: usize = 0,
};

pub const DecodedFrame = struct {
    header: FrameHeader,
    payload: []u8,
    consumed: usize,
};

/// Compute the RFC 6455 `Sec-WebSocket-Accept` value from `client_key`.
pub fn computeAcceptKey(client_key: []const u8, out: *[accept_key_len]u8) state.NetError![]const u8 {
    if (client_key.len == 0 or client_key.len > 64) return error.InvalidHeader;
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(client_key);
    hasher.update(ws_guid);
    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    const encoded = std.base64.standard.Encoder.encode(out, &digest);
    return encoded;
}

/// Build an RFC 6455 `101 Switching Protocols` server handshake response.
pub fn buildServerHandshake(
    out: []u8,
    client_key: []const u8,
    subprotocol: ?[]const u8,
) state.NetError!usize {
    var accept_buf: [accept_key_len]u8 = undefined;
    const accept = try computeAcceptKey(client_key, &accept_buf);

    var pos: usize = 0;
    try append(out, &pos, "HTTP/1.1 101 Switching Protocols\r\n");
    try append(out, &pos, "Upgrade: websocket\r\n");
    try append(out, &pos, "Connection: Upgrade\r\n");
    try append(out, &pos, "Sec-WebSocket-Accept: ");
    try append(out, &pos, accept);
    try append(out, &pos, "\r\n");
    if (subprotocol) |sp| {
        if (sp.len > 0) {
            try append(out, &pos, "Sec-WebSocket-Protocol: ");
            try append(out, &pos, sp);
            try append(out, &pos, "\r\n");
        }
    }
    try append(out, &pos, "\r\n");
    return pos;
}

/// Validate a server `101 Switching Protocols` handshake against `client_key`.
pub fn validateServerHandshake(resp: []const u8, client_key: []const u8) state.NetError!bool {
    if (!std.mem.startsWith(u8, resp, "HTTP/1.1 101 ")) return false;
    var accept_buf: [accept_key_len]u8 = undefined;
    const expected = try computeAcceptKey(client_key, &accept_buf);

    var needle_buf: [64]u8 = undefined;
    var pos: usize = 0;
    try append(&needle_buf, &pos, "Sec-WebSocket-Accept: ");
    try append(&needle_buf, &pos, expected);
    return std.mem.indexOf(u8, resp, needle_buf[0..pos]) != null;
}

/// Encode a single RFC 6455 frame into `out`.
pub fn encodeFrame(out: []u8, hdr: FrameHeader, payload: []const u8) state.NetError!usize {
    if (hdr.opcode.isControl() and (!hdr.fin or payload.len > 125)) {
        return error.InvalidFrame;
    }

    var pos: usize = 0;
    const b0: u8 = (@as(u8, if (hdr.fin) 0x80 else 0x00)) | @backingInt(hdr.opcode);
    const mask_bit: u8 = if (hdr.masked) 0x80 else 0x00;

    const len_bytes: usize = if (payload.len <= 125)
        1
    else if (payload.len <= 65535)
        3
    else
        9;
    const mask_bytes: usize = if (hdr.masked) 4 else 0;
    const total = 1 + len_bytes + mask_bytes + payload.len;
    if (total > out.len) return error.BufferTooSmall;

    out[pos] = b0;
    pos += 1;

    if (payload.len <= 125) {
        out[pos] = mask_bit | @as(u8, @intCast(payload.len));
        pos += 1;
    } else if (payload.len <= 65535) {
        out[pos] = mask_bit | 126;
        pos += 1;
        std.mem.writeInt(u16, out[pos..][0..2], @intCast(payload.len), .big);
        pos += 2;
    } else {
        out[pos] = mask_bit | 127;
        pos += 1;
        std.mem.writeInt(u64, out[pos..][0..8], @intCast(payload.len), .big);
        pos += 8;
    }

    if (hdr.masked) {
        @memcpy(out[pos .. pos + 4], &hdr.mask_key);
        pos += 4;
        for (payload, 0..) |byte, i| {
            out[pos + i] = byte ^ hdr.mask_key[i & 3];
        }
    } else {
        @memcpy(out[pos .. pos + payload.len], payload);
    }
    pos += payload.len;
    return pos;
}

/// Decode one RFC 6455 frame from `raw`, unmasking into `payload_out`.
/// Returns `null` if more bytes are needed.
pub fn decodeFrame(raw: []const u8, payload_out: []u8) state.NetError!?DecodedFrame {
    if (raw.len < 2) return null;

    const b0 = raw[0];
    const b1 = raw[1];
    // Reject non-zero RSV bits (no extensions negotiated).
    if ((b0 & 0x70) != 0) return error.InvalidFrame;
    const fin = (b0 & 0x80) != 0;
    const opcode = Opcode.fromU4(@truncate(b0 & 0x0F)) orelse return error.InvalidFrame;
    const masked = (b1 & 0x80) != 0;
    const len7: u8 = b1 & 0x7F;

    var pos: usize = 2;
    var payload_len: usize = len7;
    if (len7 == 126) {
        if (raw.len < pos + 2) return null;
        payload_len = std.mem.readInt(u16, raw[pos..][0..2], .big);
        pos += 2;
    } else if (len7 == 127) {
        if (raw.len < pos + 8) return null;
        const len64 = std.mem.readInt(u64, raw[pos..][0..8], .big);
        if (len64 > payload_out.len) return error.PayloadTooLarge;
        payload_len = @intCast(len64);
        pos += 8;
    }

    if (opcode.isControl() and (!fin or payload_len > 125)) return error.InvalidFrame;

    var mask_key: [4]u8 = .{ 0, 0, 0, 0 };
    if (masked) {
        if (raw.len < pos + 4) return null;
        @memcpy(&mask_key, raw[pos .. pos + 4]);
        pos += 4;
    }

    if (raw.len < pos + payload_len) return null;
    if (payload_len > payload_out.len) return error.BufferTooSmall;

    const src = raw[pos .. pos + payload_len];
    if (masked) {
        for (src, 0..) |byte, i| {
            payload_out[i] = byte ^ mask_key[i & 3];
        }
    } else {
        @memcpy(payload_out[0..payload_len], src);
    }

    return .{
        .header = .{
            .fin = fin,
            .opcode = opcode,
            .masked = masked,
            .mask_key = mask_key,
            .payload_len = payload_len,
        },
        .payload = payload_out[0..payload_len],
        .consumed = pos + payload_len,
    };
}

/// Format a live espresso telemetry snapshot as compact JSON (zero-heap).
pub fn formatTelemetryJson(out: []u8, snap: state.TelemetrySnapshot) state.NetError![]const u8 {
    var pos: usize = 0;
    try append(out, &pos, "{\"mode\":\"");
    try append(out, &pos, snap.mode.asStr());
    try append(out, &pos, "\",\"temp_c_x100\":");
    try appendI64(out, &pos, snap.temp_c_x100);
    try append(out, &pos, ",\"target_c_x100\":");
    try appendI64(out, &pos, snap.target_temp_c_x100);
    try append(out, &pos, ",\"pressure_mbar\":");
    try appendU64(out, &pos, snap.pressure_bar_x1000);
    try append(out, &pos, ",\"flow_ml_s_x100\":");
    try appendU64(out, &pos, snap.flow_ml_s_x100);
    try append(out, &pos, ",\"weight_g_x10\":");
    try appendI64(out, &pos, snap.weight_g_x10);
    try append(out, &pos, ",\"shot_ms\":");
    try appendU64(out, &pos, snap.shot_elapsed_ms);
    try append(out, &pos, ",\"profile\":");
    try appendU64(out, &pos, snap.active_profile_id);
    try append(out, &pos, ",\"fault_flags\":");
    try appendU64(out, &pos, snap.fault_flags);
    try append(out, &pos, ",\"fault\":\"");
    try append(out, &pos, state.FaultFlags.primaryCode(snap.fault_flags));
    try append(out, &pos, "\",\"rtc_utc\":");
    try appendI64(out, &pos, snap.rtc_epoch_utc);
    try append(out, &pos, "}");
    return out[0..pos];
}

/// Rate-limited 10-20 Hz WebSocket telemetry pusher (zero heap).
pub const TelemetryStreamer = struct {
    interval_ms: u32 = default_push_interval_ms,
    last_push_ms: u64 = 0,
    has_pushed: bool = false,
    frames_sent: u32 = 0,
    json_buf: [max_telemetry_json_bytes]u8 = @splat(0),
    frame_buf: [max_telemetry_json_bytes + 16]u8 = @splat(0),

    pub fn init(interval_ms: u32) TelemetryStreamer {
        const clamped = std.math.clamp(interval_ms, min_push_interval_ms, max_push_interval_ms);
        return .{ .interval_ms = clamped };
    }

    pub fn isDue(self: *const TelemetryStreamer, now_ms: u64) bool {
        if (!self.has_pushed) return true;
        return now_ms >= self.last_push_ms + self.interval_ms;
    }

    /// Push a WebSocket text frame if `interval_ms` has elapsed.
    /// Returns bytes written on wire (0 if not due yet).
    pub fn pushIfDue(
        self: *TelemetryStreamer,
        stream: state.StreamTransport,
        snap: state.TelemetrySnapshot,
        now_ms: u64,
    ) state.NetError!usize {
        if (!self.isDue(now_ms)) return 0;
        const json = try formatTelemetryJson(&self.json_buf, snap);
        const n = try encodeFrame(&self.frame_buf, .{
            .fin = true,
            .opcode = .text,
            .masked = false,
            .payload_len = json.len,
        }, json);
        try stream.writeAll(self.frame_buf[0..n]);
        self.last_push_ms = now_ms;
        self.has_pushed = true;
        self.frames_sent +%= 1;
        return n;
    }

    /// Handle an incoming client control frame (responds to Ping with Pong,
    /// echoes Close). Returns `true` if the connection should close.
    pub fn handleClientFrame(
        self: *TelemetryStreamer,
        stream: state.StreamTransport,
        frame: DecodedFrame,
    ) state.NetError!bool {
        switch (frame.header.opcode) {
            .ping => {
                const n = try encodeFrame(&self.frame_buf, .{
                    .fin = true,
                    .opcode = .pong,
                    .masked = false,
                    .payload_len = frame.payload.len,
                }, frame.payload);
                try stream.writeAll(self.frame_buf[0..n]);
                return false;
            },
            .close => {
                const n = try encodeFrame(&self.frame_buf, .{
                    .fin = true,
                    .opcode = .close,
                    .masked = false,
                    .payload_len = 0,
                }, "");
                try stream.writeAll(self.frame_buf[0..n]);
                return true;
            },
            else => return false,
        }
    }
};

fn append(out: []u8, pos: *usize, s: []const u8) state.NetError!void {
    if (pos.* + s.len > out.len) return error.BufferTooSmall;
    @memcpy(out[pos.* .. pos.* + s.len], s);
    pos.* += s.len;
}

fn appendU64(out: []u8, pos: *usize, value: u64) state.NetError!void {
    var tmp: [24]u8 = undefined;
    var n: usize = 0;
    var v = value;
    if (v == 0) {
        tmp[0] = '0';
        n = 1;
    } else {
        while (v > 0) : (v /= 10) {
            tmp[n] = @intCast('0' + (v % 10));
            n += 1;
        }
    }
    if (pos.* + n > out.len) return error.BufferTooSmall;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        out[pos.* + i] = tmp[n - 1 - i];
    }
    pos.* += n;
}

fn appendI64(out: []u8, pos: *usize, value: i64) state.NetError!void {
    if (value < 0) {
        try append(out, pos, "-");
        const mag: u64 = @intCast(-@as(i128, value));
        try appendU64(out, pos, mag);
    } else {
        try appendU64(out, pos, @intCast(value));
    }
}

test "RFC 6455 Sec-WebSocket-Accept matches RFC test vector" {
    var accept: [accept_key_len]u8 = undefined;
    const got = try computeAcceptKey("dGhlIHNhbXBsZSBub25jZQ==", &accept);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", got);

    var hs_buf: [256]u8 = undefined;
    const n = try buildServerHandshake(&hs_buf, "dGhlIHNhbXBsZSBub25jZQ==", null);
    try std.testing.expect(try validateServerHandshake(hs_buf[0..n], "dGhlIHNhbXBsZSBub25jZQ=="));
}

test "WebSocket frame encode/decode masked round-trip and 20 Hz telemetry pacing" {
    var wire: [128]u8 = undefined;
    const mask = [4]u8{ 0x37, 0xfa, 0x21, 0x3d };
    const n = try encodeFrame(&wire, .{
        .fin = true,
        .opcode = .text,
        .masked = true,
        .mask_key = mask,
        .payload_len = 5,
    }, "Hello");
    var payload_out: [64]u8 = undefined;
    const dec = (try decodeFrame(wire[0..n], &payload_out)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Opcode.text, dec.header.opcode);
    try std.testing.expectEqualStrings("Hello", dec.payload);

    var pipe: state.MemoryPipe(1024) = .{};
    var streamer = TelemetryStreamer.init(50); // 20 Hz
    const snap: state.TelemetrySnapshot = .{
        .mode = .brewing,
        .temp_c_x100 = 9310,
        .pressure_bar_x1000 = 8950,
        .flow_ml_s_x100 = 185,
        .shot_elapsed_ms = 12500,
    };
    const w1 = try streamer.pushIfDue(pipe.transport(), snap, 1000);
    try std.testing.expect(w1 > 0);
    // 20 ms later -> throttled (not due yet at 20 Hz).
    const w2 = try streamer.pushIfDue(pipe.transport(), snap, 1020);
    try std.testing.expectEqual(@as(usize, 0), w2);
    // 50 ms later -> pushes second frame.
    const w3 = try streamer.pushIfDue(pipe.transport(), snap, 1050);
    try std.testing.expect(w3 > 0);
    try std.testing.expectEqual(@as(u32, 2), streamer.frames_sent);
}
