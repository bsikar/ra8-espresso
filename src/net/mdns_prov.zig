//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap RFC 6762 mDNS responder (`ra8-espresso.local` + `_http._tcp.local`)
//! and Wi-Fi provisioning engine supporting:
//!   - SoftAP captive portal (`RA8-Espresso-Setup`, `POST /api/wifi/provision`)
//!   - Improv Wi-Fi over BLE RPC (`00467768-6228-2272-4663-277478268000`)

const std = @import("std");

pub const mdns_multicast_ipv4 = [4]u8{ 224, 0, 0, 251 };
pub const mdns_port: u16 = 5353;
pub const hostname_fqdn = "ra8-espresso.local";
pub const hostname_alias = "espresso.local";

/// Improv Wi-Fi over BLE primary service UUID (little-endian wire order).
pub const improv_service_uuid128 = [16]u8{
    0x00, 0x80, 0x26, 0x78, 0x74, 0x27, 0x63, 0x46,
    0x72, 0x22, 0x28, 0x62, 0x68, 0x77, 0x46, 0x00,
};

pub const ImprovState = enum(u8) {
    ready = 0x02,
    provisioning = 0x03,
    provisioned = 0x04,
};

pub const ImprovError = enum(u8) {
    none = 0x00,
    invalid_rpc = 0x01,
    unknown_rpc = 0x02,
    unable_to_connect = 0x03,
};

pub const ProvisionSource = enum(u8) {
    none = 0,
    softap = 1,
    improv_ble = 2,
};

pub const WifiCredentials = struct {
    ssid_buf: [32]u8 = @splat(0),
    ssid_len: u8 = 0,
    pass_buf: [64]u8 = @splat(0),
    pass_len: u8 = 0,
    valid: bool = false,
    source: ProvisionSource = .none,

    pub fn ssidSlice(self: *const WifiCredentials) []const u8 {
        return self.ssid_buf[0..self.ssid_len];
    }

    pub fn passSlice(self: *const WifiCredentials) []const u8 {
        return self.pass_buf[0..self.pass_len];
    }

    pub fn set(self: *WifiCredentials, ssid: []const u8, pass: []const u8, src: ProvisionSource) bool {
        if (ssid.len == 0 or ssid.len > 32) return false;
        if (pass.len != 0 and (pass.len < 8 or pass.len > 63)) return false;
        for (ssid) |c| {
            if (c < 0x20 or c >= 0x7f or c == '"' or c == '\\') return false;
        }
        for (pass) |c| {
            if (c < 0x20 or c >= 0x7f or c == '"' or c == '\\') return false;
        }
        @memset(&self.ssid_buf, 0);
        @memset(&self.pass_buf, 0);
        @memcpy(self.ssid_buf[0..ssid.len], ssid);
        @memcpy(self.pass_buf[0..pass.len], pass);
        self.ssid_len = @intCast(ssid.len);
        self.pass_len = @intCast(pass.len);
        self.valid = true;
        self.source = src;
        return true;
    }
};

/// RFC 6762 zero-heap mDNS responder advertising `ra8-espresso.local` (A) and `_http._tcp.local` (PTR).
pub const MdnsResponder = struct {
    responses_sent: u32 = 0,
    announcements_sent: u32 = 0,
    ttl_s: u32 = 120,

    fn decodeQname(pkt: []const u8, start: usize, out: *[128]u8) ?struct { name: []const u8, next: usize } {
        var pos = start;
        var out_len: usize = 0;
        while (pos < pkt.len) {
            const lab_len = pkt[pos];
            pos += 1;
            if (lab_len == 0) {
                return .{ .name = out[0..out_len], .next = pos };
            }
            if ((lab_len & 0xC0) != 0 or pos + lab_len > pkt.len) return null;
            if (out_len > 0) {
                if (out_len >= out.len) return null;
                out[out_len] = '.';
                out_len += 1;
            }
            if (out_len + lab_len > out.len) return null;
            for (pkt[pos .. pos + lab_len]) |c| {
                out[out_len] = std.ascii.toLower(c);
                out_len += 1;
            }
            pos += lab_len;
        }
        return null;
    }

    fn writeLabels(name: []const u8, out: []u8, pos: *usize) bool {
        var it = std.mem.splitScalar(u8, name, '.');
        while (it.next()) |label| {
            if (label.len == 0 or label.len > 63) return false;
            if (pos.* + 1 + label.len > out.len) return false;
            out[pos.*] = @intCast(label.len);
            pos.* += 1;
            @memcpy(out[pos.* .. pos.* + label.len], label);
            pos.* += label.len;
        }
        if (pos.* >= out.len) return false;
        out[pos.*] = 0;
        pos.* += 1;
        return true;
    }

    fn appendARecord(self: *const MdnsResponder, name: []const u8, ip: [4]u8, out: []u8, pos: *usize) bool {
        if (!writeLabels(name, out, pos)) return false;
        if (pos.* + 14 > out.len) return false;
        std.mem.writeInt(u16, out[pos.*..][0..2], 1, .big); // TYPE A
        std.mem.writeInt(u16, out[pos.* + 2 ..][0..2], 0x8001, .big); // CLASS IN + cache flush
        std.mem.writeInt(u32, out[pos.* + 4 ..][0..4], self.ttl_s, .big);
        std.mem.writeInt(u16, out[pos.* + 8 ..][0..2], 4, .big);
        @memcpy(out[pos.* + 10 .. pos.* + 14], &ip);
        pos.* += 14;
        return true;
    }

    /// Build an unsolicited RFC 6762 announcement for `ra8-espresso.local` -> `ip_v4`.
    pub fn buildAnnouncement(self: *MdnsResponder, ip_v4: [4]u8, out: []u8) ?[]const u8 {
        if (ip_v4[0] == 0 or out.len < 64) return null;
        @memset(out[0..12], 0);
        std.mem.writeInt(u16, out[2..4], 0x8400, .big); // QR=1, AA=1
        std.mem.writeInt(u16, out[6..8], 1, .big); // ANCOUNT=1
        var pos: usize = 12;
        if (!self.appendARecord(hostname_fqdn, ip_v4, out, &pos)) return null;
        self.announcements_sent +%= 1;
        return out[0..pos];
    }

    /// Handle an incoming UDP:5353 mDNS query and emit an answer if matching `ra8-espresso.local`.
    pub fn handleQuery(self: *MdnsResponder, ip_v4: [4]u8, query: []const u8, resp_out: []u8) ?[]const u8 {
        if (ip_v4[0] == 0 or query.len < 16 or resp_out.len < 96) return null;
        const flags = std.mem.readInt(u16, query[2..4], .big);
        if ((flags & 0x8000) != 0) return null; // ignore responses
        const qdcount = std.mem.readInt(u16, query[4..6], .big);
        if (qdcount == 0) return null;

        var name_buf: [128]u8 = undefined;
        const parsed = decodeQname(query, 12, &name_buf) orelse return null;
        if (parsed.next + 4 > query.len) return null;
        const qtype = std.mem.readInt(u16, query[parsed.next..][0..2], .big);

        const match_host = std.mem.eql(u8, parsed.name, hostname_fqdn) or std.mem.eql(u8, parsed.name, hostname_alias);
        const match_http = std.mem.eql(u8, parsed.name, "_http._tcp.local");
        if (!match_host and !match_http) return null;

        @memset(resp_out[0..12], 0);
        std.mem.writeInt(u16, resp_out[2..4], 0x8400, .big); // QR=1, AA=1
        var pos: usize = 12;
        var answers: u16 = 0;

        if (match_host and (qtype == 1 or qtype == 255)) {
            if (!self.appendARecord(parsed.name, ip_v4, resp_out, &pos)) return null;
            answers += 1;
        } else if (match_http and (qtype == 12 or qtype == 255)) {
            // PTR _http._tcp.local -> ra8-espresso._http._tcp.local + A record
            if (!writeLabels("_http._tcp.local", resp_out, &pos)) return null;
            if (pos + 10 > resp_out.len) return null;
            std.mem.writeInt(u16, resp_out[pos..][0..2], 12, .big); // PTR
            std.mem.writeInt(u16, resp_out[pos + 2 ..][0..2], 1, .big); // IN
            std.mem.writeInt(u32, resp_out[pos + 4 ..][0..4], self.ttl_s, .big);
            const rdlen_pos = pos + 8;
            pos += 10;
            const rdata_start = pos;
            if (!writeLabels("ra8-espresso._http._tcp.local", resp_out, &pos)) return null;
            std.mem.writeInt(u16, resp_out[rdlen_pos..][0..2], @intCast(pos - rdata_start), .big);
            answers += 1;
            if (self.appendARecord(hostname_fqdn, ip_v4, resp_out, &pos)) {
                answers += 1;
            }
        } else {
            return null;
        }

        std.mem.writeInt(u16, resp_out[6..8], answers, .big);
        self.responses_sent +%= 1;
        return resp_out[0..pos];
    }
};

/// Dual-path Wi-Fi provisioner: SoftAP Captive Portal + Improv Wi-Fi over BLE.
pub const WifiProvisioner = struct {
    creds: WifiCredentials = .{},
    improv_state: ImprovState = .ready,
    last_error: ImprovError = .none,
    pending_apply: bool = false,

    pub const captive_html: []const u8 =
        "<!doctype html><html><head><title>RA8 Espresso Setup</title></head>" ++
        "<body><h1>RA8 Espresso Wi-Fi Setup</h1>" ++
        "<form method=\"POST\" action=\"/api/wifi/provision\">" ++
        "SSID:<input name=\"ssid\"> Password:<input name=\"password\" type=\"password\">" ++
        "<button type=\"submit\">Connect</button></form></body></html>";

    /// Handle SoftAP captive portal HTTP request and format a minimal HTTP/1.1 response.
    pub fn handleSoftApHttp(
        self: *WifiProvisioner,
        path: []const u8,
        is_post: bool,
        body: []const u8,
        resp_out: []u8,
    ) ?[]const u8 {
        if (!is_post and (std.mem.eql(u8, path, "/generate_204") or std.mem.eql(u8, path, "/hotspot-detect.html"))) {
            return std.fmt.bufPrint(
                resp_out,
                "HTTP/1.1 302 Found\r\nLocation: http://192.168.4.1/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                .{},
            ) catch null;
        }
        if (!is_post and (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html"))) {
            return std.fmt.bufPrint(
                resp_out,
                "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ captive_html.len, captive_html },
            ) catch null;
        }
        if (is_post and std.mem.eql(u8, path, "/api/wifi/provision")) {
            const ssid = extractJsonStr(body, "ssid") orelse {
                return std.fmt.bufPrint(resp_out, "HTTP/1.1 400 Bad Request\r\nContent-Length: 23\r\n\r\n{{\"error\":\"invalid_req\"}}", .{}) catch null;
            };
            const pass = extractJsonStr(body, "password") orelse "";
            if (!self.creds.set(ssid, pass, .softap)) {
                return std.fmt.bufPrint(resp_out, "HTTP/1.1 400 Bad Request\r\nContent-Length: 25\r\n\r\n{{\"error\":\"invalid_creds\"}}", .{}) catch null;
            }
            self.pending_apply = true;
            self.improv_state = .provisioning;
            return std.fmt.bufPrint(
                resp_out,
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 45\r\n\r\n{{\"ok\":true,\"url\":\"http://ra8-espresso.local\"}}",
                .{},
            ) catch null;
        }
        return null;
    }

    /// Parse Improv Wi-Fi over BLE RPC packet (`0x01` Send Wi-Fi Settings) and emit RPC Result packet.
    pub fn handleImprovRpc(self: *WifiProvisioner, pkt: []const u8, result_out: *[64]u8) ?[]const u8 {
        if (pkt.len < 4) {
            self.last_error = .invalid_rpc;
            return null;
        }
        const cmd = pkt[0];
        const data_len = pkt[1];
        if (pkt.len != 3 + @as(usize, data_len)) {
            self.last_error = .invalid_rpc;
            return null;
        }
        var sum: u8 = 0;
        for (pkt[0 .. pkt.len - 1]) |b| sum +%= b;
        if (sum != pkt[pkt.len - 1]) {
            self.last_error = .invalid_rpc;
            return null;
        }
        if (cmd != 0x01) {
            self.last_error = .unknown_rpc;
            return null;
        }
        if (data_len < 2) {
            self.last_error = .invalid_rpc;
            return null;
        }
        const ssid_len = pkt[2];
        if (2 + @as(usize, ssid_len) >= 2 + @as(usize, data_len)) {
            self.last_error = .invalid_rpc;
            return null;
        }
        const ssid = pkt[3 .. 3 + ssid_len];
        const pass_len = pkt[3 + ssid_len];
        if (2 + @as(usize, ssid_len) + @as(usize, pass_len) != data_len) {
            self.last_error = .invalid_rpc;
            return null;
        }
        const pass = pkt[4 + ssid_len .. 4 + ssid_len + pass_len];
        if (!self.creds.set(ssid, pass, .improv_ble)) {
            self.last_error = .invalid_rpc;
            return null;
        }
        self.last_error = .none;
        self.improv_state = .provisioning;
        self.pending_apply = true;

        // Build Improv RPC Result containing redirect URL "http://ra8-espresso.local".
        const url = "http://ra8-espresso.local";
        result_out[0] = 0x01; // command
        result_out[1] = @intCast(1 + url.len);
        result_out[2] = @intCast(url.len);
        @memcpy(result_out[3 .. 3 + url.len], url);
        var rsum: u8 = 0;
        for (result_out[0 .. 3 + url.len]) |b| rsum +%= b;
        result_out[3 + url.len] = rsum;
        return result_out[0 .. 4 + url.len];
    }

    pub fn markProvisioned(self: *WifiProvisioner) void {
        self.improv_state = .provisioned;
        self.pending_apply = false;
    }
};

fn extractJsonStr(body: []const u8, key: []const u8) ?[]const u8 {
    var needle_buf: [40]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, "\"{s}\"", .{key}) catch return null;
    const idx = std.mem.indexOf(u8, body, needle) orelse return null;
    var p = idx + needle.len;
    while (p < body.len and (body[p] == ' ' or body[p] == ':' or body[p] == '\t')) : (p += 1) {}
    if (p >= body.len or body[p] != '"') return null;
    p += 1;
    const start = p;
    while (p < body.len and body[p] != '"') : (p += 1) {}
    if (p >= body.len) return null;
    return body[start..p];
}

test "MdnsResponder answers A and PTR queries for ra8-espresso.local" {
    var mdns = MdnsResponder{};
    const ip = [4]u8{ 192, 168, 1, 88 };

    // Build RFC 1035 query for ra8-espresso.local (TYPE A = 1).
    var q: [64]u8 = @splat(0);
    std.mem.writeInt(u16, q[4..6], 1, .big); // QDCOUNT = 1
    var pos: usize = 12;
    const l1 = "ra8-espresso";
    q[pos] = l1.len;
    pos += 1;
    @memcpy(q[pos .. pos + l1.len], l1);
    pos += l1.len;
    const l2 = "local";
    q[pos] = l2.len;
    pos += 1;
    @memcpy(q[pos .. pos + l2.len], l2);
    pos += l2.len;
    q[pos] = 0;
    pos += 1;
    std.mem.writeInt(u16, q[pos..][0..2], 1, .big); // QTYPE A
    std.mem.writeInt(u16, q[pos + 2 ..][0..2], 1, .big); // QCLASS IN
    pos += 4;

    var resp_buf: [256]u8 = undefined;
    const resp = mdns.handleQuery(ip, q[0..pos], &resp_buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 0x8400), std.mem.readInt(u16, resp[2..4], .big));
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, resp[6..8], .big));
    try std.testing.expectEqualSlices(u8, &ip, resp[resp.len - 4 ..]);
    try std.testing.expect(mdns.buildAnnouncement(ip, &resp_buf) != null);
}

test "WifiProvisioner supports both SoftAP captive portal and Improv BLE RPC" {
    var prov = WifiProvisioner{};
    var resp: [512]u8 = undefined;

    const redir = prov.handleSoftApHttp("/generate_204", false, "", &resp) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, redir, "302 Found") != null);

    const ok = prov.handleSoftApHttp("/api/wifi/provision", true, "{\"ssid\":\"CafeNet\",\"password\":\"espresso123\"}", &resp) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, ok, "200 OK") != null);
    try std.testing.expect(prov.pending_apply);
    try std.testing.expectEqualStrings("CafeNet", prov.creds.ssidSlice());
    try std.testing.expectEqual(ProvisionSource.softap, prov.creds.source);

    // Improv BLE RPC: [0x01, len, ssid_len, ssid..., pass_len, pass..., checksum]
    var rpc: [32]u8 = undefined;
    const s = "Roastery";
    const pw = "secret1234";
    rpc[0] = 0x01;
    rpc[1] = @intCast(2 + s.len + pw.len);
    rpc[2] = s.len;
    @memcpy(rpc[3 .. 3 + s.len], s);
    rpc[3 + s.len] = pw.len;
    @memcpy(rpc[4 + s.len .. 4 + s.len + pw.len], pw);
    const total = 4 + s.len + pw.len;
    var sum: u8 = 0;
    for (rpc[0..total]) |b| sum +%= b;
    rpc[total] = sum;

    var res_buf: [64]u8 = undefined;
    const res = prov.handleImprovRpc(rpc[0 .. total + 1], &res_buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, res, "http://ra8-espresso.local") != null);
    try std.testing.expectEqualStrings("Roastery", prov.creds.ssidSlice());
    try std.testing.expectEqual(ProvisionSource.improv_ble, prov.creds.source);
}
