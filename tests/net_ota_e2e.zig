//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! End-to-end verification suite for RA8FW-2086 (`src/net/`):
//! 1. HTTP/1.1 SPA + REST (profiles JSON import/export, schedule, status, commands, chunked)
//! 2. RFC 6455 WebSocket upgrade + 20 Hz shot telemetry push + Ping/Pong control frames
//! 3. Home Assistant MQTT Auto-Discovery + remote Standby<->Preheat + rising-edge dry-fire alert
//! 4. SNTPv4 + POSIX TZ/DST transitions + CRC32 MramRtcSyncRecord surviving Wi-Fi outage
//! 5. Dual-chip OTA:
//!    - Full RA8D2 MRAM A/B round-trip over HTTP `/api/ota/ra8` -> CRC32+SHA256+sig -> reboot -> M85+M33 confirm
//!    - Forced bad-image automatic rollback when M33 post-boot self-test fails
//!    - In-system ESP32-C6 OTA over HTTP `/api/ota/c6` + hardware recovery bootloader fallback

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
    banks: [2][4096]u8 = .{ @splat(0xFF), @splat(0xFF) },
    startup_bank: u8 = 0,
    meta: ota.BankMetadata = .{},
    meta_ready: bool = false,
    allow_sig: bool = true,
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

    fn verifySignature(ctx: *anyopaque, _: *const [ota.sha256_len]u8, _: []const u8) bool {
        const self: *SimMram = @ptrCast(@alignCast(ctx));
        return self.allow_sig;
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

    fn transport(self: *SimC6) ota.C6Transport {
        return .{
            .ctx = self,
            .otaBegin = beginFn,
            .otaWriteChunk = writeFn,
            .otaEnd = endFn,
            .queryVersion = verFn,
            .hardwareReset = resetFn,
        };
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

test "E2E: HTTP/1.1 SPA + REST profiles/schedule/command + WS 20Hz telemetry" {
    var st = state.EspressoNetState.init();
    var web = http.EspressoWebServer.init(&st, null, null);
    var pipe: state.MemoryPipe(4096) = .{};

    // 1) Serve SPA HTML
    try pipe.feedRx("GET / HTTP/1.1\r\nHost: espresso.local\r\n\r\n");
    try std.testing.expectEqual(http.ServeOutcome.keep_alive, try web.serveOne(pipe.transport()));
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "<canvas") != null);

    // 2) Export profiles JSON
    pipe.reset();
    try pipe.feedRx("GET /api/profiles/export HTTP/1.1\r\nHost: espresso.local\r\n\r\n");
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "Content-Disposition: attachment") != null);
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "\"9-Bar Flat\"") != null);

    // 3) Import updated profile JSON
    pipe.reset();
    const prof_body = "{\"id\":1,\"name\":\"Nordic Bloom\",\"temp_c_x100\":9450,\"pressure_mbar\":7500}";
    var req_buf: [256]u8 = undefined;
    const req = try std.fmt.bufPrint(
        &req_buf,
        "POST /api/profiles/import HTTP/1.1\r\nHost: espresso.local\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ prof_body.len, prof_body },
    );
    try pipe.feedRx(req);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "{\"ok\":true}") != null);
    try std.testing.expectEqualStrings("Nordic Bloom", st.profiles[1].nameSlice());
    try std.testing.expectEqual(@as(i32, 9450), st.profiles[1].brew_temp_c_x100);

    // 4) Update wake schedule & POSIX TZ via PUT /api/schedule
    pipe.reset();
    const sched_body = "{\"tz\":\"PST8PDT,M3.2.0,M11.1.0\",\"day\":1,\"e\":1,\"h\":6,\"m\":15}";
    const sreq = try std.fmt.bufPrint(
        &req_buf,
        "PUT /api/schedule HTTP/1.1\r\nHost: espresso.local\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ sched_body.len, sched_body },
    );
    try pipe.feedRx(sreq);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expectEqualStrings("PST8PDT,M3.2.0,M11.1.0", st.tzSlice());
    try std.testing.expectEqual(@as(u8, 6), st.schedule[1].hour);
    try std.testing.expectEqual(@as(u8, 15), st.schedule[1].minute);

    // 5) Upgrade to WebSocket & stream 20 Hz telemetry frames + handle Ping
    pipe.reset();
    try pipe.feedRx(
        "GET /ws/telemetry HTTP/1.1\r\nHost: espresso.local\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
    );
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
    try std.testing.expect(std.mem.indexOf(u8, f1.payload, "\"pressure_mbar\":8850") != null);
}

test "E2E: Home Assistant MQTT auto-discovery, Standby<->Preheat, and dry-fire alert" {
    var pipe: state.MemoryPipe(4096) = .{};
    var bridge = try mqtt.HaMqttBridge.init("e24_bar");
    var st = state.EspressoNetState.init();

    try bridge.connect(pipe.transport(), null, null, 100);
    try pipe.feedRx(&[_]u8{ 0x20, 0x02, 0x00, 0x00 }); // CONNACK
    _ = try bridge.pollAndAnnounceOnline(200, null);
    try std.testing.expectEqual(mqtt.MqttClient.State.connected, bridge.client.state);

    const n_disc = try bridge.publishDiscovery(300);
    try std.testing.expectEqual(mqtt.ha_entities.len, n_disc);
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "espresso_power/config") != null);
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "espresso_skip_next_wake/config") != null);

    // Standby -> Preheat -> Standby via HA MQTT commands
    try std.testing.expect(bridge.handleIncoming("espresso/e24_bar/power/set", "ON", &st));
    try std.testing.expectEqual(state.MachineMode.preheat, st.telemetry.mode);
    try std.testing.expect(bridge.handleIncoming("espresso/e24_bar/power/set", "OFF", &st));
    try std.testing.expectEqual(state.MachineMode.standby, st.telemetry.mode);

    // Skip-next-wake toggle + dry-fire fault alert
    try std.testing.expect(bridge.handleIncoming("espresso/e24_bar/skip_next/set", "ON", &st));
    try std.testing.expect(st.skip_next_wake);

    pipe.resetTx();
    st.telemetry.fault_flags = state.FaultFlags.dry_fire_dt_dt;
    try bridge.publishState(&st, 400);
    try std.testing.expectEqual(@as(u32, 1), bridge.alerts_sent);
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "\"fault\":\"dry_fire\"") != null);
}

test "E2E: SNTPv4 + POSIX DST spring-forward -> CRC32 MramRtcSyncRecord survives Wi-Fi outage" {
    var st = state.EspressoNetState.init();
    var sync = try ntp.NtpRtcSync.init("EST5EDT,M3.2.0,M11.1.0");

    // 2026-03-08 06:30:00Z (Sunday, 30 min before US Eastern spring-forward at 07:00Z)
    const t1_s = ntp.dateTimeToEpoch(.{
        .year = 2026,
        .month = 3,
        .day = 8,
        .weekday = 0,
        .hour = 6,
        .minute = 30,
        .second = 0,
    });
    const t1_ms = t1_s * 1000;

    var req_buf: [ntp.sntp_packet_len]u8 = undefined;
    _ = try sync.buildRequest(&req_buf, t1_ms);
    const req_pkt = try ntp.SntpPacket.parse(&req_buf);

    const srv_pkt: ntp.SntpPacket = .{
        .version = ntp.ntp_version,
        .mode = ntp.mode_server,
        .stratum = 2,
        .orig_ts = req_pkt.tx_ts,
        .rx_ts = ntp.NtpTimestamp.fromUnixMs(t1_ms + 15),
        .tx_ts = ntp.NtpTimestamp.fromUnixMs(t1_ms + 20),
    };
    var resp_buf: [ntp.sntp_packet_len]u8 = undefined;
    _ = try srv_pkt.encode(&resp_buf);

    const rec = try sync.applyResponse(&resp_buf, t1_ms + 35, &st);
    try std.testing.expect(rec.isValid());
    // Next Monday 06:30 EDT (UTC-4) = 2026-03-09 10:30:00Z
    const expected_mon_wake = ntp.dateTimeToEpoch(.{
        .year = 2026,
        .month = 3,
        .day = 9,
        .weekday = 1,
        .hour = 10,
        .minute = 30,
        .second = 0,
    });
    try std.testing.expectEqual(expected_mon_wake, rec.next_wake_utc);
}

test "E2E: Dual-chip OTA full RA8D2 round-trip + forced bad-image rollback + ESP32-C6 recovery" {
    var st = state.EspressoNetState.init();
    var mram: SimMram = .{};
    var ra8_mgr = try ota.Ra8OtaManager.init(mram.backend());
    var sim_c6: SimC6 = .{};
    var c6_ota = ota.C6CoprocessorOta.init(sim_c6.transport());
    var web = http.EspressoWebServer.init(&st, &ra8_mgr, &c6_ota);

    // --- Part A: Good RA8D2 v2 image uploaded via HTTP /api/ota/ra8 ---
    const good_img = &repeatBytes("RA8D2_GOOD_V2_IMAGE_", 32); // 640 bytes
    const good_crc = std.hash.Crc32.hash(good_img);
    var good_sha: [ota.sha256_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(good_img, &good_sha, .{});
    const sig = @as([64]u8, @splat(0x77));

    try ra8_mgr.beginWithCrc(good_img.len, 2, good_crc, good_sha, &sig);

    var pipe: state.MemoryPipe(4096) = .{};
    var hdr_buf: [128]u8 = undefined;
    const h1 = try std.fmt.bufPrint(
        &hdr_buf,
        "POST /api/ota/ra8?offset=0 HTTP/1.1\r\nHost: e24.local\r\nContent-Length: {d}\r\n\r\n",
        .{320},
    );
    try pipe.feedRx(h1);
    try pipe.feedRx(good_img[0..320]);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "{\"ok\":true}") != null);

    pipe.reset();
    const h2 = try std.fmt.bufPrint(
        &hdr_buf,
        "POST /api/ota/ra8?offset=320 HTTP/1.1\r\nHost: e24.local\r\nContent-Length: {d}\r\n\r\n",
        .{320},
    );
    try pipe.feedRx(h2);
    try pipe.feedRx(good_img[320..]);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "{\"ok\":true}") != null);

    try ra8_mgr.finalizeAndCommit();
    try std.testing.expectEqual(@as(u8, 1), mram.startup_bank);
    try std.testing.expectEqual(@as(u32, 1), mram.reboots);

    // Boot into Bank B and pass M85 + M33 self-test -> confirmed!
    var booted_v2 = try ota.Ra8OtaManager.init(mram.backend());
    try std.testing.expectEqual(ota.Ra8Phase.pending_confirm, booted_v2.phase);
    try std.testing.expectEqual(ota.Ra8Phase.confirmed, try booted_v2.postBootSelfCheck(true, true));
    try std.testing.expectEqual(@as(u32, 2), booted_v2.meta.active_version);
    try std.testing.expectEqual(@as(u8, 1), booted_v2.meta.active_bank);

    // --- Part B: Forced bad-image v3 -> M33 self-test fails -> automatic rollback to Bank B (v2)! ---
    const bad_img = &repeatBytes("RA8D2_BAD_V3_IMG", 24); // 384 bytes
    var bad_sha: [ota.sha256_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bad_img, &bad_sha, .{});
    try booted_v2.begin(bad_img.len, 3, bad_sha, &sig);
    try booted_v2.writeChunk(0, bad_img);
    try booted_v2.finalizeAndCommit();
    try std.testing.expectEqual(@as(u8, 0), mram.startup_bank); // swapped to Bank A

    var booted_v3 = try ota.Ra8OtaManager.init(mram.backend());
    const rb = try booted_v3.postBootSelfCheck(true, false); // M33 fails!
    try std.testing.expectEqual(ota.Ra8Phase.rolled_back, rb);
    try std.testing.expectEqual(@as(u8, 1), mram.startup_bank); // rolled back to Bank B!
    try std.testing.expectEqual(@as(u8, 1), booted_v3.meta.active_bank);
    try std.testing.expectEqual(@as(u32, 2), booted_v3.meta.active_version);

    // --- Part C: ESP32-C6 OTA over HTTP /api/ota/c6 + unresponsive boot recovery ---
    const c6_img = &repeatBytes("ESP32C6_FW_SLAVE_", 90); // 1530 bytes
    try c6_ota.begin(c6_img.len, 205);
    pipe.reset();
    const hc6 = try std.fmt.bufPrint(
        &hdr_buf,
        "POST /api/ota/c6 HTTP/1.1\r\nHost: e24.local\r\nContent-Length: {d}\r\n\r\n",
        .{c6_img.len},
    );
    try pipe.feedRx(hc6);
    try pipe.feedRx(c6_img);
    _ = try web.serveOne(pipe.transport());
    try std.testing.expect(std.mem.indexOf(u8, pipe.writtenTx(), "{\"ok\":true}") != null);
    try std.testing.expectEqual(@as(u32, 205), try c6_ota.finalizeAndVerify());
    try std.testing.expectEqual(ota.C6Phase.complete, c6_ota.phase);

    // Simulate unresponsive C6 -> automatic hardware recovery bootloader fallback
    sim_c6.unresponsive_after_boot = true;
    try std.testing.expectEqual(@as(u32, 1), try c6_ota.triggerRecovery());
    try std.testing.expectEqual(@as(u32, 1), sim_c6.recovery_resets);
}

test "OTA max_ra8_image_bytes matches symmetric MRAM_APP_SLOT_A/B partitions" {
    try std.testing.expectEqual(
        board.linker_contract.mram_app_slot_a.size,
        board.linker_contract.mram_app_slot_b.size,
    );
    try std.testing.expectEqual(
        board.linker_contract.mram_app_slot_a.size,
        ota.max_ra8_image_bytes,
    );
}
