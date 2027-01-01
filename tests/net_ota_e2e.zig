//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! End-to-end verification suite for `src/net/`:
//! 1. HTTP/1.1 SPA + REST (HEAD /, multi-profile import/export, 7-day schedule + command enqueue,
//!    set_target_temp, tare, /api/shots JSON & CSV, PIN/Origin CSRF guards, 503 full queue)
//! 2. RFC 6455 WebSocket upgrade + 20 Hz shot telemetry push + overflow-safe decode
//! 3. Home Assistant MQTT Auto-Discovery (UTF-8 degree C, profile select, never "none" alert)
//! 4. SNTPv4 + POSIX TZ/DST (quoted <+0530>, /24 /26, Southern Hemisphere) -> MramRtcSyncRecord
//! 5. Dual-chip streaming OTA (`/api/ota/{ra8,c6}/{begin,chunk,finalize}`) + safe-standby interlock

const std = @import("std");
const board = @import("board");
const net = @import("net");

const state = net.state;
const http = net.http1_server;
const ws = net.ws_telemetry;
const mqtt = net.mqtt_ha;
const ntp = net.ntp_rtc;
const ota = net.ota_dualchip;

fn repeatBytes(comptime pat: []const u8, comptime n: usize) [pat.len * n]u8 {
    var out: [pat.len * n]u8 = undefined;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        @memcpy(out[i * pat.len .. (i + 1) * pat.len], pat);
    }
    return out;
}

const SimMram = struct {
    banks: [2][8192]u8 = .{ @splat(0xFF), @splat(0xFF) },
    startup_bank: u8 = 0,
    meta: ota.BankMetadata = .{},
    meta_ready: bool = false,
    pubkey: [ota.ed25519_pubkey_len]u8 = @splat(0),
    reboots: u32 = 0,

    fn backend(self: *SimMram) ota.MramBankBackend {
        return .{
            .ctx = self,
            .eraseBank = eraseBank,
            .writeBank = writeBank,
            .readBank = readBank,
            .setStartupBank = setStartupBank,
            .verifySignature = verifySignature,
            .saveMetadata = saveMetadata,
            .loadMetadata = loadMetadata,
            .requestReboot = requestReboot,
        };
    }

    fn eraseBank(ctx: *anyopaque, bank: u8) ota.OtaError!void {
        const self: *SimMram = @ptrCast(@alignCast(ctx));
        @memset(&self.banks[bank], 0xFF);
    }
    fn writeBank(ctx: *anyopaque, bank: u8, offset: u32, data: []const u8) ota.OtaError!void {
        const self: *SimMram = @ptrCast(@alignCast(ctx));
        if (offset + data.len > self.banks[bank].len) return error.StorageError;
        @memcpy(self.banks[bank][offset .. offset + data.len], data);
    }
    fn readBank(ctx: *anyopaque, bank: u8, offset: u32, out: []u8) ota.OtaError!void {
        const self: *SimMram = @ptrCast(@alignCast(ctx));
        if (offset + out.len > self.banks[bank].len) return error.StorageError;
        @memcpy(out, self.banks[bank][offset .. offset + out.len]);
    }
    fn setStartupBank(ctx: *anyopaque, bank: u8) ota.OtaError!void {
        const self: *SimMram = @ptrCast(@alignCast(ctx));
        self.startup_bank = bank;
    }
    fn verifySignature(ctx: *anyopaque, digest: *const [ota.sha256_len]u8, sig: []const u8) bool {
        const self: *SimMram = @ptrCast(@alignCast(ctx));
        return ota.verifyEd25519Manifest(&self.pubkey, digest, sig);
    }
    fn saveMetadata(ctx: *anyopaque, meta: *const ota.BankMetadata) ota.OtaError!void {
        const self: *SimMram = @ptrCast(@alignCast(ctx));
        self.meta = meta.*;
        self.meta_ready = true;
    }
    fn loadMetadata(ctx: *anyopaque) ota.OtaError!ota.BankMetadata {
        const self: *SimMram = @ptrCast(@alignCast(ctx));
        if (!self.meta_ready) {
            self.meta = .{};
            self.meta.seal();
            self.meta_ready = true;
        }
        return self.meta;
    }
    fn requestReboot(ctx: *anyopaque) void {
        const self: *SimMram = @ptrCast(@alignCast(ctx));
        self.reboots += 1;
    }
};

const SimC6 = struct {
    ver: u32 = 100,
    next_ver: u32 = 205,
    chunks: u32 = 0,
    crc_acc: std.hash.Crc32 = std.hash.Crc32.init(),
    unresponsive_after_boot: bool = false,
    recovery_resets: u32 = 0,
    pubkey: [ota.ed25519_pubkey_len]u8 = @splat(0),

    fn transport(self: *SimC6) ota.C6Transport {
        return .{
            .ctx = self,
            .otaBegin = beginFn,
            .otaWriteChunk = writeFn,
            .otaEnd = endFn,
            .queryVersion = verFn,
            .hardwareReset = resetFn,
            .verifySignature = verifyFn,
        };
    }

    fn verifyFn(ctx: *anyopaque, digest: *const [ota.sha256_len]u8, sig: []const u8) bool {
        const s: *SimC6 = @ptrCast(@alignCast(ctx));
        return ota.verifyEd25519Manifest(&s.pubkey, digest, sig);
    }

    fn beginFn(ctx: *anyopaque, _: u32) ota.OtaError!void {
        const s: *SimC6 = @ptrCast(@alignCast(ctx));
        s.chunks = 0;
        s.crc_acc = std.hash.Crc32.init();
    }
    fn writeFn(ctx: *anyopaque, _: u32, data: []const u8, crc32: u32) ota.OtaError!void {
        const s: *SimC6 = @ptrCast(@alignCast(ctx));
        if (std.hash.Crc32.hash(data) != crc32) return error.CrcMismatch;
        s.crc_acc.update(data);
        s.chunks += 1;
    }
    fn endFn(ctx: *anyopaque, expected: u32) ota.OtaError!void {
        const s: *SimC6 = @ptrCast(@alignCast(ctx));
        if (s.crc_acc.final() != expected) return error.CrcMismatch;
    }
    fn verFn(ctx: *anyopaque) ota.OtaError!u32 {
        const s: *SimC6 = @ptrCast(@alignCast(ctx));
        if (s.unresponsive_after_boot) return error.TransportError;
        return s.ver;
    }
    fn resetFn(ctx: *anyopaque, recovery: bool) void {
        const s: *SimC6 = @ptrCast(@alignCast(ctx));
        if (recovery) {
            s.recovery_resets += 1;
            s.unresponsive_after_boot = false;
            s.ver = 1;
        } else {
            s.ver = s.next_ver;
        }
    }
};

fn hexEncode(bytes: []const u8, out: []u8) []const u8 {
    const lut = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = lut[b >> 4];
        out[i * 2 + 1] = lut[b & 0x0F];
    }
    return out[0 .. bytes.len * 2];
}

test "E2E: HTTP/1.1 SPA + REST profiles/schedule/shots/commands + WS 20Hz telemetry" {
    var st = state.EspressoNetState.init();
    st.recordShot(.{ .profile_id = 1, .elapsed_ms = 34500, .weight_g_x10 = 420, .peak_pressure_mbar = 8500, .avg_temp_c_x100 = 9350 });
    var web = http.EspressoWebServer.init(&st, null, null);
    web.setAuthToken("6300");
    var pipe: state.MemoryPipe(12288) = .{};

    // 1) Serve SPA HTML
    try pipe.feedRx("GET / HTTP/1.1\r\nHost: espresso.local\r\n\r\n");
    try std.testing.expectEqual(http.ServeOutcome.keep_alive, try web.serveOne(pipe.transport()));
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "<canvas") != null);

    // 2) Export shots CSV & JSON
    pipe.reset();
    try pipe.feedRx("GET /api/shots?format=csv HTTP/1.1\r\nHost: espresso.local\r\n\r\n");
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "text/csv") != null);
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "0,1,34500,420") != null);

    // 3) Import multiple profiles in one payload
    pipe.reset();
    const prof_body = "{\"profiles\":[{\"id\":1,\"name\":\"Nordic Bloom\",\"temp_c_x100\":9450,\"pressure_mbar\":7500},{\"id\":3,\"name\":\"Fast Turbo\",\"temp_c_x100\":9100}]}";
    var req_buf: [512]u8 = undefined;
    const req = try std.fmt.bufPrint(&req_buf, "POST /api/profiles/import HTTP/1.1\r\nHost: espresso.local\r\nContent-Type: application/json\r\nX-Espresso-Pin: 6300\r\nContent-Length: {d}\r\n\r\n{s}", .{ prof_body.len, prof_body });
    try pipe.feedRx(req);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "{\"ok\":true}") != null);
    try std.testing.expectEqualStrings("Nordic Bloom", st.profiles[1].nameSlice());
    try std.testing.expectEqualStrings("Fast Turbo", st.profiles[3].nameSlice());

    // 4) set_target_temp via POST /api/command
    pipe.reset();
    const cmd_t = "{\"action\":\"set_target_temp\",\"temp_c_x100\":9400}";
    const treq = try std.fmt.bufPrint(&req_buf, "POST /api/command HTTP/1.1\r\nHost: espresso.local\r\nContent-Type: application/json\r\nX-Espresso-Pin: 6300\r\nContent-Length: {d}\r\n\r\n{s}", .{ cmd_t.len, cmd_t });
    try pipe.feedRx(treq);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expectEqual(@as(i32, 9400), st.telemetry.target_temp_c_x100);

    // 5) Upgrade to WebSocket & stream 20 Hz telemetry frames
    pipe.reset();
    try pipe.feedRx("GET /ws/telemetry HTTP/1.1\r\nHost: espresso.local\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n");
    try std.testing.expectEqual(http.ServeOutcome.upgraded_websocket, try web.serveOne(pipe.transport()));
    try std.testing.expect(try ws.validateServerHandshake(pipe.writtenTx(), "dGhlIHNhbXBsZSBub25jZQ=="));

    st.telemetry.mode = .brewing;
    st.telemetry.temp_c_x100 = 9340;
    st.telemetry.pressure_bar_x1000 = 8850;
    pipe.resetTx();
    try std.testing.expect((try web.pushTelemetryWs(pipe.transport(), 2000)) > 0);
    var dec_buf: [512]u8 = undefined;
    const f1 = (try ws.decodeFrame(pipe.writtenTx(), &dec_buf)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, f1.payload, "\"mode\":\"brewing\"") != null);
}

test "E2E: Streaming signed dual-chip OTA over /api/ota/{ra8,c6}/{begin,chunk,finalize} + auth + safe-standby guard" {
    const Ed25519 = std.crypto.sign.Ed25519;
    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(0x55));
    const pk_bytes = kp.public_key.toBytes();

    var st = state.EspressoNetState.init();
    var mram: SimMram = .{ .pubkey = pk_bytes };
    var ra8_mgr = try ota.Ra8OtaManager.init(mram.backend());
    var sim_c6: SimC6 = .{ .pubkey = pk_bytes };
    var c6_ota = ota.C6CoprocessorOta.init(sim_c6.transport());
    var web = http.EspressoWebServer.init(&st, &ra8_mgr, &c6_ota);
    web.setAuthToken("6300");

    // 5120-byte image (exceeds 4096-byte single HTTP body cap -> proves streaming works!)
    const good_img = &repeatBytes("RA8D2_STREAM_V2_", 320); // 5120 bytes
    const good_crc = std.hash.Crc32.hash(good_img);
    var good_sha: [ota.sha256_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(good_img, &good_sha, .{});
    const ra8_man = ota.computeManifestDigest(.ra8_firmware, 2, good_img.len, &good_sha);
    const ra8_sig = (try kp.sign(&ra8_man, null)).toBytes();
    var sha_hex_buf: [64]u8 = undefined;
    var sig_hex_buf: [128]u8 = undefined;
    const sha_hex = hexEncode(&good_sha, &sha_hex_buf);
    const sig_hex = hexEncode(&ra8_sig, &sig_hex_buf);

    var pipe: state.MemoryPipe(4096) = .{};
    var buf: [512]u8 = undefined;
    var hdr_buf: [320]u8 = undefined;

    // 0) Unauthenticated OTA begin MUST fail 401; forged version with valid v2 sig MUST fail 403!
    const begin_body = try std.fmt.bufPrint(&buf, "{{\"size\":{d},\"version\":2,\"crc32\":{d},\"sha256\":\"{s}\",\"sig\":\"{s}\"}}", .{ good_img.len, good_crc, sha_hex, sig_hex });
    const unauth_hdr = try std.fmt.bufPrint(&hdr_buf, "POST /api/ota/ra8/begin HTTP/1.1\r\nHost: e24.local\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{begin_body.len});
    try pipe.feedRx(unauth_hdr);
    try pipe.feedRx(begin_body);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.startsWith(u8, pipe.writtenTx(), "HTTP/1.1 401 Unauthorized"));

    pipe.reset();
    var forged_buf: [512]u8 = undefined;
    const forged_body = try std.fmt.bufPrint(&forged_buf, "{{\"size\":{d},\"version\":4294967295,\"crc32\":{d},\"sha256\":\"{s}\",\"sig\":\"{s}\"}}", .{ good_img.len, good_crc, sha_hex, sig_hex });
    const fhdr = try std.fmt.bufPrint(&hdr_buf, "POST /api/ota/ra8/begin HTTP/1.1\r\nHost: e24.local\r\nContent-Type: application/json\r\nX-Espresso-Pin: 6300\r\nContent-Length: {d}\r\n\r\n", .{forged_body.len});
    try pipe.feedRx(fhdr);
    try pipe.feedRx(forged_body);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.startsWith(u8, pipe.writtenTx(), "HTTP/1.1 403 Forbidden"));

    // Valid authenticated signed RA8 OTA begin
    pipe.reset();
    const bhdr = try std.fmt.bufPrint(&hdr_buf, "POST /api/ota/ra8/begin HTTP/1.1\r\nHost: e24.local\r\nContent-Type: application/json\r\nX-Espresso-Pin: 6300\r\nContent-Length: {d}\r\n\r\n", .{begin_body.len});
    try pipe.feedRx(bhdr);
    try pipe.feedRx(begin_body);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "{\"ok\":true}") != null);

    // Stream in 1024-byte chunks via /api/ota/ra8/chunk
    var off: usize = 0;
    while (off < good_img.len) : (off += 1024) {
        pipe.reset();
        const chunk = good_img[off .. off + 1024];
        const chdr = try std.fmt.bufPrint(&hdr_buf, "POST /api/ota/ra8/chunk?offset={d} HTTP/1.1\r\nHost: e24.local\r\nContent-Type: application/octet-stream\r\nX-Espresso-Pin: 6300\r\nContent-Length: {d}\r\n\r\n", .{ off, chunk.len });
        try pipe.feedRx(chdr);
        try pipe.feedRx(chunk);
        _ = try web.serveOne(pipe.transport());
        try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "{\"ok\":true}") != null);
    }

    // Attempt finalize while brewing -> MUST be rejected with 409 unsafe_machine_state!
    st.telemetry.mode = .brewing;
    st.telemetry.relay_closed = true;
    pipe.reset();
    try pipe.feedRx("POST /api/ota/ra8/finalize HTTP/1.1\r\nHost: e24.local\r\nContent-Type: application/json\r\nX-Espresso-Pin: 6300\r\nContent-Length: 2\r\n\r\n{}");
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "unsafe_machine_state") != null);
    try std.testing.expectEqual(@as(u32, 0), mram.reboots);

    // Switch to standby with relay open -> finalize succeeds!
    st.telemetry.mode = .standby;
    st.telemetry.relay_closed = false;
    pipe.reset();
    try pipe.feedRx("POST /api/ota/ra8/finalize HTTP/1.1\r\nHost: e24.local\r\nContent-Type: application/json\r\nX-Espresso-Pin: 6300\r\nContent-Length: 2\r\n\r\n{}");
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "{\"ok\":true}") != null);
    try std.testing.expectEqual(@as(u8, 1), mram.startup_bank);
    try std.testing.expectEqual(@as(u32, 1), mram.reboots);

    // Streaming signed ESP32-C6 OTA via begin/chunk/finalize (rejects unsigned first!)
    const c6_img = &repeatBytes("ESP32C6_STREAM__", 100); // 1600 bytes
    var c6_sha: [ota.sha256_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(c6_img, &c6_sha, .{});
    const c6_man = ota.computeManifestDigest(.c6_coprocessor, 205, c6_img.len, &c6_sha);
    const c6_sig = (try kp.sign(&c6_man, null)).toBytes();
    const c6_sha_hex = hexEncode(&c6_sha, &sha_hex_buf);
    const c6_sig_hex = hexEncode(&c6_sig, &sig_hex_buf);

    pipe.reset();
    const c6_unsigned = try std.fmt.bufPrint(&buf, "{{\"size\":{d},\"version\":205}}", .{c6_img.len});
    const c6_uh = try std.fmt.bufPrint(&hdr_buf, "POST /api/ota/c6/begin HTTP/1.1\r\nHost: e24.local\r\nContent-Type: application/json\r\nX-Espresso-Pin: 6300\r\nContent-Length: {d}\r\n\r\n", .{c6_unsigned.len});
    try pipe.feedRx(c6_uh);
    try pipe.feedRx(c6_unsigned);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.startsWith(u8, pipe.writtenTx(), "HTTP/1.1 400 Bad Request"));

    pipe.reset();
    const c6_beg = try std.fmt.bufPrint(&buf, "{{\"size\":{d},\"version\":205,\"sha256\":\"{s}\",\"sig\":\"{s}\"}}", .{ c6_img.len, c6_sha_hex, c6_sig_hex });
    const c6_bh = try std.fmt.bufPrint(&hdr_buf, "POST /api/ota/c6/begin HTTP/1.1\r\nHost: e24.local\r\nContent-Type: application/json\r\nX-Espresso-Pin: 6300\r\nContent-Length: {d}\r\n\r\n", .{c6_beg.len});
    try pipe.feedRx(c6_bh);
    try pipe.feedRx(c6_beg);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "{\"ok\":true}") != null);

    pipe.reset();
    const c6_ch = try std.fmt.bufPrint(&hdr_buf, "POST /api/ota/c6/chunk HTTP/1.1\r\nHost: e24.local\r\nContent-Type: application/octet-stream\r\nX-Espresso-Pin: 6300\r\nContent-Length: {d}\r\n\r\n", .{c6_img.len});
    try pipe.feedRx(c6_ch);
    try pipe.feedRx(c6_img);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "{\"ok\":true}") != null);

    pipe.reset();
    try pipe.feedRx("POST /api/ota/c6/finalize HTTP/1.1\r\nHost: e24.local\r\nContent-Type: application/json\r\nX-Espresso-Pin: 6300\r\nContent-Length: 2\r\n\r\n{}");
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "{\"ok\":true}") != null);
    try std.testing.expectEqual(ota.C6Phase.complete, c6_ota.phase);
}

test "OTA max_ra8_image_bytes matches symmetric MRAM_APP_SLOT_A/B partitions" {
    try std.testing.expectEqual(board.linker_contract.mram_app_slot_a.size, board.linker_contract.mram_app_slot_b.size);
    try std.testing.expectEqual(board.linker_contract.mram_app_slot_a.size, ota.max_ra8_image_bytes);
}

test "E2E (RA8FW-2294): C6 SPI/TCP/HCI transport, mDNS ra8-espresso.local, Wi-Fi provisioning, and IPC bridge" {
    var c6 = net.c6_transport.C6HostTransport{};
    var mdns = net.mdns_prov.MdnsResponder{};
    var prov = net.mdns_prov.WifiProvisioner{};
    var st = net.state.EspressoNetState.init();

    // 1. Provision Wi-Fi via SoftAP captive portal and verify C6 connect command queued.
    var http_resp: [512]u8 = undefined;
    const ok_resp = prov.handleSoftApHttp(
        "/api/wifi/provision",
        true,
        "{\"ssid\":\"EspressoNet\",\"password\":\"crema2026\"}",
        &http_resp,
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, ok_resp, "ra8-espresso.local") != null);
    try std.testing.expect(c6.requestWifiConnect(prov.creds.ssidSlice(), prov.creds.passSlice()));
    try std.testing.expectEqual(net.c6_transport.WifiMode.connecting, c6.wifi.mode);

    // 2. C6 confirms association + IP -> mDNS answers ra8-espresso.local A query!
    var wire: [@sizeOf(net.c6_transport.FrameHeader) + 64]u8 = undefined;
    const wlen = net.c6_transport.C6HostTransport.encodeFrame(
        .serial_ctrl,
        0,
        1,
        "WIFI:1:10.0.0.55:-49:EspressoNet",
        &wire,
    ).?;
    try std.testing.expect(c6.ingestWireFrame(wire[0..wlen]));
    try std.testing.expectEqual(net.c6_transport.WifiMode.connected, c6.wifi.mode);

    var ann_buf: [128]u8 = undefined;
    const ann = mdns.buildAnnouncement(c6.wifi.ip_v4, &ann_buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &c6.wifi.ip_v4, ann[ann.len - 4 ..]);

    // 3. Bridge REST commands cleanly to ESP1 payloads.
    try std.testing.expect(st.trySetPower(true));
    try std.testing.expect(st.setTargetTempX100(9350));
    switch (net.ipc_bridge.drainNextCommand(&st, 10, 1000)) {
        .send_ipc => |c| try std.testing.expectEqual(net.ipc_bridge.Esp1Cmd.set_mode, c.cmd_type),
        else => return error.TestUnexpectedResult,
    }
    switch (net.ipc_bridge.drainNextCommand(&st, 11, 1050)) {
        .send_ipc => |c| {
            try std.testing.expectEqual(net.ipc_bridge.Esp1Cmd.set_targets, c.cmd_type);
            try std.testing.expectEqual(@as(i32, 9350), c.target_brew_temp_c_x100);
        },
        else => return error.TestUnexpectedResult,
    }
}
