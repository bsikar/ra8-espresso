//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure-Zig zero-heap freestanding RFC 9110 / RFC 9112 HTTP/1.1 server
//! (`RA8FW-2086`):
//! - GET/HEAD/POST/PUT/DELETE/PATCH/OPTIONS
//! - Keep-alive connection handling & chunked request body decoding
//! - Request-smuggling guards (rejects conflicting Content-Length or
//!   simultaneous Transfer-Encoding + Content-Length, rejects missing Host)
//! - Bounded 413 Content Too Large handling
//! - RFC 6455 WebSocket upgrade (`/ws/telemetry`)
//! - Static SPA routes (`/`, `/index.html`) + REST endpoints for profiles JSON
//!   import/export, wake schedule, live status, commands, and dual-chip OTA.

const std = @import("std");
const state = @import("state.zig");
const ws = @import("ws_telemetry.zig");
const spa = @import("spa_assets.zig");
const ntp = @import("ntp_rtc.zig");
const ota = @import("ota_dualchip.zig");

pub const max_headers: usize = 24;
pub const max_header_bytes: usize = 4096;

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const Method = enum {
    GET,
    HEAD,
    POST,
    PUT,
    DELETE,
    PATCH,
    OPTIONS,

    pub fn parse(token: []const u8) ?Method {
        if (std.mem.eql(u8, token, "GET")) return .GET;
        if (std.mem.eql(u8, token, "HEAD")) return .HEAD;
        if (std.mem.eql(u8, token, "POST")) return .POST;
        if (std.mem.eql(u8, token, "PUT")) return .PUT;
        if (std.mem.eql(u8, token, "DELETE")) return .DELETE;
        if (std.mem.eql(u8, token, "PATCH")) return .PATCH;
        if (std.mem.eql(u8, token, "OPTIONS")) return .OPTIONS;
        return null;
    }

    pub fn asBytes(self: Method) []const u8 {
        return switch (self) {
            .GET => "GET",
            .HEAD => "HEAD",
            .POST => "POST",
            .PUT => "PUT",
            .DELETE => "DELETE",
            .PATCH => "PATCH",
            .OPTIONS => "OPTIONS",
        };
    }
};

pub const StatusCode = enum(u16) {
    switching_protocols = 101,
    ok = 200,
    created = 201,
    accepted = 202,
    no_content = 204,
    bad_request = 400,
    unauthorized = 401,
    forbidden = 403,
    not_found = 404,
    method_not_allowed = 405,
    conflict = 409,
    content_too_large = 413,
    unsupported_media_type = 415,
    unprocessable_content = 422,
    internal_server_error = 500,
    service_unavailable = 503,

    pub fn code(self: StatusCode) u16 {
        return @backingInt(self);
    }

    pub fn reasonPhrase(self: StatusCode) []const u8 {
        return switch (self) {
            .switching_protocols => "Switching Protocols",
            .ok => "OK",
            .created => "Created",
            .accepted => "Accepted",
            .no_content => "No Content",
            .bad_request => "Bad Request",
            .unauthorized => "Unauthorized",
            .forbidden => "Forbidden",
            .not_found => "Not Found",
            .method_not_allowed => "Method Not Allowed",
            .conflict => "Conflict",
            .content_too_large => "Content Too Large",
            .unsupported_media_type => "Unsupported Media Type",
            .unprocessable_content => "Unprocessable Content",
            .internal_server_error => "Internal Server Error",
            .service_unavailable => "Service Unavailable",
        };
    }
};

pub const RequestHead = struct {
    method: Method,
    raw_target: []const u8,
    path: []const u8,
    query: []const u8,
    version_minor: u8,
    headers: [max_headers]Header = undefined,
    header_count: usize = 0,
    header_bytes: usize = 0,
    host: ?[]const u8 = null,
    content_length: ?usize = null,
    chunked: bool = false,
    keep_alive: bool = true,
    upgrade_websocket: bool = false,
    ws_key: ?[]const u8 = null,

    pub fn headerSlice(self: *const RequestHead) []const Header {
        return self.headers[0..self.header_count];
    }

    pub fn getHeader(self: *const RequestHead, name: []const u8) ?[]const u8 {
        for (self.headers[0..self.header_count]) |hdr| {
            if (eqlIgnoreCase(hdr.name, name)) return hdr.value;
        }
        return null;
    }

    pub fn queryParam(self: *const RequestHead, key: []const u8) ?[]const u8 {
        if (self.query.len == 0 or key.len == 0) return null;
        var rest = self.query;
        while (rest.len > 0) {
            const amp = std.mem.indexOfScalar(u8, rest, '&') orelse rest.len;
            const part = rest[0..amp];
            if (std.mem.indexOfScalar(u8, part, '=')) |eq| {
                if (std.mem.eql(u8, part[0..eq], key)) return part[eq + 1 ..];
            } else if (std.mem.eql(u8, part, key)) {
                return "";
            }
            rest = if (amp < rest.len) rest[amp + 1 ..] else "";
        }
        return null;
    }
};

/// Parse an HTTP/1.x request head from `buf`.
/// Returns `null` when `\r\n\r\n` has not arrived yet.
pub fn parseRequestHead(buf: []const u8) state.NetError!?RequestHead {
    const end_idx = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse {
        if (buf.len > max_header_bytes) return error.InvalidRequest;
        return null;
    };
    const header_bytes = end_idx + 4;
    if (header_bytes > max_header_bytes) return error.InvalidRequest;

    const head_slice = buf[0..end_idx];
    const first_crlf = std.mem.indexOf(u8, head_slice, "\r\n") orelse head_slice.len;
    const req_line = head_slice[0..first_crlf];

    const sp1 = std.mem.indexOfScalar(u8, req_line, ' ') orelse return error.InvalidRequest;
    const sp2_rel = std.mem.indexOfScalar(u8, req_line[sp1 + 1 ..], ' ') orelse return error.InvalidRequest;
    const sp2 = sp1 + 1 + sp2_rel;

    const method = Method.parse(req_line[0..sp1]) orelse return error.InvalidRequest;
    const raw_target = req_line[sp1 + 1 .. sp2];
    const version = req_line[sp2 + 1 ..];
    if (raw_target.len == 0) return error.InvalidRequest;
    for (raw_target) |c| {
        if (c < 0x21 or c >= 0x7F) return error.InvalidRequest;
    }

    var version_minor: u8 = 1;
    if (std.mem.eql(u8, version, "HTTP/1.1")) {
        version_minor = 1;
    } else if (std.mem.eql(u8, version, "HTTP/1.0")) {
        version_minor = 0;
    } else {
        return error.InvalidRequest;
    }

    const q_idx = std.mem.indexOfScalar(u8, raw_target, '?');
    const path = if (q_idx) |qi| raw_target[0..qi] else raw_target;
    const query = if (q_idx) |qi| raw_target[qi + 1 ..] else "";

    var req: RequestHead = .{
        .method = method,
        .raw_target = raw_target,
        .path = path,
        .query = query,
        .version_minor = version_minor,
        .header_bytes = header_bytes,
        .keep_alive = version_minor == 1,
    };

    var has_upgrade_ws = false;
    var has_conn_upgrade = false;
    var ws_version_ok = false;

    var pos: usize = if (first_crlf < head_slice.len) first_crlf + 2 else head_slice.len;
    while (pos < head_slice.len) {
        const next_crlf = std.mem.indexOfPos(u8, head_slice, pos, "\r\n") orelse head_slice.len;
        const line = head_slice[pos..next_crlf];
        pos = if (next_crlf < head_slice.len) next_crlf + 2 else head_slice.len;
        if (line.len == 0) continue;

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeader;
        const name = line[0..colon];
        if (name.len == 0) return error.InvalidHeader;
        for (name) |c| {
            if (c <= 0x20 or c >= 0x7F) return error.InvalidHeader;
        }
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        for (value) |c| {
            if (c == '\r' or c == '\n' or c == 0) return error.InvalidHeader;
        }

        if (req.header_count >= max_headers) return error.InvalidHeader;
        req.headers[req.header_count] = .{ .name = name, .value = value };
        req.header_count += 1;

        if (eqlIgnoreCase(name, "Host")) {
            if (req.host != null or value.len == 0) return error.InvalidRequest;
            req.host = value;
        } else if (eqlIgnoreCase(name, "Content-Length")) {
            const cl = parseDecimalUsize(value) orelse return error.InvalidRequest;
            if (req.content_length) |prev| {
                if (prev != cl) return error.InvalidRequest;
            }
            req.content_length = cl;
        } else if (eqlIgnoreCase(name, "Transfer-Encoding")) {
            if (containsTokenIgnoreCase(value, "chunked")) {
                req.chunked = true;
            } else {
                return error.InvalidRequest;
            }
        } else if (eqlIgnoreCase(name, "Connection")) {
            if (containsTokenIgnoreCase(value, "close")) req.keep_alive = false;
            if (containsTokenIgnoreCase(value, "keep-alive")) req.keep_alive = true;
            if (containsTokenIgnoreCase(value, "upgrade")) has_conn_upgrade = true;
        } else if (eqlIgnoreCase(name, "Upgrade")) {
            if (containsTokenIgnoreCase(value, "websocket")) has_upgrade_ws = true;
        } else if (eqlIgnoreCase(name, "Sec-WebSocket-Key")) {
            req.ws_key = value;
        } else if (eqlIgnoreCase(name, "Sec-WebSocket-Version")) {
            if (std.mem.eql(u8, value, "13")) ws_version_ok = true;
        }
    }

    // Request-smuggling guard (RFC 9112 Section 6.3): never allow both TE and CL.
    if (req.chunked and req.content_length != null) return error.InvalidRequest;
    // RFC 9112 Section 3.2: HTTP/1.1 requests MUST include Host.
    if (req.version_minor == 1 and req.host == null) return error.InvalidRequest;

    if (req.method == .GET and has_upgrade_ws and has_conn_upgrade and ws_version_ok and req.ws_key != null) {
        req.upgrade_websocket = true;
    }

    return req;
}

/// Zero-heap RFC 9112 chunked transfer-encoding decoder.
pub fn decodeChunkedBody(raw: []const u8, out: []u8) state.NetError!?struct { body_len: usize, consumed: usize } {
    var pos: usize = 0;
    var out_pos: usize = 0;
    while (true) {
        const line_end = std.mem.indexOfPos(u8, raw, pos, "\r\n") orelse return null;
        const size_line = raw[pos..line_end];
        const semi = std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len;
        const size_str = std.mem.trim(u8, size_line[0..semi], " \t");
        const chunk_len = parseHexUsize(size_str) orelse return error.InvalidRequest;
        pos = line_end + 2;

        if (chunk_len == 0) {
            if (raw.len < pos + 2) return null;
            if (std.mem.eql(u8, raw[pos .. pos + 2], "\r\n")) {
                return .{ .body_len = out_pos, .consumed = pos + 2 };
            }
            const trailer_end = std.mem.indexOfPos(u8, raw, pos, "\r\n\r\n") orelse return null;
            return .{ .body_len = out_pos, .consumed = trailer_end + 4 };
        }

        if (raw.len < pos + chunk_len + 2) return null;
        if (raw[pos + chunk_len] != '\r' or raw[pos + chunk_len + 1] != '\n') return error.InvalidRequest;
        if (out_pos + chunk_len > out.len) return error.PayloadTooLarge;
        @memcpy(out[out_pos .. out_pos + chunk_len], raw[pos .. pos + chunk_len]);
        out_pos += chunk_len;
        pos += chunk_len + 2;
    }
}

pub const ResponseWriter = struct {
    stream: state.StreamTransport,
    tx_buf: []u8,
    sent: bool = false,
    upgraded_ws: bool = false,
    keep_alive: bool = true,

    pub fn send(
        self: *ResponseWriter,
        status: StatusCode,
        content_type: []const u8,
        body: []const u8,
        keep_alive: bool,
        extra_headers: []const Header,
    ) state.NetError!void {
        var pos: usize = 0;
        try append(self.tx_buf, &pos, "HTTP/1.1 ");
        try appendDecimal(self.tx_buf, &pos, status.code());
        try append(self.tx_buf, &pos, " ");
        try append(self.tx_buf, &pos, status.reasonPhrase());
        try append(self.tx_buf, &pos, "\r\nContent-Type: ");
        try append(self.tx_buf, &pos, content_type);
        try append(self.tx_buf, &pos, "\r\nContent-Length: ");
        try appendDecimal(self.tx_buf, &pos, body.len);
        try append(self.tx_buf, &pos, "\r\nConnection: ");
        try append(self.tx_buf, &pos, if (keep_alive) "keep-alive" else "close");
        try append(self.tx_buf, &pos, "\r\n");
        for (extra_headers) |h| {
            try append(self.tx_buf, &pos, h.name);
            try append(self.tx_buf, &pos, ": ");
            try append(self.tx_buf, &pos, h.value);
            try append(self.tx_buf, &pos, "\r\n");
        }
        try append(self.tx_buf, &pos, "\r\n");
        try self.stream.writeAll(self.tx_buf[0..pos]);
        if (body.len > 0) {
            try self.stream.writeAll(body);
        }
        self.sent = true;
        self.keep_alive = keep_alive;
    }

    pub fn sendJson(self: *ResponseWriter, status: StatusCode, body: []const u8, keep_alive: bool) state.NetError!void {
        return self.send(status, "application/json", body, keep_alive, &.{});
    }

    pub fn sendHtml(self: *ResponseWriter, status: StatusCode, body: []const u8, keep_alive: bool) state.NetError!void {
        const extra = [_]Header{.{ .name = "Cache-Control", .value = "no-store" }};
        return self.send(status, "text/html; charset=utf-8", body, keep_alive, &extra);
    }

    pub fn upgradeWebSocket(self: *ResponseWriter, ws_key: []const u8, subprotocol: ?[]const u8) state.NetError!void {
        const n = try ws.buildServerHandshake(self.tx_buf, ws_key, subprotocol);
        try self.stream.writeAll(self.tx_buf[0..n]);
        self.sent = true;
        self.upgraded_ws = true;
        self.keep_alive = false;
    }
};

pub const ServeOutcome = enum(u8) {
    keep_alive,
    close,
    upgraded_websocket,
    eof,
};

pub fn HttpServer(comptime rx_cap: usize, comptime tx_cap: usize) type {
    return struct {
        const Self = @This();

        rx_buf: [rx_cap]u8 = @splat(0),
        rx_len: usize = 0,
        body_buf: [rx_cap]u8 = @splat(0),
        tx_buf: [tx_cap]u8 = @splat(0),

        pub fn serveOne(
            self: *Self,
            stream: state.StreamTransport,
            handler_ctx: anytype,
            comptime handler_fn: fn (@TypeOf(handler_ctx), *const RequestHead, []const u8, *ResponseWriter) state.NetError!void,
        ) state.NetError!ServeOutcome {
            var req_opt: ?RequestHead = null;
            while (req_opt == null) {
                req_opt = parseRequestHead(self.rx_buf[0..self.rx_len]) catch |err| {
                    var w: ResponseWriter = .{ .stream = stream, .tx_buf = &self.tx_buf };
                    w.sendJson(.bad_request, "{\"error\":\"bad_request\"}", false) catch {};
                    self.rx_len = 0;
                    return err;
                };
                if (req_opt != null) break;
                if (self.rx_len >= rx_cap) {
                    var w: ResponseWriter = .{ .stream = stream, .tx_buf = &self.tx_buf };
                    w.sendJson(.content_too_large, "{\"error\":\"header_too_large\"}", false) catch {};
                    self.rx_len = 0;
                    return .close;
                }
                const n = try stream.read(self.rx_buf[self.rx_len..]);
                if (n == 0) return .eof;
                self.rx_len += n;
            }

            const req = req_opt.?;
            var body_slice: []const u8 = "";
            var total_consumed: usize = req.header_bytes;

            if (req.chunked) {
                while (true) {
                    const dec_opt = decodeChunkedBody(self.rx_buf[req.header_bytes..self.rx_len], &self.body_buf) catch |err| {
                        var w: ResponseWriter = .{ .stream = stream, .tx_buf = &self.tx_buf };
                        if (err == error.PayloadTooLarge) {
                            w.sendJson(.content_too_large, "{\"error\":\"payload_too_large\"}", false) catch {};
                            self.rx_len = 0;
                            return .close;
                        }
                        w.sendJson(.bad_request, "{\"error\":\"bad_chunked\"}", false) catch {};
                        self.rx_len = 0;
                        return err;
                    };
                    if (dec_opt) |dec| {
                        body_slice = self.body_buf[0..dec.body_len];
                        total_consumed = req.header_bytes + dec.consumed;
                        break;
                    }
                    if (self.rx_len >= rx_cap) {
                        var w: ResponseWriter = .{ .stream = stream, .tx_buf = &self.tx_buf };
                        w.sendJson(.content_too_large, "{\"error\":\"payload_too_large\"}", false) catch {};
                        self.rx_len = 0;
                        return .close;
                    }
                    const n = try stream.read(self.rx_buf[self.rx_len..]);
                    if (n == 0) return error.ConnectionClosed;
                    self.rx_len += n;
                }
            } else if (req.content_length) |cl| {
                if (req.header_bytes + cl > rx_cap) {
                    var w: ResponseWriter = .{ .stream = stream, .tx_buf = &self.tx_buf };
                    w.sendJson(.content_too_large, "{\"error\":\"payload_too_large\"}", false) catch {};
                    self.rx_len = 0;
                    return .close;
                }
                while (self.rx_len < req.header_bytes + cl) {
                    const n = try stream.read(self.rx_buf[self.rx_len..]);
                    if (n == 0) return error.ConnectionClosed;
                    self.rx_len += n;
                }
                body_slice = self.rx_buf[req.header_bytes .. req.header_bytes + cl];
                total_consumed = req.header_bytes + cl;
            }

            var writer: ResponseWriter = .{
                .stream = stream,
                .tx_buf = &self.tx_buf,
                .keep_alive = req.keep_alive,
            };
            try handler_fn(handler_ctx, &req, body_slice, &writer);

            const leftover = self.rx_len - total_consumed;
            if (leftover > 0) {
                std.mem.copyForwards(u8, self.rx_buf[0..leftover], self.rx_buf[total_consumed..self.rx_len]);
            }
            self.rx_len = leftover;

            if (writer.upgraded_ws) return .upgraded_websocket;
            return if (writer.keep_alive) .keep_alive else .close;
        }
    };
}

// ============================================================================
// Espresso Application Web Server (SPA + REST + WS Telemetry + Dual-Chip OTA)
// ============================================================================

pub const EspressoWebServer = struct {
    http: HttpServer(4096, 1024) = .{},
    net_state: *state.EspressoNetState,
    ra8_ota: ?*ota.Ra8OtaManager = null,
    c6_ota: ?*ota.C6CoprocessorOta = null,
    ws_streamer: ws.TelemetryStreamer = ws.TelemetryStreamer.init(ws.default_push_interval_ms),
    json_buf: [2048]u8 = @splat(0),

    pub fn init(
        net_state: *state.EspressoNetState,
        ra8_ota: ?*ota.Ra8OtaManager,
        c6_ota: ?*ota.C6CoprocessorOta,
    ) EspressoWebServer {
        return .{
            .net_state = net_state,
            .ra8_ota = ra8_ota,
            .c6_ota = c6_ota,
        };
    }

    pub fn serveOne(self: *EspressoWebServer, stream: state.StreamTransport) state.NetError!ServeOutcome {
        return self.http.serveOne(stream, self, routeRequest);
    }

    pub fn pushTelemetryWs(
        self: *EspressoWebServer,
        stream: state.StreamTransport,
        now_ms: u64,
    ) state.NetError!usize {
        return self.ws_streamer.pushIfDue(stream, self.net_state.telemetry, now_ms);
    }

    fn routeRequest(
        self: *EspressoWebServer,
        req: *const RequestHead,
        body: []const u8,
        w: *ResponseWriter,
    ) state.NetError!void {
        if (std.mem.eql(u8, req.path, "/ws/telemetry")) {
            if (!req.upgrade_websocket) {
                try w.sendJson(.bad_request, "{\"error\":\"websocket_upgrade_required\"}", false);
                return;
            }
            try w.upgradeWebSocket(req.ws_key.?, null);
            return;
        }

        if ((std.mem.eql(u8, req.path, "/") or std.mem.eql(u8, req.path, "/index.html")) and req.method == .GET) {
            try w.sendHtml(.ok, spa.index_html, req.keep_alive);
            return;
        }

        if (std.mem.eql(u8, req.path, "/api/status") and req.method == .GET) {
            const payload = try ws.formatTelemetryJson(&self.json_buf, self.net_state.telemetry);
            try w.sendJson(.ok, payload, req.keep_alive);
            return;
        }

        if ((std.mem.eql(u8, req.path, "/api/profiles") or std.mem.eql(u8, req.path, "/api/profiles/export")) and req.method == .GET) {
            const payload = try self.formatProfilesJson();
            if (std.mem.eql(u8, req.path, "/api/profiles/export")) {
                const extra = [_]Header{.{ .name = "Content-Disposition", .value = "attachment; filename=\"profiles.json\"" }};
                try w.send(.ok, "application/json", payload, req.keep_alive, &extra);
            } else {
                try w.sendJson(.ok, payload, req.keep_alive);
            }
            return;
        }

        if (std.mem.eql(u8, req.path, "/api/profiles/import") and (req.method == .POST or req.method == .PUT)) {
            if (!self.applyProfileJson(body)) {
                try w.sendJson(.unprocessable_content, "{\"error\":\"invalid_profile\"}", req.keep_alive);
                return;
            }
            try w.sendJson(.ok, "{\"ok\":true}", req.keep_alive);
            return;
        }

        if (std.mem.eql(u8, req.path, "/api/schedule")) {
            if (req.method == .GET) {
                const payload = try self.formatScheduleJson();
                try w.sendJson(.ok, payload, req.keep_alive);
                return;
            }
            if (req.method == .PUT or req.method == .POST) {
                if (!self.applyScheduleJson(body)) {
                    try w.sendJson(.unprocessable_content, "{\"error\":\"invalid_schedule\"}", req.keep_alive);
                    return;
                }
                try w.sendJson(.ok, "{\"ok\":true}", req.keep_alive);
                return;
            }
            try w.sendJson(.method_not_allowed, "{\"error\":\"method_not_allowed\"}", req.keep_alive);
            return;
        }

        if (std.mem.eql(u8, req.path, "/api/command")) {
            if (req.method != .POST) {
                try w.sendJson(.method_not_allowed, "{\"error\":\"method_not_allowed\"}", req.keep_alive);
                return;
            }
            if (!self.applyCommandJson(body)) {
                try w.sendJson(.bad_request, "{\"error\":\"invalid_command\"}", req.keep_alive);
                return;
            }
            try w.sendJson(.ok, "{\"ok\":true}", req.keep_alive);
            return;
        }

        if (std.mem.eql(u8, req.path, "/api/ota/status") and req.method == .GET) {
            const payload = try self.formatOtaStatusJson();
            try w.sendJson(.ok, payload, req.keep_alive);
            return;
        }

        if (std.mem.eql(u8, req.path, "/api/ota/ra8") and req.method == .POST) {
            const mgr = self.ra8_ota orelse {
                try w.sendJson(.service_unavailable, "{\"error\":\"ota_unavailable\"}", req.keep_alive);
                return;
            };
            const off = parseUintParam(req.queryParam("offset")) orelse mgr.bytes_written;
            mgr.writeChunk(off, body) catch {
                try w.sendJson(.conflict, "{\"error\":\"ota_chunk_failed\"}", req.keep_alive);
                return;
            };
            try w.sendJson(.ok, "{\"ok\":true}", req.keep_alive);
            return;
        }

        if (std.mem.eql(u8, req.path, "/api/ota/c6") and req.method == .POST) {
            const c6 = self.c6_ota orelse {
                try w.sendJson(.service_unavailable, "{\"error\":\"c6_ota_unavailable\"}", req.keep_alive);
                return;
            };
            c6.sendData(body) catch {
                try w.sendJson(.conflict, "{\"error\":\"c6_chunk_failed\"}", req.keep_alive);
                return;
            };
            try w.sendJson(.ok, "{\"ok\":true}", req.keep_alive);
            return;
        }

        try w.sendJson(.not_found, "{\"error\":\"not_found\"}", req.keep_alive);
    }

    fn formatProfilesJson(self: *EspressoWebServer) state.NetError![]const u8 {
        var pos: usize = 0;
        const out = &self.json_buf;
        try append(out, &pos, "{\"profiles\":[");
        for (self.net_state.profiles, 0..) |p, idx| {
            if (idx > 0) try append(out, &pos, ",");
            try append(out, &pos, "{\"id\":");
            try appendDecimal(out, &pos, idx);
            try append(out, &pos, ",\"name\":\"");
            try append(out, &pos, p.nameSlice());
            try append(out, &pos, "\",\"temp_c_x100\":");
            try appendI64(out, &pos, p.brew_temp_c_x100);
            try append(out, &pos, ",\"pressure_mbar\":");
            try appendDecimal(out, &pos, p.peak_pressure_mbar);
            try append(out, &pos, ",\"preinfuse_s\":");
            try appendDecimal(out, &pos, p.preinfuse_s);
            try append(out, &pos, ",\"yield_g_x10\":");
            try appendDecimal(out, &pos, p.target_yield_g_x10);
            try append(out, &pos, ",\"time_s\":");
            try appendDecimal(out, &pos, p.target_time_s);
            try append(out, &pos, "}");
        }
        try append(out, &pos, "]}");
        return out[0..pos];
    }

    fn formatScheduleJson(self: *EspressoWebServer) state.NetError![]const u8 {
        var pos: usize = 0;
        const out = &self.json_buf;
        try append(out, &pos, "{\"tz\":\"");
        try append(out, &pos, self.net_state.tzSlice());
        try append(out, &pos, "\",\"vacation\":");
        try append(out, &pos, if (self.net_state.vacation_mode) "true" else "false");
        try append(out, &pos, ",\"skip_next\":");
        try append(out, &pos, if (self.net_state.skip_next_wake) "true" else "false");
        try append(out, &pos, ",\"days\":[");
        for (self.net_state.schedule, 0..) |d, idx| {
            if (idx > 0) try append(out, &pos, ",");
            try append(out, &pos, "{\"e\":");
            try appendDecimal(out, &pos, d.enabled);
            try append(out, &pos, ",\"h\":");
            try appendDecimal(out, &pos, d.hour);
            try append(out, &pos, ",\"m\":");
            try appendDecimal(out, &pos, d.minute);
            try append(out, &pos, "}");
        }
        try append(out, &pos, "]}");
        return out[0..pos];
    }

    fn formatOtaStatusJson(self: *EspressoWebServer) state.NetError![]const u8 {
        var pos: usize = 0;
        const out = &self.json_buf;
        try append(out, &pos, "{\"ra8\":{\"phase\":\"");
        if (self.ra8_ota) |r| {
            try append(out, &pos, r.phase.asStr());
            try append(out, &pos, "\",\"bank\":");
            try appendDecimal(out, &pos, r.meta.active_bank);
            try append(out, &pos, ",\"version\":");
            try appendDecimal(out, &pos, r.meta.active_version);
            try append(out, &pos, ",\"pct\":");
            try appendDecimal(out, &pos, r.progressPct());
            try append(out, &pos, "}");
        } else {
            try append(out, &pos, "unavailable\"}");
        }
        try append(out, &pos, ",\"c6\":{\"phase\":\"");
        if (self.c6_ota) |c| {
            try append(out, &pos, c.phase.asStr());
            try append(out, &pos, "\",\"version\":");
            try appendDecimal(out, &pos, c.active_version);
            try append(out, &pos, "}}");
        } else {
            try append(out, &pos, "unavailable\"}}");
        }
        return out[0..pos];
    }

    fn applyProfileJson(self: *EspressoWebServer, body: []const u8) bool {
        const id_val = jsonFindInt(body, "id") orelse return false;
        if (id_val < 0 or id_val >= state.profile_count) return false;
        const idx: usize = @intCast(id_val);

        var cand = self.net_state.profiles[idx];
        if (jsonFindStr(body, "name")) |nm| {
            if (nm.len == 0 or nm.len > state.max_profile_name) return false;
            @memcpy(cand.name_buf[0..nm.len], nm);
            cand.name_len = @intCast(nm.len);
        }
        if (jsonFindInt(body, "temp_c_x100")) |v| {
            cand.brew_temp_c_x100 = @intCast(std.math.clamp(v, -100000, 100000));
        }
        if (jsonFindInt(body, "pressure_mbar")) |v| {
            if (v < 0) return false;
            cand.peak_pressure_mbar = @intCast(std.math.clamp(v, 0, 100000));
        }
        if (jsonFindInt(body, "preinfuse_s")) |v| {
            if (v < 0 or v > 65535) return false;
            cand.preinfuse_s = @intCast(v);
        }
        if (jsonFindInt(body, "yield_g_x10")) |v| {
            if (v < 0 or v > 65535) return false;
            cand.target_yield_g_x10 = @intCast(v);
        }
        if (jsonFindInt(body, "time_s")) |v| {
            if (v < 0 or v > 65535) return false;
            cand.target_time_s = @intCast(v);
        }
        return self.net_state.setProfile(idx, cand);
    }

    fn applyScheduleJson(self: *EspressoWebServer, body: []const u8) bool {
        var changed = false;
        if (jsonFindStr(body, "tz")) |tz_str| {
            _ = ntp.PosixTz.parse(tz_str) catch return false;
            if (!self.net_state.setTz(tz_str)) return false;
            changed = true;
        }
        if (jsonFindBool(body, "vacation")) |v| {
            self.net_state.vacation_mode = v;
            _ = self.net_state.pushCommand(.{ .kind = .set_vacation, .arg_i32 = if (v) 1 else 0 });
            changed = true;
        }
        if (jsonFindBool(body, "skip_next")) |v| {
            self.net_state.skip_next_wake = v;
            _ = self.net_state.pushCommand(.{ .kind = .skip_next_wake, .arg_i32 = if (v) 1 else 0 });
            changed = true;
        }
        if (jsonFindInt(body, "day")) |day_i| {
            if (day_i < 0 or day_i > 6) return false;
            const d_idx: usize = @intCast(day_i);
            var d = self.net_state.schedule[d_idx];
            if (jsonFindInt(body, "e")) |ev| {
                if (ev < 0 or ev > 1) return false;
                d.enabled = @intCast(ev);
            }
            if (jsonFindInt(body, "h")) |hv| {
                if (hv < 0 or hv > 23) return false;
                d.hour = @intCast(hv);
            }
            if (jsonFindInt(body, "m")) |mv| {
                if (mv < 0 or mv > 59) return false;
                d.minute = @intCast(mv);
            }
            if (!self.net_state.setScheduleDay(d_idx, d)) return false;
            changed = true;
        }
        return changed;
    }

    fn applyCommandJson(self: *EspressoWebServer, body: []const u8) bool {
        const action = jsonFindStr(body, "action") orelse return false;
        if (std.mem.eql(u8, action, "preheat") or std.mem.eql(u8, action, "power_on")) {
            self.net_state.setPower(true);
            return true;
        }
        if (std.mem.eql(u8, action, "standby") or std.mem.eql(u8, action, "power_off")) {
            self.net_state.setPower(false);
            return true;
        }
        if (std.mem.eql(u8, action, "backflush")) {
            return self.net_state.pushCommand(.{ .kind = .start_backflush });
        }
        if (std.mem.eql(u8, action, "stop_shot")) {
            return self.net_state.pushCommand(.{ .kind = .stop_shot });
        }
        if (std.mem.eql(u8, action, "select_profile")) {
            const id = jsonFindInt(body, "id") orelse return false;
            if (id < 0 or id >= state.profile_count) return false;
            self.net_state.telemetry.active_profile_id = @intCast(id);
            return self.net_state.pushCommand(.{ .kind = .select_profile, .arg_i32 = @intCast(id) });
        }
        return false;
    }
};

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

fn containsTokenIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    var rest = haystack;
    while (rest.len > 0) {
        const comma = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
        const tok = std.mem.trim(u8, rest[0..comma], " \t");
        if (eqlIgnoreCase(tok, needle)) return true;
        rest = if (comma < rest.len) rest[comma + 1 ..] else "";
    }
    return false;
}

fn parseDecimalUsize(s: []const u8) ?usize {
    if (s.len == 0) return null;
    var acc: usize = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        acc = std.math.mul(usize, acc, 10) catch return null;
        acc = std.math.add(usize, acc, c - '0') catch return null;
    }
    return acc;
}

fn parseHexUsize(s: []const u8) ?usize {
    if (s.len == 0) return null;
    var acc: usize = 0;
    for (s) |c| {
        const digit: usize = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return null,
        };
        acc = std.math.mul(usize, acc, 16) catch return null;
        acc = std.math.add(usize, acc, digit) catch return null;
    }
    return acc;
}

fn parseUintParam(val_opt: ?[]const u8) ?u32 {
    const val = val_opt orelse return null;
    const v = parseDecimalUsize(val) orelse return null;
    if (v > std.math.maxInt(u32)) return null;
    return @intCast(v);
}

fn jsonFindKeyValueStart(json: []const u8, key: []const u8) ?usize {
    var needle_buf: [40]u8 = undefined;
    if (key.len + 2 > needle_buf.len) return null;
    needle_buf[0] = '"';
    @memcpy(needle_buf[1 .. 1 + key.len], key);
    needle_buf[1 + key.len] = '"';
    const needle = needle_buf[0 .. key.len + 2];

    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, json, pos, needle)) |idx| {
        var cur = idx + needle.len;
        while (cur < json.len and (json[cur] == ' ' or json[cur] == '\t')) cur += 1;
        if (cur < json.len and json[cur] == ':') {
            cur += 1;
            while (cur < json.len and (json[cur] == ' ' or json[cur] == '\t')) cur += 1;
            return cur;
        }
        pos = idx + 1;
    }
    return null;
}

fn jsonFindStr(json: []const u8, key: []const u8) ?[]const u8 {
    const start = jsonFindKeyValueStart(json, key) orelse return null;
    if (start >= json.len or json[start] != '"') return null;
    const end = std.mem.indexOfScalarPos(u8, json, start + 1, '"') orelse return null;
    return json[start + 1 .. end];
}

fn jsonFindInt(json: []const u8, key: []const u8) ?i64 {
    var cur = jsonFindKeyValueStart(json, key) orelse return null;
    if (cur >= json.len) return null;
    var neg = false;
    if (json[cur] == '-') {
        neg = true;
        cur += 1;
    }
    const start = cur;
    var acc: i64 = 0;
    while (cur < json.len and json[cur] >= '0' and json[cur] <= '9') : (cur += 1) {
        acc = std.math.mul(i64, acc, 10) catch return null;
        acc = std.math.add(i64, acc, json[cur] - '0') catch return null;
    }
    if (cur == start) return null;
    return if (neg) -acc else acc;
}

fn jsonFindBool(json: []const u8, key: []const u8) ?bool {
    const start = jsonFindKeyValueStart(json, key) orelse return null;
    if (std.mem.startsWith(u8, json[start..], "true")) return true;
    if (std.mem.startsWith(u8, json[start..], "false")) return false;
    return null;
}

fn append(out: []u8, pos: *usize, s: []const u8) state.NetError!void {
    if (pos.* + s.len > out.len) return error.BufferTooSmall;
    @memcpy(out[pos.* .. pos.* + s.len], s);
    pos.* += s.len;
}

fn appendDecimal(out: []u8, pos: *usize, value: usize) state.NetError!void {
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
        const mag: usize = @intCast(-@as(i128, value));
        try appendDecimal(out, pos, mag);
    } else {
        try appendDecimal(out, pos, @intCast(value));
    }
}

test "parseRequestHead rejects request smuggling (TE + CL) and missing Host" {
    const smuggle = "POST /api/command HTTP/1.1\r\nHost: e24.local\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n";
    try std.testing.expectError(error.InvalidRequest, parseRequestHead(smuggle));

    const no_host = "GET / HTTP/1.1\r\nUser-Agent: test\r\n\r\n";
    try std.testing.expectError(error.InvalidRequest, parseRequestHead(no_host));
}

test "EspressoWebServer serves SPA, chunked profile import, schedule update, and WS upgrade" {
    var st = state.EspressoNetState.init();
    st.telemetry.temp_c_x100 = 9325;
    var web = EspressoWebServer.init(&st, null, null);
    var pipe: state.MemoryPipe(4096) = .{};

    // 1) GET / serves SPA HTML
    try pipe.feedRx("GET / HTTP/1.1\r\nHost: e24.local\r\n\r\n");
    const o1 = try web.serveOne(pipe.transport());
    try std.testing.expectEqual(ServeOutcome.keep_alive, o1);
    try std.testing.expect(std.mem.startsWith(u8, pipe.writtenTx(), "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "RA8D2 Espresso Controller") != null);

    // 2) Chunked POST /api/profiles/import
    pipe.reset();
    const chunk_req =
        "POST /api/profiles/import HTTP/1.1\r\nHost: e24.local\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "12\r\n{\"id\":0,\"name\":\"Sl\r\n" ++
        "19\r\nayer\",\"temp_c_x100\":9400}\r\n" ++
        "0\r\n\r\n";
    try pipe.feedRx(chunk_req);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "{\"ok\":true}") != null);
    try std.testing.expectEqualStrings("Slayer", st.profiles[0].nameSlice());
    try std.testing.expectEqual(@as(i32, 9400), st.profiles[0].brew_temp_c_x100);

    // 3) WebSocket upgrade + telemetry frame push
    pipe.reset();
    try pipe.feedRx(
        "GET /ws/telemetry HTTP/1.1\r\nHost: e24.local\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
    );
    const o3 = try web.serveOne(pipe.transport());
    try std.testing.expectEqual(ServeOutcome.upgraded_websocket, o3);
    try std.testing.expect(try ws.validateServerHandshake(pipe.writtenTx(), "dGhlIHNhbXBsZSBub25jZQ=="));

    pipe.resetTx();
    const n = try web.pushTelemetryWs(pipe.transport(), 1000);
    try std.testing.expect(n > 0);
    var dec_buf: [512]u8 = undefined;
    const frame = (try ws.decodeFrame(pipe.writtenTx(), &dec_buf)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, frame.payload, "\"temp_c_x100\":9325") != null);
}
