//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zig zero-heap freestanding RFC 9110 / RFC 9112 HTTP/1.1 server:
//! - GET/HEAD/POST/PUT/DELETE/PATCH/OPTIONS with overflow-safe Content-Length & chunked decoding
//! - Request-smuggling guards + optional LAN Bearer/PIN auth & Origin/CSRF protection
//! - RFC 6455 WebSocket upgrade (`/ws/telemetry`)
//! - Static SPA routes (`/`, `/index.html`, HEAD supported)
//! - REST endpoints: `/api/status`, `/api/profiles` (multi-profile import/export),
//!   `/api/schedule` (7-day array + enqueue update_schedule), `/api/command` (503 on full queue),
//!   `/api/shots` (JSON/CSV export), and streaming dual-chip OTA (`/api/ota/{ra8,c6}/{begin,chunk,finalize}`).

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

    pub fn isMutating(self: Method) bool {
        return self == .POST or self == .PUT or self == .DELETE or self == .PATCH;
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

pub fn parseRequestHead(buf: []const u8) state.NetError!?RequestHead {
    const end_idx = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse {
        if (buf.len > max_header_bytes) return error.InvalidRequest;
        return null;
    };
    const header_bytes = std.math.add(usize, end_idx, 4) catch return error.InvalidRequest;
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

    if (req.chunked and req.content_length != null) return error.InvalidRequest;
    if (req.version_minor == 1 and req.host == null) return error.InvalidRequest;

    if (req.method == .GET and has_upgrade_ws and has_conn_upgrade and ws_version_ok and req.ws_key != null) {
        req.upgrade_websocket = true;
    }

    return req;
}

/// Overflow-safe zero-heap RFC 9112 chunked transfer-encoding decoder.
pub fn decodeChunkedBody(raw: []const u8, out: []u8) state.NetError!?struct { body_len: usize, consumed: usize } {
    var pos: usize = 0;
    var out_pos: usize = 0;
    while (true) {
        const line_end = std.mem.indexOfPos(u8, raw, pos, "\r\n") orelse return null;
        const size_line = raw[pos..line_end];
        const semi = std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len;
        const size_str = std.mem.trim(u8, size_line[0..semi], " \t");
        const chunk_len = parseHexUsize(size_str) orelse return error.InvalidRequest;
        pos = std.math.add(usize, line_end, 2) catch return error.InvalidRequest;

        if (chunk_len == 0) {
            const term_end = std.math.add(usize, pos, 2) catch return error.InvalidRequest;
            if (raw.len < term_end) return null;
            if (std.mem.eql(u8, raw[pos..term_end], "\r\n")) {
                return .{ .body_len = out_pos, .consumed = term_end };
            }
            const trailer_end = std.mem.indexOfPos(u8, raw, pos, "\r\n\r\n") orelse return null;
            const cons = std.math.add(usize, trailer_end, 4) catch return error.InvalidRequest;
            return .{ .body_len = out_pos, .consumed = cons };
        }

        const next_out = std.math.add(usize, out_pos, chunk_len) catch return error.PayloadTooLarge;
        if (next_out > out.len) return error.PayloadTooLarge;

        const data_end = std.math.add(usize, pos, chunk_len) catch return error.PayloadTooLarge;
        const chunk_end = std.math.add(usize, data_end, 2) catch return error.PayloadTooLarge;
        if (raw.len < chunk_end) return null;
        if (raw[data_end] != '\r' or raw[data_end + 1] != '\n') return error.InvalidRequest;

        @memcpy(out[out_pos..next_out], raw[pos..data_end]);
        out_pos = next_out;
        pos = chunk_end;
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
        return self.sendWithHead(status, content_type, body, false, keep_alive, extra_headers);
    }

    pub fn sendHeadOnly(
        self: *ResponseWriter,
        status: StatusCode,
        content_type: []const u8,
        content_len: usize,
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
        try appendDecimal(self.tx_buf, &pos, content_len);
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
        self.sent = true;
        self.keep_alive = keep_alive;
    }

    fn sendWithHead(
        self: *ResponseWriter,
        status: StatusCode,
        content_type: []const u8,
        body: []const u8,
        head_only: bool,
        keep_alive: bool,
        extra_headers: []const Header,
    ) state.NetError!void {
        try self.sendHeadOnly(status, content_type, body.len, keep_alive, extra_headers);
        if (!head_only and body.len > 0) {
            try self.stream.writeAll(body);
        }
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
                        total_consumed = std.math.add(usize, req.header_bytes, dec.consumed) catch return error.PayloadTooLarge;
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
                const total_needed = std.math.add(usize, req.header_bytes, cl) catch {
                    var w: ResponseWriter = .{ .stream = stream, .tx_buf = &self.tx_buf };
                    w.sendJson(.content_too_large, "{\"error\":\"payload_too_large\"}", false) catch {};
                    self.rx_len = 0;
                    return .close;
                };
                if (total_needed > rx_cap) {
                    var w: ResponseWriter = .{ .stream = stream, .tx_buf = &self.tx_buf };
                    w.sendJson(.content_too_large, "{\"error\":\"payload_too_large\"}", false) catch {};
                    self.rx_len = 0;
                    return .close;
                }
                while (self.rx_len < total_needed) {
                    const n = try stream.read(self.rx_buf[self.rx_len..]);
                    if (n == 0) return error.ConnectionClosed;
                    self.rx_len += n;
                }
                body_slice = self.rx_buf[req.header_bytes..total_needed];
                total_consumed = total_needed;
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

const CommandResult = enum {
    ok,
    bad_request,
    queue_full,
};

pub const EspressoWebServer = struct {
    http: HttpServer(4096, 1024) = .{},
    net_state: *state.EspressoNetState,
    ra8_ota: ?*ota.Ra8OtaManager = null,
    c6_ota: ?*ota.C6CoprocessorOta = null,
    auth_token: ?[]const u8 = null,
    ws_streamer: ws.TelemetryStreamer = ws.TelemetryStreamer.init(ws.default_push_interval_ms),
    json_buf: [4096]u8 = @splat(0),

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

    pub fn setAuthToken(self: *EspressoWebServer, token: ?[]const u8) void {
        self.auth_token = token;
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

    fn checkCsrfAndAuth(self: *const EspressoWebServer, req: *const RequestHead, w: *ResponseWriter) state.NetError!bool {
        if (!req.method.isMutating()) return true;
        if (!std.mem.startsWith(u8, req.path, "/api/")) return true;

        // Fetch Metadata CSRF defense: block cross-site browser requests outright.
        if (req.getHeader("Sec-Fetch-Site")) |sfs| {
            if (eqlIgnoreCase(sfs, "cross-site")) {
                try w.sendJson(.forbidden, "{\"error\":\"csrf_cross_site\"}", req.keep_alive);
                return false;
            }
        }

        // Cross-origin CSRF check against Origin or Referer whenever sent by browser.
        if (req.getHeader("Origin")) |origin| {
            const host = req.host orelse "";
            if (!originMatchesHost(origin, host)) {
                try w.sendJson(.forbidden, "{\"error\":\"csrf_origin_mismatch\"}", req.keep_alive);
                return false;
            }
        } else if (req.getHeader("Referer")) |referer| {
            const host = req.host orelse "";
            if (!originMatchesHost(referer, host)) {
                try w.sendJson(.forbidden, "{\"error\":\"csrf_referer_mismatch\"}", req.keep_alive);
                return false;
            }
        }

        // Reject HTML-form simple-request CSRF content types on API endpoints.
        if (req.getHeader("Content-Type")) |ct| {
            const semi = std.mem.indexOfScalar(u8, ct, ';') orelse ct.len;
            const media = std.mem.trim(u8, ct[0..semi], " \t");
            if (eqlIgnoreCase(media, "application/x-www-form-urlencoded") or
                eqlIgnoreCase(media, "multipart/form-data") or
                eqlIgnoreCase(media, "text/plain"))
            {
                try w.sendJson(.unsupported_media_type, "{\"error\":\"unsupported_content_type\"}", req.keep_alive);
                return false;
            }
        }

        // Fail-closed LAN PIN / Bearer token authentication on all mutating /api/* routes.
        const expected = self.auth_token orelse {
            try w.sendJson(.unauthorized, "{\"error\":\"auth_not_configured\"}", req.keep_alive);
            return false;
        };
        if (expected.len == 0) {
            try w.sendJson(.unauthorized, "{\"error\":\"auth_not_configured\"}", req.keep_alive);
            return false;
        }
        var authed = false;
        if (req.getHeader("Authorization")) |auth_hdr| {
            if (std.mem.startsWith(u8, auth_hdr, "Bearer ")) {
                const tok = std.mem.trim(u8, auth_hdr[7..], " \t");
                if (constantTimeEql(tok, expected)) authed = true;
            }
        }
        if (!authed) {
            if (req.getHeader("X-Espresso-Pin")) |pin| {
                if (constantTimeEql(pin, expected)) authed = true;
            }
        }
        if (!authed) {
            try w.sendJson(.unauthorized, "{\"error\":\"unauthorized\"}", req.keep_alive);
            return false;
        }
        return true;
    }

    fn routeRequest(
        self: *EspressoWebServer,
        req: *const RequestHead,
        body: []const u8,
        w: *ResponseWriter,
    ) state.NetError!void {
        if (!try self.checkCsrfAndAuth(req, w)) return;

        if (std.mem.eql(u8, req.path, "/ws/telemetry")) {
            if (!req.upgrade_websocket) {
                try w.sendJson(.bad_request, "{\"error\":\"websocket_upgrade_required\"}", false);
                return;
            }
            try w.upgradeWebSocket(req.ws_key.?, null);
            return;
        }

        if (std.mem.eql(u8, req.path, "/") or std.mem.eql(u8, req.path, "/index.html")) {
            if (req.method == .GET) {
                try w.sendHtml(.ok, spa.index_html, req.keep_alive);
                return;
            }
            if (req.method == .HEAD) {
                const extra = [_]Header{.{ .name = "Cache-Control", .value = "no-store" }};
                try w.sendHeadOnly(.ok, "text/html; charset=utf-8", spa.index_html.len, req.keep_alive, &extra);
                return;
            }
        }

        if (std.mem.eql(u8, req.path, "/api/status") and req.method == .GET) {
            const payload = try ws.formatTelemetryJson(&self.json_buf, self.net_state.telemetry);
            try w.sendJson(.ok, payload, req.keep_alive);
            return;
        }

        if (std.mem.eql(u8, req.path, "/api/shots") and req.method == .GET) {
            if (req.queryParam("format")) |fmt| {
                if (std.mem.eql(u8, fmt, "csv")) {
                    const csv = try self.formatShotsCsv();
                    const extra = [_]Header{.{ .name = "Content-Disposition", .value = "attachment; filename=\"shots.csv\"" }};
                    try w.send(.ok, "text/csv; charset=utf-8", csv, req.keep_alive, &extra);
                    return;
                }
            }
            const payload = try self.formatShotsJson();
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
            if (!self.applyProfilesJson(body)) {
                try w.sendJson(.unprocessable_content, "{\"error\":\"invalid_profile\"}", req.keep_alive);
                return;
            }
            try w.sendJson(.ok, "{\"ok\":true}", req.keep_alive);
            return;
        }

        if (std.mem.eql(u8, req.path, "/api/profiles/delete") and (req.method == .POST or req.method == .DELETE)) {
            const id_val = jsonFindInt(body, "id") orelse {
                try w.sendJson(.bad_request, "{\"error\":\"missing_id\"}", req.keep_alive);
                return;
            };
            if (id_val < 0 or id_val >= state.profile_count or !self.net_state.deleteOrResetProfile(@intCast(id_val))) {
                try w.sendJson(.unprocessable_content, "{\"error\":\"invalid_profile_id\"}", req.keep_alive);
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
                switch (self.applyScheduleJson(body)) {
                    .ok => try w.sendJson(.ok, "{\"ok\":true}", req.keep_alive),
                    .bad_request => try w.sendJson(.unprocessable_content, "{\"error\":\"invalid_schedule\"}", req.keep_alive),
                    .queue_full => try w.sendJson(.service_unavailable, "{\"error\":\"command_queue_full\"}", req.keep_alive),
                }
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
            switch (self.applyCommandJson(body)) {
                .ok => try w.sendJson(.ok, "{\"ok\":true}", req.keep_alive),
                .bad_request => try w.sendJson(.bad_request, "{\"error\":\"invalid_command\"}", req.keep_alive),
                .queue_full => try w.sendJson(.service_unavailable, "{\"error\":\"command_queue_full\"}", req.keep_alive),
            }
            return;
        }

        if (std.mem.eql(u8, req.path, "/api/ota/status") and req.method == .GET) {
            const payload = try self.formatOtaStatusJson();
            try w.sendJson(.ok, payload, req.keep_alive);
            return;
        }

        // Streaming RA8D2 OTA endpoints (bypass 4 KiB single-body cap)
        if (std.mem.eql(u8, req.path, "/api/ota/ra8/begin") and req.method == .POST) {
            const mgr = self.ra8_ota orelse {
                try w.sendJson(.service_unavailable, "{\"error\":\"ota_unavailable\"}", req.keep_alive);
                return;
            };
            const size_i = jsonFindInt(body, "size") orelse {
                try w.sendJson(.bad_request, "{\"error\":\"missing_size\"}", req.keep_alive);
                return;
            };
            const ver_i = jsonFindInt(body, "version") orelse 2;
            if (size_i <= 0 or size_i > ota.max_ra8_image_bytes or ver_i < 0) {
                try w.sendJson(.unprocessable_content, "{\"error\":\"invalid_ota_meta\"}", req.keep_alive);
                return;
            }
            const crc_opt: ?u32 = if (jsonFindInt(body, "crc32")) |c| (if (c >= 0 and c <= std.math.maxInt(u32)) @intCast(c) else null) else null;
            var sha_bytes: [ota.sha256_len]u8 = undefined;
            const sha_hex = jsonFindStr(body, "sha256") orelse {
                try w.sendJson(.bad_request, "{\"error\":\"missing_sha256\"}", req.keep_alive);
                return;
            };
            if (!decodeHexExact(sha_hex, &sha_bytes)) {
                try w.sendJson(.bad_request, "{\"error\":\"invalid_sha256\"}", req.keep_alive);
                return;
            }
            var sig_bytes: [ota.max_sig_len]u8 = undefined;
            const sig_hex = jsonFindStr(body, "sig") orelse {
                try w.sendJson(.bad_request, "{\"error\":\"missing_sig\"}", req.keep_alive);
                return;
            };
            const sig_len = decodeHexSlice(sig_hex, &sig_bytes) orelse {
                try w.sendJson(.bad_request, "{\"error\":\"invalid_sig\"}", req.keep_alive);
                return;
            };
            mgr.beginWithCrc(@intCast(size_i), @intCast(ver_i), crc_opt, sha_bytes, sig_bytes[0..sig_len]) catch |err| {
                switch (err) {
                    error.SignatureInvalid => try w.sendJson(.forbidden, "{\"error\":\"signature_invalid\"}", req.keep_alive),
                    error.AntiRollbackViolation => try w.sendJson(.conflict, "{\"error\":\"anti_rollback_violation\"}", req.keep_alive),
                    error.OtaBackendUnavailable => try w.sendJson(.service_unavailable, "{\"error\":\"ota_backend_unavailable\"}", req.keep_alive),
                    else => try w.sendJson(.conflict, "{\"error\":\"ota_begin_failed\"}", req.keep_alive),
                }
                return;
            };
            try w.sendJson(.ok, "{\"ok\":true}", req.keep_alive);
            return;
        }

        if ((std.mem.eql(u8, req.path, "/api/ota/ra8") or std.mem.eql(u8, req.path, "/api/ota/ra8/chunk")) and req.method == .POST) {
            const mgr = self.ra8_ota orelse {
                try w.sendJson(.service_unavailable, "{\"error\":\"ota_unavailable\"}", req.keep_alive);
                return;
            };
            const off = parseUintParam(req.queryParam("offset")) orelse mgr.bytes_written;
            mgr.writeChunk(off, body) catch |err| {
                if (err == error.OtaBackendUnavailable) {
                    try w.sendJson(.service_unavailable, "{\"error\":\"ota_backend_unavailable\"}", req.keep_alive);
                } else {
                    try w.sendJson(.conflict, "{\"error\":\"ota_chunk_failed\"}", req.keep_alive);
                }
                return;
            };
            try w.sendJson(.ok, "{\"ok\":true}", req.keep_alive);
            return;
        }

        if (std.mem.eql(u8, req.path, "/api/ota/ra8/finalize") and req.method == .POST) {
            const mgr = self.ra8_ota orelse {
                try w.sendJson(.service_unavailable, "{\"error\":\"ota_unavailable\"}", req.keep_alive);
                return;
            };
            const in_standby = self.net_state.telemetry.mode == .standby;
            const relay_open = !self.net_state.telemetry.relay_closed;
            mgr.finalizeAndCommitIfSafe(in_standby, relay_open) catch |err| {
                switch (err) {
                    error.UnsafeMachineState => try w.sendJson(.conflict, "{\"error\":\"unsafe_machine_state\"}", req.keep_alive),
                    error.OtaBackendUnavailable => try w.sendJson(.service_unavailable, "{\"error\":\"ota_backend_unavailable\"}", req.keep_alive),
                    else => try w.sendJson(.conflict, "{\"error\":\"ota_finalize_failed\"}", req.keep_alive),
                }
                return;
            };
            try w.sendJson(.ok, "{\"ok\":true}", req.keep_alive);
            return;
        }

        // Streaming ESP32-C6 OTA endpoints
        if (std.mem.eql(u8, req.path, "/api/ota/c6/begin") and req.method == .POST) {
            const c6 = self.c6_ota orelse {
                try w.sendJson(.service_unavailable, "{\"error\":\"c6_ota_unavailable\"}", req.keep_alive);
                return;
            };
            const size_i = jsonFindInt(body, "size") orelse {
                try w.sendJson(.bad_request, "{\"error\":\"missing_size\"}", req.keep_alive);
                return;
            };
            const ver_i = jsonFindInt(body, "version") orelse 0;
            if (size_i <= 0 or ver_i <= 0 or ver_i > std.math.maxInt(u32)) {
                try w.sendJson(.unprocessable_content, "{\"error\":\"invalid_c6_meta\"}", req.keep_alive);
                return;
            }
            var sha_bytes: [ota.sha256_len]u8 = undefined;
            const sha_hex = jsonFindStr(body, "sha256") orelse {
                try w.sendJson(.bad_request, "{\"error\":\"missing_sha256\"}", req.keep_alive);
                return;
            };
            if (!decodeHexExact(sha_hex, &sha_bytes)) {
                try w.sendJson(.bad_request, "{\"error\":\"invalid_sha256\"}", req.keep_alive);
                return;
            }
            var sig_bytes: [ota.max_sig_len]u8 = undefined;
            const sig_hex = jsonFindStr(body, "sig") orelse {
                try w.sendJson(.bad_request, "{\"error\":\"missing_sig\"}", req.keep_alive);
                return;
            };
            const sig_len = decodeHexSlice(sig_hex, &sig_bytes) orelse {
                try w.sendJson(.bad_request, "{\"error\":\"invalid_sig\"}", req.keep_alive);
                return;
            };
            c6.begin(@intCast(size_i), @intCast(ver_i), sha_bytes, sig_bytes[0..sig_len]) catch |err| {
                switch (err) {
                    error.SignatureInvalid => try w.sendJson(.forbidden, "{\"error\":\"signature_invalid\"}", req.keep_alive),
                    error.AntiRollbackViolation => try w.sendJson(.conflict, "{\"error\":\"anti_rollback_violation\"}", req.keep_alive),
                    else => try w.sendJson(.conflict, "{\"error\":\"c6_begin_failed\"}", req.keep_alive),
                }
                return;
            };
            try w.sendJson(.ok, "{\"ok\":true}", req.keep_alive);
            return;
        }

        if ((std.mem.eql(u8, req.path, "/api/ota/c6") or std.mem.eql(u8, req.path, "/api/ota/c6/chunk")) and req.method == .POST) {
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

        if (std.mem.eql(u8, req.path, "/api/ota/c6/finalize") and req.method == .POST) {
            const c6 = self.c6_ota orelse {
                try w.sendJson(.service_unavailable, "{\"error\":\"c6_ota_unavailable\"}", req.keep_alive);
                return;
            };
            const in_standby = self.net_state.telemetry.mode == .standby;
            const relay_open = !self.net_state.telemetry.relay_closed;
            if (!in_standby or !relay_open) {
                try w.sendJson(.conflict, "{\"error\":\"unsafe_machine_state\"}", req.keep_alive);
                return;
            }
            _ = c6.finalizeAndVerify() catch |err| {
                switch (err) {
                    error.SignatureInvalid => try w.sendJson(.forbidden, "{\"error\":\"signature_invalid\"}", req.keep_alive),
                    error.DigestMismatch => try w.sendJson(.conflict, "{\"error\":\"digest_mismatch\"}", req.keep_alive),
                    else => try w.sendJson(.conflict, "{\"error\":\"c6_finalize_failed\"}", req.keep_alive),
                }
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
            try append(out, &pos, "\",\"builtin\":");
            try append(out, &pos, if (p.is_builtin) "true" else "false");
            try append(out, &pos, ",\"active\":");
            try append(out, &pos, if (p.active) "true" else "false");
            try append(out, &pos, ",\"stop_mode\":\"");
            try append(out, &pos, p.stop_mode.asStr());
            try append(out, &pos, "\",\"temp_c_x100\":");
            try appendI64(out, &pos, p.brew_temp_c_x100);
            try append(out, &pos, ",\"pressure_mbar\":");
            try appendDecimal(out, &pos, p.peak_pressure_mbar);
            try append(out, &pos, ",\"end_pressure_mbar\":");
            try appendDecimal(out, &pos, p.end_pressure_mbar);
            try append(out, &pos, ",\"preinfuse_s\":");
            try appendDecimal(out, &pos, p.preinfuse_s);
            try append(out, &pos, ",\"bloom_s\":");
            try appendDecimal(out, &pos, p.bloom_s);
            try append(out, &pos, ",\"dose_g_x10\":");
            try appendDecimal(out, &pos, p.dose_g_x10);
            try append(out, &pos, ",\"yield_g_x10\":");
            try appendDecimal(out, &pos, p.target_yield_g_x10);
            try append(out, &pos, ",\"volume_ml\":");
            try appendDecimal(out, &pos, p.target_volume_ml);
            try append(out, &pos, ",\"time_s\":");
            try appendDecimal(out, &pos, p.target_time_s);
            try append(out, &pos, ",\"flow_limit_x100\":");
            try appendDecimal(out, &pos, p.flow_limit_ml_s_x100);
            try append(out, &pos, ",\"temp_delta_c_x100\":");
            try appendI64(out, &pos, p.temp_delta_c_x100);
            try append(out, &pos, "}");
        }
        try append(out, &pos, "]}");
        return out[0..pos];
    }

    fn formatShotsJson(self: *EspressoWebServer) state.NetError![]const u8 {
        var pos: usize = 0;
        const out = &self.json_buf;
        try append(out, &pos, "{\"shots\":[");
        var i: usize = 0;
        while (i < self.net_state.shot_count) : (i += 1) {
            const s = self.net_state.getShot(i).?;
            if (i > 0) try append(out, &pos, ",");
            try append(out, &pos, "{\"profile\":");
            try appendDecimal(out, &pos, s.profile_id);
            try append(out, &pos, ",\"elapsed_ms\":");
            try appendDecimal(out, &pos, s.elapsed_ms);
            try append(out, &pos, ",\"weight_g_x10\":");
            try appendDecimal(out, &pos, s.weight_g_x10);
            try append(out, &pos, ",\"peak_mbar\":");
            try appendDecimal(out, &pos, s.peak_pressure_mbar);
            try append(out, &pos, ",\"avg_temp_c_x100\":");
            try appendI64(out, &pos, s.avg_temp_c_x100);
            try append(out, &pos, "}");
        }
        try append(out, &pos, "]}");
        return out[0..pos];
    }

    fn formatShotsCsv(self: *EspressoWebServer) state.NetError![]const u8 {
        var pos: usize = 0;
        const out = &self.json_buf;
        try append(out, &pos, "index,profile,elapsed_ms,weight_g_x10,peak_mbar,avg_temp_c_x100\n");
        var i: usize = 0;
        while (i < self.net_state.shot_count) : (i += 1) {
            const s = self.net_state.getShot(i).?;
            try appendDecimal(out, &pos, i);
            try append(out, &pos, ",");
            try appendDecimal(out, &pos, s.profile_id);
            try append(out, &pos, ",");
            try appendDecimal(out, &pos, s.elapsed_ms);
            try append(out, &pos, ",");
            try appendDecimal(out, &pos, s.weight_g_x10);
            try append(out, &pos, ",");
            try appendDecimal(out, &pos, s.peak_pressure_mbar);
            try append(out, &pos, ",");
            try appendI64(out, &pos, s.avg_temp_c_x100);
            try append(out, &pos, "\n");
        }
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

    /// Parse either a single profile object `{"id":0,...}` OR an array `{"profiles":[{...},{...},...]}`.
    fn applyProfilesJson(self: *EspressoWebServer, body: []const u8) bool {
        if (jsonFindKeyValueStart(body, "profiles")) |arr_start| {
            if (arr_start < body.len and body[arr_start] == '[') {
                var pos: usize = arr_start + 1;
                var updated: usize = 0;
                while (pos < body.len) {
                    const obj_start = std.mem.indexOfScalarPos(u8, body, pos, '{') orelse break;
                    const arr_end = std.mem.indexOfScalarPos(u8, body, pos, ']');
                    if (arr_end != null and obj_start > arr_end.?) break;
                    const obj_end = std.mem.indexOfScalarPos(u8, body, obj_start + 1, '}') orelse return false;
                    if (!self.applySingleProfileObj(body[obj_start .. obj_end + 1])) return false;
                    updated += 1;
                    pos = obj_end + 1;
                }
                return updated > 0;
            }
        }
        return self.applySingleProfileObj(body);
    }

    fn applySingleProfileObj(self: *EspressoWebServer, obj: []const u8) bool {
        const id_val = jsonFindInt(obj, "id") orelse return false;
        if (id_val < 0 or id_val >= state.profile_count) return false;
        const idx: usize = @intCast(id_val);

        var cand = self.net_state.profiles[idx];
        if (jsonFindStr(obj, "name")) |nm| {
            if (nm.len == 0 or nm.len > state.max_profile_name) return false;
            @memcpy(cand.name_buf[0..nm.len], nm);
            cand.name_len = @intCast(nm.len);
        }
        if (jsonFindInt(obj, "temp_c_x100")) |v| {
            cand.brew_temp_c_x100 = @intCast(std.math.clamp(v, -100000, 100000));
        }
        if (jsonFindInt(obj, "pressure_mbar")) |v| {
            if (v < 0) return false;
            cand.peak_pressure_mbar = @intCast(std.math.clamp(v, 0, 100000));
            if (cand.end_pressure_mbar > cand.peak_pressure_mbar) {
                cand.end_pressure_mbar = cand.peak_pressure_mbar;
            }
        }
        if (jsonFindInt(obj, "end_pressure_mbar")) |v| {
            if (v < 0) return false;
            cand.end_pressure_mbar = @intCast(std.math.clamp(v, 0, 100000));
        }
        if (jsonFindInt(obj, "preinfuse_s")) |v| {
            if (v < 0 or v > 65535) return false;
            cand.preinfuse_s = @intCast(v);
        }
        if (jsonFindInt(obj, "bloom_s")) |v| {
            if (v < 0 or v > 65535) return false;
            cand.bloom_s = @intCast(v);
        }
        if (jsonFindStr(obj, "stop_mode")) |sm| {
            cand.stop_mode = state.StopMode.parse(sm) orelse return false;
        }
        if (jsonFindInt(obj, "dose_g_x10")) |v| {
            if (v < 0 or v > 65535) return false;
            cand.dose_g_x10 = @intCast(v);
        }
        if (jsonFindInt(obj, "yield_g_x10")) |v| {
            if (v < 0 or v > 65535) return false;
            cand.target_yield_g_x10 = @intCast(v);
        }
        if (jsonFindInt(obj, "volume_ml")) |v| {
            if (v < 0 or v > 65535) return false;
            cand.target_volume_ml = @intCast(v);
        }
        if (jsonFindInt(obj, "time_s")) |v| {
            if (v < 0 or v > 65535) return false;
            cand.target_time_s = @intCast(v);
        }
        if (jsonFindInt(obj, "flow_limit_x100")) |v| {
            if (v < 0 or v > 65535) return false;
            cand.flow_limit_ml_s_x100 = @intCast(v);
        }
        if (jsonFindInt(obj, "temp_delta_c_x100")) |v| {
            cand.temp_delta_c_x100 = @intCast(std.math.clamp(v, -1000, 1000));
        }
        return self.net_state.setProfile(idx, cand);
    }

    fn applyScheduleJson(self: *EspressoWebServer, body: []const u8) CommandResult {
        var changed = false;
        var days_changed = false;
        if (jsonFindStr(body, "tz")) |tz_str| {
            _ = ntp.PosixTz.parse(tz_str) catch return .bad_request;
            if (!self.net_state.setTz(tz_str)) return .bad_request;
            changed = true;
        }
        if (jsonFindBool(body, "vacation")) |v| {
            self.net_state.vacation_mode = v;
            if (!self.net_state.pushCommand(.{ .kind = .set_vacation, .arg_i32 = if (v) 1 else 0 })) return .queue_full;
            changed = true;
        }
        if (jsonFindBool(body, "skip_next")) |v| {
            self.net_state.skip_next_wake = v;
            if (!self.net_state.pushCommand(.{ .kind = .skip_next_wake, .arg_i32 = if (v) 1 else 0 })) return .queue_full;
            changed = true;
        }
        // Parse full `"days":[{...},...]` array (7 days)
        if (jsonFindKeyValueStart(body, "days")) |arr_start| {
            if (arr_start < body.len and body[arr_start] == '[') {
                var pos: usize = arr_start + 1;
                var d_idx: usize = 0;
                while (pos < body.len and d_idx < 7) : (d_idx += 1) {
                    const obj_start = std.mem.indexOfScalarPos(u8, body, pos, '{') orelse break;
                    const arr_end = std.mem.indexOfScalarPos(u8, body, pos, ']');
                    if (arr_end != null and obj_start > arr_end.?) break;
                    const obj_end = std.mem.indexOfScalarPos(u8, body, obj_start + 1, '}') orelse return .bad_request;
                    const obj = body[obj_start .. obj_end + 1];
                    var d = self.net_state.schedule[d_idx];
                    if (jsonFindInt(obj, "e")) |ev| {
                        if (ev < 0 or ev > 1) return .bad_request;
                        d.enabled = @intCast(ev);
                    }
                    if (jsonFindInt(obj, "h")) |hv| {
                        if (hv < 0 or hv > 23) return .bad_request;
                        d.hour = @intCast(hv);
                    }
                    if (jsonFindInt(obj, "m")) |mv| {
                        if (mv < 0 or mv > 59) return .bad_request;
                        d.minute = @intCast(mv);
                    }
                    if (!self.net_state.setScheduleDay(d_idx, d)) return .bad_request;
                    changed = true;
                    days_changed = true;
                    pos = obj_end + 1;
                }
            }
        }
        // Also support single `"day":N` updates
        if (jsonFindInt(body, "day")) |day_i| {
            if (day_i < 0 or day_i > 6) return .bad_request;
            const d_idx: usize = @intCast(day_i);
            var d = self.net_state.schedule[d_idx];
            if (jsonFindInt(body, "e")) |ev| {
                if (ev < 0 or ev > 1) return .bad_request;
                d.enabled = @intCast(ev);
            }
            if (jsonFindInt(body, "h")) |hv| {
                if (hv < 0 or hv > 23) return .bad_request;
                d.hour = @intCast(hv);
            }
            if (jsonFindInt(body, "m")) |mv| {
                if (mv < 0 or mv > 59) return .bad_request;
                d.minute = @intCast(mv);
            }
            if (!self.net_state.setScheduleDay(d_idx, d)) return .bad_request;
            changed = true;
            days_changed = true;
        }
        if (days_changed) {
            if (!self.net_state.pushCommand(.{ .kind = .update_schedule })) return .queue_full;
        }
        return if (changed) .ok else .bad_request;
    }

    fn applyCommandJson(self: *EspressoWebServer, body: []const u8) CommandResult {
        const action = jsonFindStr(body, "action") orelse return .bad_request;
        if (std.mem.eql(u8, action, "preheat") or std.mem.eql(u8, action, "power_on")) {
            if (state.FaultFlags.hasFatal(self.net_state.telemetry.fault_flags)) return .bad_request;
            return if (self.net_state.trySetPower(true)) .ok else .queue_full;
        }
        if (std.mem.eql(u8, action, "standby") or std.mem.eql(u8, action, "power_off")) {
            return if (self.net_state.trySetPower(false)) .ok else .queue_full;
        }
        if (std.mem.eql(u8, action, "backflush")) {
            return if (self.net_state.pushCommand(.{ .kind = .start_backflush })) .ok else .queue_full;
        }
        if (std.mem.eql(u8, action, "descale")) {
            return if (self.net_state.pushCommand(.{ .kind = .start_descale })) .ok else .queue_full;
        }
        if (std.mem.eql(u8, action, "stop_shot")) {
            return if (self.net_state.pushCommand(.{ .kind = .stop_shot })) .ok else .queue_full;
        }
        if (std.mem.eql(u8, action, "tare")) {
            return if (self.net_state.pushCommand(.{ .kind = .tare_scale })) .ok else .queue_full;
        }
        if (std.mem.eql(u8, action, "clear_fault")) {
            return if (self.net_state.pushCommand(.{ .kind = .clear_fault })) .ok else .queue_full;
        }
        if (std.mem.eql(u8, action, "set_target_temp")) {
            const tv = jsonFindInt(body, "temp_c_x100") orelse return .bad_request;
            if (tv < state.min_brew_temp_c_x100 or tv > state.max_brew_temp_c_x100) return .bad_request;
            return if (self.net_state.setTargetTempX100(@intCast(tv))) .ok else .queue_full;
        }
        if (std.mem.eql(u8, action, "set_steam_temp")) {
            const tv = jsonFindInt(body, "temp_c_x100") orelse return .bad_request;
            if (tv < state.min_steam_temp_c_x100 or tv > state.max_steam_temp_c_x100) return .bad_request;
            return if (self.net_state.setSteamTempX100(@intCast(tv))) .ok else .queue_full;
        }
        if (std.mem.eql(u8, action, "select_profile")) {
            const id = jsonFindInt(body, "id") orelse return .bad_request;
            if (id < 0 or id >= state.profile_count) return .bad_request;
            if (!self.net_state.pushCommand(.{ .kind = .select_profile, .arg_i32 = @intCast(id) })) return .queue_full;
            self.net_state.telemetry.active_profile_id = @intCast(id);
            return .ok;
        }
        return .bad_request;
    }
};

fn originMatchesHost(origin: []const u8, host: []const u8) bool {
    if (host.len == 0) return false;
    var rest = origin;
    if (std.mem.startsWith(u8, rest, "http://")) {
        rest = rest[7..];
    } else if (std.mem.startsWith(u8, rest, "https://")) {
        rest = rest[8..];
    } else {
        return false;
    }
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    return eqlIgnoreCase(rest[0..slash], host);
}

fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

fn decodeHexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn decodeHexExact(hex: []const u8, out: []u8) bool {
    if (hex.len != out.len * 2) return false;
    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        const hi = decodeHexNibble(hex[i * 2]) orelse return false;
        const lo = decodeHexNibble(hex[i * 2 + 1]) orelse return false;
        out[i] = (hi << 4) | lo;
    }
    return true;
}

fn decodeHexSlice(hex: []const u8, out: []u8) ?usize {
    if (hex.len == 0 or (hex.len & 1) != 0) return null;
    const n = hex.len / 2;
    if (n > out.len) return null;
    if (!decodeHexExact(hex, out[0..n])) return null;
    return n;
}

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
    var acc: u64 = 0;
    while (cur < json.len and json[cur] >= '0' and json[cur] <= '9') : (cur += 1) {
        acc = std.math.mul(u64, acc, 10) catch return null;
        acc = std.math.add(u64, acc, json[cur] - '0') catch return null;
    }
    if (cur == start) return null;
    if (neg) {
        const min_mag: u64 = @as(u64, 1) << 63;
        if (acc > min_mag) return null;
        if (acc == min_mag) return std.math.minInt(i64);
        return -@as(i64, @intCast(acc));
    }
    if (acc > @as(u64, std.math.maxInt(i64))) return null;
    return @intCast(acc);
}

fn jsonFindBool(json: []const u8, key: []const u8) ?bool {
    const start = jsonFindKeyValueStart(json, key) orelse return null;
    if (std.mem.startsWith(u8, json[start..], "true")) return true;
    if (std.mem.startsWith(u8, json[start..], "false")) return false;
    return null;
}

fn append(out: []u8, pos: *usize, s: []const u8) state.NetError!void {
    const next = std.math.add(usize, pos.*, s.len) catch return error.BufferTooSmall;
    if (next > out.len) return error.BufferTooSmall;
    @memcpy(out[pos.*..next], s);
    pos.* = next;
}

fn appendDecimalU64(out: []u8, pos: *usize, value: u64) state.NetError!void {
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
    const next = std.math.add(usize, pos.*, n) catch return error.BufferTooSmall;
    if (next > out.len) return error.BufferTooSmall;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        out[pos.* + i] = tmp[n - 1 - i];
    }
    pos.* = next;
}

fn appendDecimal(out: []u8, pos: *usize, value: usize) state.NetError!void {
    try appendDecimalU64(out, pos, @intCast(value));
}

fn appendI64(out: []u8, pos: *usize, value: i64) state.NetError!void {
    if (value < 0) {
        try append(out, pos, "-");
    }
    try appendDecimalU64(out, pos, @abs(value));
}

test "parseRequestHead rejects request smuggling, missing Host, and chunked overflow safely" {
    const smuggle = "POST /api/command HTTP/1.1\r\nHost: e24.local\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n";
    try std.testing.expectError(error.InvalidRequest, parseRequestHead(smuggle));

    const no_host = "GET / HTTP/1.1\r\nUser-Agent: test\r\n\r\n";
    try std.testing.expectError(error.InvalidRequest, parseRequestHead(no_host));

    var out_buf: [64]u8 = undefined;
    try std.testing.expectError(error.PayloadTooLarge, decodeChunkedBody("FFFFFFFF\r\nabcd\r\n", &out_buf));
}

test "EspressoWebServer supports HEAD /, multi-profile import, 7-day schedule, auth/CSRF, and 503 full queue" {
    var st = state.EspressoNetState.init();
    var web = EspressoWebServer.init(&st, null, null);
    web.setAuthToken("6300");
    var pipe: state.MemoryPipe(8192) = .{};

    // 1) HEAD / returns 200 with Content-Length and empty body
    try pipe.feedRx("HEAD / HTTP/1.1\r\nHost: e24.local\r\n\r\n");
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.startsWith(u8, pipe.writtenTx(), "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "<!doctype html>") == null);

    // 2) Unauthorized POST returns 401; cross-origin Origin returns 403
    pipe.reset();
    const cmd_body = "{\"action\":\"tare\"}";
    try pipe.feedRx("POST /api/command HTTP/1.1\r\nHost: e24.local\r\nContent-Length: 17\r\n\r\n" ++ cmd_body);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.startsWith(u8, pipe.writtenTx(), "HTTP/1.1 401 Unauthorized"));

    pipe.reset();
    try pipe.feedRx("POST /api/command HTTP/1.1\r\nHost: e24.local\r\nOrigin: http://evil.example\r\nX-Espresso-Pin: 6300\r\nContent-Length: 17\r\n\r\n" ++ cmd_body);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.startsWith(u8, pipe.writtenTx(), "HTTP/1.1 403 Forbidden"));

    // 3) Authorized POST /api/command tare + set_target_temp succeed
    pipe.reset();
    try pipe.feedRx("POST /api/command HTTP/1.1\r\nHost: e24.local\r\nAuthorization: Bearer 6300\r\nContent-Length: 17\r\n\r\n" ++ cmd_body);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.startsWith(u8, pipe.writtenTx(), "HTTP/1.1 200 OK"));
    try std.testing.expectEqual(state.CommandKind.tare_scale, st.popCommand().?.kind);

    // 4) Multi-profile import updates BOTH profile 0 and profile 2!
    pipe.reset();
    const mp = "{\"profiles\":[{\"id\":0,\"name\":\"Classic\",\"temp_c_x100\":9300},{\"id\":2,\"name\":\"Lever\",\"temp_c_x100\":9250}]}";
    var rbuf: [256]u8 = undefined;
    const req_mp = try std.fmt.bufPrint(&rbuf, "POST /api/profiles/import HTTP/1.1\r\nHost: e24.local\r\nX-Espresso-Pin: 6300\r\nContent-Length: {d}\r\n\r\n{s}", .{ mp.len, mp });
    try pipe.feedRx(req_mp);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expectEqualStrings("Classic", st.profiles[0].nameSlice());
    try std.testing.expectEqualStrings("Lever", st.profiles[2].nameSlice());

    // 5) PUT /api/schedule parses days array and enqueues update_schedule!
    pipe.reset();
    const sc = "{\"tz\":\"UTC0\",\"days\":[{\"e\":0,\"h\":8,\"m\":0},{\"e\":1,\"h\":5,\"m\":45}]}";
    const req_sc = try std.fmt.bufPrint(&rbuf, "PUT /api/schedule HTTP/1.1\r\nHost: e24.local\r\nX-Espresso-Pin: 6300\r\nContent-Length: {d}\r\n\r\n{s}", .{ sc.len, sc });
    try pipe.feedRx(req_sc);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expectEqual(@as(u8, 5), st.schedule[1].hour);
    try std.testing.expectEqual(@as(u8, 45), st.schedule[1].minute);
    try std.testing.expectEqual(state.CommandKind.update_schedule, st.popCommand().?.kind);

    // 6) Full command queue returns 503 Service Unavailable (NOT 200)!
    while (st.pushCommand(.{ .kind = .tare_scale })) {}
    pipe.reset();
    try pipe.feedRx("POST /api/command HTTP/1.1\r\nHost: e24.local\r\nX-Espresso-Pin: 6300\r\nContent-Length: 17\r\n\r\n" ++ cmd_body);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.startsWith(u8, pipe.writtenTx(), "HTTP/1.1 503 Service Unavailable"));
}

test "fail-closed auth, CSRF/Content-Type guards, and minInt(i64) formatting/parsing" {
    // 1) Fail-closed when no auth token is configured on mutating /api/command
    var st = state.EspressoNetState.init();
    var web = EspressoWebServer.init(&st, null, null);
    var pipe: state.MemoryPipe(4096) = .{};
    const body = "{\"action\":\"preheat\"}";
    try pipe.feedRx("POST /api/command HTTP/1.1\r\nHost: e24.local\r\nContent-Type: application/json\r\nContent-Length: 20\r\n\r\n" ++ body);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.startsWith(u8, pipe.writtenTx(), "HTTP/1.1 401 Unauthorized"));

    // 2) Cross-site Sec-Fetch-Site, mismatched Referer, and form Content-Type blocked even with PIN
    web.setAuthToken("6300");
    pipe.reset();
    try pipe.feedRx("POST /api/command HTTP/1.1\r\nHost: e24.local\r\nSec-Fetch-Site: cross-site\r\nX-Espresso-Pin: 6300\r\nContent-Length: 20\r\n\r\n" ++ body);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.startsWith(u8, pipe.writtenTx(), "HTTP/1.1 403 Forbidden"));

    pipe.reset();
    try pipe.feedRx("POST /api/command HTTP/1.1\r\nHost: e24.local\r\nReferer: http://evil.example/csrf\r\nX-Espresso-Pin: 6300\r\nContent-Length: 20\r\n\r\n" ++ body);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.startsWith(u8, pipe.writtenTx(), "HTTP/1.1 403 Forbidden"));

    pipe.reset();
    try pipe.feedRx("POST /api/command HTTP/1.1\r\nHost: e24.local\r\nContent-Type: application/x-www-form-urlencoded\r\nX-Espresso-Pin: 6300\r\nContent-Length: 20\r\n\r\n" ++ body);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.startsWith(u8, pipe.writtenTx(), "HTTP/1.1 415 Unsupported Media Type"));

    // 3) minInt(i64) formatting and JSON parsing never panic
    var buf: [32]u8 = undefined;
    var pos: usize = 0;
    try appendI64(&buf, &pos, std.math.minInt(i64));
    try std.testing.expectEqualStrings("-9223372036854775808", buf[0..pos]);
    try std.testing.expectEqual(@as(?i64, std.math.minInt(i64)), jsonFindInt("{\"v\":-9223372036854775808}", "v"));
    try std.testing.expectEqual(@as(?i64, null), jsonFindInt("{\"v\":-9223372036854775809}", "v"));
}
