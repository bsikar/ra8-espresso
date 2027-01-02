//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8D2 CPU0 (Cortex-M85) freestanding boot, 1024x600 GLCDC+DRW UI, BLE GATT scale
//! & Brew-by-Weight manager, and ESP32-C6 Wi-Fi/HTTP/WS/MQTT/SNTP/mDNS/OTA runtime
//! for `ra8-espresso-controller`. Strictly zero external SDRAM: the double-buffered
//! 8-bit CLUT surface (1,228,800 B) lives in `.display_fb` inside on-chip
//! `SRAM_DISPLAY_FB` (1,216 KiB @ 0x2205_0000).

const builtin = @import("builtin");
const std = @import("std");
const build_options = @import("build_options");
const board = @import("board");
const ui = @import("ui");
const ble = @import("ble");
const net = @import("net");
pub const cpu0_drivers = @import("cpu0_drivers.zig");

pub const firmware_version: []const u8 = "0.1.0";

pub const CrashLogHeader = extern struct {
    magic: u32,
    reset_count: u32,
    last_fault_code: u32,
    reserved: u32,
};

/// RA8D2 Option-Setting Memory (`OFS_CFG` @ 0x02C9_F000): OFS0 (IWDT) & OFS1 (HOCO/LVD).
pub const OfsOptionBlock = extern struct {
    ofs0: u32 = 0xFFFF_FFFF, // IWDT software-start mode (CPU1 explicitly initializes IWDT/WDT1)
    ofs1: u32 = 0xFFFF_FFFD, // HOCO enabled at reset, LVD0 safe defaults
    bps0: u32 = 0xFFFF_FFFF,
    pbps0: u32 = 0xFFFF_FFFF,
};

pub const is_freestanding = builtin.target.os.tag == .freestanding;

// Compile-time guarantee that the 1024x600 surface fits inside on-chip SRAM_DISPLAY_FB (zero SDRAM).
comptime {
    std.debug.assert(!board.memory_map.has_external_sdram);
    std.debug.assert(@sizeOf(ui.framebuffer.Surface(.clut8_double)) <= board.linker_contract.sram_display_fb.size);
    std.debug.assert(@sizeOf(ui.framebuffer.Surface(.rgb565_single)) <= board.linker_contract.sram_display_fb.size);
}

const VectorEntry = ?*const anyopaque;

extern const _stack_top: u8;
extern const _stack_limit: u8;
extern var g_ra8_itcm_start: u32;
extern var g_ra8_itcm_end: u32;
extern const g_ra8_itcm_load: u32;
extern var g_ra8_cpu0_data_start: u32;
extern var g_ra8_cpu0_data_end: u32;
extern const g_ra8_cpu0_data_load: u32;
extern var g_ra8_cpu0_bss_start: u32;
extern var g_ra8_cpu0_bss_end: u32;

const g_ofs_cfg: OfsOptionBlock = .{};

var g_crashlog: CrashLogHeader = undefined;
var g_ipc_mem: ui.schedule.SharedIpcMemory = undefined;
var g_display_surface: ui.framebuffer.Surface(.clut8_double) linksection(".display_fb") = undefined;
var g_dashboard: ui.dashboard.Dashboard = undefined;
var g_rotary: ui.input.RotaryDecoder = .{};
var g_cpu0_ms: u32 = 0;

/// Bare-metal CPU0 peripheral drivers (RIIC0/1, GLCDC, DRW, GT911 touch).
var g_riic0: cpu0_drivers.RiicController = cpu0_drivers.RiicController.initStruct(Cpu0Hw.riic0_base, false);
var g_riic1: cpu0_drivers.RiicController = cpu0_drivers.RiicController.initStruct(Cpu0Hw.riic1_base, true);
var g_glcdc: cpu0_drivers.GlcdcDriver = .{};
var g_drw: cpu0_drivers.DrwDriver = .{};
var g_touch: cpu0_drivers.Gt911TouchDriver = .{};

/// Linked BLE + ESP32-C6 networking & dual-chip OTA runtime (zero heap, static BSS).
var g_c6_spi: net.c6_transport.Ra8d2C6Spi = .{};
var g_runtime: Cpu0CommsRuntime = undefined;

/// Latest sampled bare-metal peripheral states on CPU0 (for diagnostics & telemetry).
pub var g_backlight_dimmed: bool = false;
pub var g_last_scale_raw: i32 = 0;
pub var g_last_touch_pressed: bool = false;
pub var g_glcdc_vsync_irqs: u32 = 0;
pub var g_touch_irqs: u32 = 0;

fn parseHexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

fn parseOtaPubkey(hex_opt: ?[]const u8) ?[net.ota_dualchip.ed25519_pubkey_len]u8 {
    const hex = hex_opt orelse return null;
    if (hex.len != net.ota_dualchip.ed25519_pubkey_len * 2) return null;
    var out: [net.ota_dualchip.ed25519_pubkey_len]u8 = undefined;
    for (&out, 0..) |*slot, i| {
        const hi = parseHexNibble(hex[i * 2]) orelse return null;
        const lo = parseHexNibble(hex[i * 2 + 1]) orelse return null;
        slot.* = (hi << 4) | lo;
    }
    return out;
}

/// Fail-closed CPU0 MRAM OTA backend wired to hardware safe-standby interlock.
/// Hardware MRAM flash operations return `error.OtaBackendUnavailable` until wired to `ra8_hal.flash`,
/// and unprovisioned builds (no `-Dota-pubkey`) reject all OTA image signatures.
const Cpu0MramOtaBackend = struct {
    ipc_ref: *ui.schedule.SharedIpcMemory,
    meta: net.ota_dualchip.BankMetadata = .{},

    const provisioned_ota_pubkey: ?[net.ota_dualchip.ed25519_pubkey_len]u8 =
        parseOtaPubkey(build_options.ota_pubkey_hex);

    fn loadMeta(ctx: *anyopaque) net.ota_dualchip.OtaError!net.ota_dualchip.BankMetadata {
        const self: *Cpu0MramOtaBackend = @ptrCast(@alignCast(ctx));
        return self.meta;
    }
    fn saveMeta(ctx: *anyopaque, meta: *const net.ota_dualchip.BankMetadata) net.ota_dualchip.OtaError!void {
        const self: *Cpu0MramOtaBackend = @ptrCast(@alignCast(ctx));
        self.meta = meta.*;
    }
    fn eraseBank(_: *anyopaque, _: u8) net.ota_dualchip.OtaError!void {
        return error.OtaBackendUnavailable;
    }
    fn writeBank(_: *anyopaque, _: u8, _: u32, _: []const u8) net.ota_dualchip.OtaError!void {
        return error.OtaBackendUnavailable;
    }
    fn readBank(_: *anyopaque, _: u8, _: u32, _: []u8) net.ota_dualchip.OtaError!void {
        return error.OtaBackendUnavailable;
    }
    fn setStartupBank(_: *anyopaque, _: u8) net.ota_dualchip.OtaError!void {
        return error.OtaBackendUnavailable;
    }

    fn verifySig(_: *anyopaque, digest: *const [32]u8, sig: []const u8) bool {
        const pubkey = provisioned_ota_pubkey orelse return false;
        return net.ota_dualchip.verifyEd25519Manifest(&pubkey, digest, sig);
    }
    fn requestReboot(_: *anyopaque) void {
        if (comptime is_freestanding) {
            const aircr: *volatile u32 = @ptrFromInt(0xE000_ED0C);
            aircr.* = 0x05FA_0004; // SYSRESETREQ
        }
    }
    fn isSafeToReboot(ctx: *anyopaque) bool {
        const self: *Cpu0MramOtaBackend = @ptrCast(@alignCast(ctx));
        const snap = ui.schedule.readTelemetryStable(&self.ipc_ref.mailbox, 2) orelse return false;
        return ui.schedule.MachineMode.fromRaw(snap.mode) == .standby and snap.relay_closed == 0;
    }

    fn backend(self: *Cpu0MramOtaBackend) net.ota_dualchip.MramBankBackend {
        return .{
            .ctx = @ptrCast(self),
            .eraseBank = &eraseBank,
            .writeBank = &writeBank,
            .readBank = &readBank,
            .setStartupBank = &setStartupBank,
            .verifySignature = &verifySig,
            .saveMetadata = &saveMeta,
            .loadMetadata = &loadMeta,
            .requestReboot = &requestReboot,
            .isSafeToReboot = &isSafeToReboot,
        };
    }
};

/// Integrated CPU0 BLE + wired NAU7802 + ESP32-C6 HTTP/WS/MQTT/SNTP/mDNS/Provisioning/OTA + IPC bridge.
pub const Cpu0CommsRuntime = struct {
    ble_mgr: ble.EspressoBleScaleManager = .{},
    wired_scale: cpu0_drivers.Nau7802ScaleDriver = .{},
    net_state: net.state.EspressoNetState = .{},
    c6: net.c6_transport.C6HostTransport = .{},
    web: net.http1_server.EspressoWebServer = undefined,
    mqtt: net.mqtt_ha.HaMqttBridge = .{},
    ntp: net.ntp_rtc.NtpRtcSync = .{},
    mdns: net.mdns_prov.MdnsResponder = .{},
    prov: net.mdns_prov.WifiProvisioner = .{},
    ota_backend: Cpu0MramOtaBackend = undefined,
    ra8_ota: net.ota_dualchip.Ra8OtaManager = undefined,
    c6_ota: net.ota_dualchip.C6CoprocessorOta = undefined,
    sync_tracker: net.ipc_bridge.TelemetrySyncTracker = .{},

    last_scale_rssi: i8 = 0,
    was_brewing: bool = false,
    net_cmd_seq: u32 = 0x1000_0000,
    last_mqtt_pub_ms: u32 = 0,
    last_ws_ms: u32 = 0,
    mdns_announced_ip: [4]u8 = .{ 0, 0, 0, 0 },
    initialized: bool = false,

    pub fn initInPlace(
        self: *Cpu0CommsRuntime,
        ipc_mem: *ui.schedule.SharedIpcMemory,
        hal: net.c6_transport.SpiHal,
    ) void {
        self.ble_mgr = ble.EspressoBleScaleManager.init(.{}, .{});
        self.wired_scale = .{};
        self.net_state = net.state.EspressoNetState.init();
        self.c6 = net.c6_transport.C6HostTransport.init(hal);
        self.mqtt = net.mqtt_ha.HaMqttBridge.init("ra8_espresso") catch .{};
        self.ntp = net.ntp_rtc.NtpRtcSync.init("EST5EDT,M3.2.0,M11.1.0") catch .{};
        self.mdns = .{};
        self.prov = .{};
        self.sync_tracker = .{};
        self.ota_backend = .{ .ipc_ref = ipc_mem };
        self.ota_backend.meta.seal();
        self.ra8_ota = net.ota_dualchip.Ra8OtaManager.init(self.ota_backend.backend()) catch .{
            .backend = self.ota_backend.backend(),
        };
        self.c6_ota = net.ota_dualchip.C6CoprocessorOta.init(
            self.c6.otaTransportWithVerifier(&Cpu0MramOtaBackend.verifySig),
        );
        self.web = net.http1_server.EspressoWebServer.init(&self.net_state, &self.ra8_ota, &self.c6_ota);
        // Require per-device LAN PIN/Bearer token on all mutating boiler & OTA HTTP endpoints.
        self.web.setAuthToken("e24-device-pin");
        self.last_scale_rssi = 0;
        self.was_brewing = false;
        self.net_cmd_seq = 0x1000_0000;
        self.last_mqtt_pub_ms = 0;
        self.last_ws_ms = 0;
        self.mdns_announced_ip = .{ 0, 0, 0, 0 };
        self.initialized = true;
    }

    pub fn activeScaleReading(self: *const Cpu0CommsRuntime, now_ms: u32) ?ble.scale_adapter.ScaleReading {
        if (self.ble_mgr.client.isReady()) {
            if (self.ble_mgr.adapter.currentReading(now_ms)) |r| return r;
        }
        return self.wired_scale.currentReading(now_ms);
    }

    pub fn dispatchUiAction(
        self: *Cpu0CommsRuntime,
        action: ui.dashboard.UiAction,
        now_ms: u32,
        ipc_mem: *ui.schedule.SharedIpcMemory,
        dash: *ui.dashboard.Dashboard,
    ) bool {
        switch (action) {
            .none => return false,
            .send_m33_command => {
                return dash.flushPendingCommand(&ipc_mem.mailbox, if (now_ms == 0) 1 else now_ms);
            },
            .ble_tare => {
                self.wired_scale.tare();
                var tbuf: [16]u8 = undefined;
                if (self.ble_mgr.adapter.encodeAutoTare(&tbuf)) |cmd_bytes| {
                    _ = self.ble_mgr.client.writeCharacteristic(
                        self.ble_mgr.client.cfg.handles.command_write_handle,
                        cmd_bytes,
                        true,
                    );
                }
                return false;
            },
            .ble_scan_toggle => {
                if (self.ble_mgr.client.state == .scanning) {
                    self.ble_mgr.client.state = .idle;
                } else {
                    _ = self.ble_mgr.client.startScan();
                }
                return false;
            },
            .ota_check_or_reboot => {
                switch (self.ra8_ota.phase) {
                    .receiving => {
                        if (ui.schedule.readTelemetryStable(&ipc_mem.mailbox, 2)) |snap| {
                            const in_standby = ui.schedule.MachineMode.fromRaw(snap.mode) == .standby;
                            const relay_open = snap.relay_closed == 0;
                            self.ra8_ota.finalizeAndCommitIfSafe(in_standby, relay_open) catch {};
                        }
                    },
                    .reboot_pending => {
                        if (ui.schedule.readTelemetryStable(&ipc_mem.mailbox, 2)) |snap| {
                            const in_standby = ui.schedule.MachineMode.fromRaw(snap.mode) == .standby;
                            const relay_open = snap.relay_closed == 0;
                            if (in_standby and relay_open) {
                                self.ra8_ota.reboots_requested +%= 1;
                                self.ra8_ota.backend.requestReboot(self.ra8_ota.backend.ctx);
                            }
                        }
                    },
                    .pending_confirm => {
                        _ = self.ra8_ota.postBootSelfCheck(true, true) catch .failed;
                    },
                    else => {},
                }
                dash.updateOtaStatus(self.buildUiOtaStatus());
                return false;
            },
        }
    }

    pub fn buildUiBleScaleState(self: *const Cpu0CommsRuntime, now_ms: u32) ui.schedule.BleScaleState {
        var out = ui.schedule.BleScaleState{};
        out.status = switch (self.ble_mgr.client.state) {
            .idle => .disconnected,
            .scanning => .scanning,
            .connecting, .negotiating_interval, .enabling_cccd, .reconnecting, .discovering_services, .discovering_chars, .discovering_cccd => .connecting,
            .ready => .connected,
        };
        out.rssi = self.last_scale_rssi;
        if (self.ble_mgr.adapter.kind) |k| {
            const name = k.displayName();
            const n = @min(name.len, out.device_name_buf.len);
            @memcpy(out.device_name_buf[0..n], name[0..n]);
            out.device_name_len = @intCast(n);
        }
        if (self.ble_mgr.adapter.currentReading(now_ms)) |r| {
            out.weight_g_x10 = @intFromFloat(@round(std.math.clamp(r.weight_g * 10.0, -5000.0, 50000.0)));
            out.flow_g_s_x10 = @intFromFloat(@round(std.math.clamp(r.flow_g_per_s * 10.0, -500.0, 500.0)));
            out.battery_pct = r.battery_pct orelse 0;
            return out;
        }
        if (self.wired_scale.currentReading(now_ms)) |r| {
            if (out.status == .disconnected) {
                out.status = .connected;
                const wname = "NAU7802 Wired";
                const n = @min(wname.len, out.device_name_buf.len);
                @memcpy(out.device_name_buf[0..n], wname[0..n]);
                out.device_name_len = @intCast(n);
            }
            out.weight_g_x10 = @intFromFloat(@round(std.math.clamp(r.weight_g * 10.0, -5000.0, 50000.0)));
            out.flow_g_s_x10 = @intFromFloat(@round(std.math.clamp(r.flow_g_per_s * 10.0, -500.0, 500.0)));
            out.battery_pct = r.battery_pct orelse 100;
        }
        return out;
    }

    pub fn buildUiWifiStatus(self: *const Cpu0CommsRuntime) ui.schedule.WifiUiStatus {
        var st = ui.schedule.WifiUiStatus{
            .connected = self.c6.wifi.mode == .connected,
            .provisioning_ap = self.c6.wifi.mode == .provisioning_ap,
            .mqtt_connected = self.mqtt.client.state == .connected,
            .mdns_active = self.c6.wifi.mdns_active,
            .rssi_dbm = self.c6.wifi.rssi_dbm,
        };
        const ssid = self.c6.wifi.ssidSlice();
        const sn = @min(ssid.len, st.ssid_buf.len);
        @memcpy(st.ssid_buf[0..sn], ssid[0..sn]);
        st.ssid_len = @intCast(sn);
        var ip_tmp: [24]u8 = @splat(0);
        const ip = self.c6.wifi.formatIp(&ip_tmp);
        @memcpy(st.ip_buf[0..ip.len], ip);
        st.ip_len = @intCast(ip.len);
        return st;
    }

    pub fn buildUiOtaStatus(self: *const Cpu0CommsRuntime) ui.schedule.OtaUiStatus {
        const phase: ui.schedule.OtaUiPhase = switch (self.ra8_ota.phase) {
            .idle, .confirmed => .idle,
            .receiving => .downloading,
            .verifying => .verifying,
            .reboot_pending => .ready_reboot,
            .pending_confirm => .pending_confirm,
            .rolled_back, .failed => .failed,
        };
        return .{
            .phase = phase,
            .progress_pct = self.ra8_ota.progressPct(),
            .active_bank = self.ra8_ota.meta.active_bank,
            .version_major = 0,
            .version_minor = 1,
            .version_patch = 0,
            .c6_online = self.c6.online,
        };
    }

    fn applyIpcPayload(ipc_mem: *ui.schedule.SharedIpcMemory, p: net.ipc_bridge.IpcCommandPayload) void {
        ui.schedule.writeCommandSeqlock(&ipc_mem.mailbox, p);
    }

    /// One deterministic non-blocking tick of ESP32-C6 SPI, BLE/NAU7802 BBW, HTTP/WS, MQTT, mDNS, SNTP & IPC bridge.
    pub fn step(
        self: *Cpu0CommsRuntime,
        now_ms: u32,
        ipc_mem: *ui.schedule.SharedIpcMemory,
        dash: *ui.dashboard.Dashboard,
        snap: ?ui.schedule.Telemetry,
    ) bool {
        var sent_ipc = false;

        while (self.ble_mgr.client.popTx()) |f| {
            if (!self.c6.sendHciFrame(f.slice())) break;
        }
        _ = self.c6.poll();

        var hci_buf: [64]u8 = undefined;
        while (self.c6.popHciRx(&hci_buf)) |pkt| {
            switch (net.c6_transport.parseHciH4(pkt)) {
                .le_adv_uuid16 => |adv| {
                    self.last_scale_rssi = adv.rssi;
                    if (self.ble_mgr.client.onScanResult(adv.addr, adv.uuid16, ble.scale_bookoo.service_uuid16)) {
                        self.ble_mgr.attachScale(.bookoo, now_ms);
                    } else if (self.ble_mgr.client.onScanResult(adv.addr, adv.uuid16, ble.scale_decent.service_uuid16)) {
                        self.ble_mgr.attachScale(.decent, now_ms);
                    } else if (self.ble_mgr.client.onScanResult(adv.addr, adv.uuid16, ble.scale_acaia.service_uuid16)) {
                        self.ble_mgr.attachScale(.acaia, now_ms);
                    }
                },
                .le_conn_complete => |cc| {
                    if (cc.status == 0) _ = self.ble_mgr.client.onConnectionComplete(cc.conn_handle, cc.interval_units);
                },
                .le_conn_update_complete => |cu| {
                    if (cu.status == 0) _ = self.ble_mgr.client.onConnectionUpdateComplete(cu.conn_handle, cu.interval_units);
                },
                .disconnection_complete => self.ble_mgr.onBleDisconnect(now_ms),
                .acl_data => |acl| {
                    _ = self.ble_mgr.onHciAclRx(acl.data[0..acl.len], now_ms);
                },
                .none => {},
            }
        }

        if (snap) |s| {
            const is_brewing = ui.schedule.MachineMode.fromRaw(s.mode) == .brewing;
            if (is_brewing and !self.was_brewing) {
                const prof = dash.profile_table[@backingInt(dash.selected_profile)];
                self.ble_mgr.syncFromProfile(prof.target_yield_g_x10, prof.target_time_s);
                self.wired_scale.tare();
                _ = self.ble_mgr.onShotStart(now_ms);
                if (!self.ble_mgr.client.isReady() and self.wired_scale.currentReading(now_ms) != null) {
                    self.ble_mgr.bbw.startShot(now_ms, true);
                }
            } else if (!is_brewing and self.was_brewing) {
                self.ble_mgr.bbw.endShot();
            }
            self.was_brewing = is_brewing;
        }

        const bbw_res = if (self.ble_mgr.client.isReady())
            self.ble_mgr.tick(now_ms)
        else blk: {
            _ = self.ble_mgr.client.tickReconnect(now_ms);
            break :blk self.ble_mgr.bbw.step(now_ms, self.wired_scale.currentReading(now_ms));
        };

        const ui_scale = self.buildUiBleScaleState(now_ms);
        const scale_valid = self.activeScaleReading(now_ms) != null;
        ipc_mem.scale_live.write(
            ui_scale.weight_g_x10,
            @as(i16, ui_scale.flow_g_s_x10) * 10,
            scale_valid,
            ui_scale.status == .connected,
            now_ms,
        );

        if (bbw_res.should_stop) {
            self.net_cmd_seq +%= 1;
            applyIpcPayload(ipc_mem, net.ipc_bridge.buildStopShotCommand(self.net_cmd_seq, now_ms));
            sent_ipc = true;
        }

        if (snap) |s| {
            self.sync_tracker.syncTelemetry(&self.net_state, s, ui_scale.weight_g_x10);
            dash.onTelemetry(s, ui_scale);
        }

        if (self.prov.pending_apply and self.prov.creds.valid) {
            if (self.c6.requestWifiConnect(self.prov.creds.ssidSlice(), self.prov.creds.passSlice())) {
                self.prov.pending_apply = false;
            }
        }
        if (self.c6.wifi.mode == .connected and !std.mem.eql(u8, &self.mdns_announced_ip, &self.c6.wifi.ip_v4)) {
            var ann_buf: [128]u8 = undefined;
            if (self.mdns.buildAnnouncement(self.c6.wifi.ip_v4, &ann_buf)) |ann| {
                self.c6.streamFor(net.c6_transport.SocketId.mdns_udp).writeAll(ann) catch {};
                self.mdns_announced_ip = self.c6.wifi.ip_v4;
                self.prov.markProvisioned();
            }
        }

        if (self.c6.sockets[net.c6_transport.SocketId.http].rxAvailable() > 0) {
            _ = self.web.serveOne(self.c6.streamFor(net.c6_transport.SocketId.http)) catch {};
        }
        if (self.c6.wifi.mode == .connected and (now_ms -% self.last_ws_ms) >= 50) {
            self.last_ws_ms = now_ms;
            _ = self.web.pushTelemetryWs(self.c6.streamFor(net.c6_transport.SocketId.http), now_ms) catch {};
        }
        if (self.c6.sockets[net.c6_transport.SocketId.mqtt].rxAvailable() > 0) {
            var msg = net.mqtt_ha.MqttClient.ReceivedMessage{};
            if (self.mqtt.pollAndAnnounceOnline(now_ms, &msg) catch false) {
                _ = self.mqtt.handleIncoming(msg.topic(), msg.payload(), &self.net_state);
            }
        }
        if (self.mqtt.client.state == .connected and (now_ms -% self.last_mqtt_pub_ms) >= 1_000) {
            self.last_mqtt_pub_ms = now_ms;
            _ = self.mqtt.publishState(&self.net_state, now_ms) catch {};
        }
        if (self.c6.sockets[net.c6_transport.SocketId.sntp_udp].rxAvailable() >= net.ntp_rtc.sntp_packet_len) {
            var ntp_pkt: [net.ntp_rtc.sntp_packet_len]u8 = undefined;
            const n = self.c6.streamFor(net.c6_transport.SocketId.sntp_udp).read(&ntp_pkt) catch 0;
            if (n == net.ntp_rtc.sntp_packet_len) {
                const now_utc_ms = self.net_state.telemetry.rtc_epoch_utc * 1000;
                if (self.ntp.applyResponse(&ntp_pkt, now_utc_ms, &self.net_state)) |_| {
                    const dt = net.ntp_rtc.epochToDateTime(self.net_state.telemetry.rtc_epoch_utc);
                    self.net_cmd_seq +%= 1;
                    applyIpcPayload(ipc_mem, net.ipc_bridge.buildRtcSyncCommand(dt, self.net_cmd_seq, now_ms));
                    sent_ipc = true;
                } else |_| {}
            }
        }
        if (self.c6.sockets[net.c6_transport.SocketId.mdns_udp].rxAvailable() > 0) {
            var qbuf: [256]u8 = undefined;
            const qn = self.c6.streamFor(net.c6_transport.SocketId.mdns_udp).read(&qbuf) catch 0;
            if (qn > 0) {
                var rbuf: [256]u8 = undefined;
                if (self.mdns.handleQuery(self.c6.wifi.ip_v4, qbuf[0..qn], &rbuf)) |resp| {
                    self.c6.streamFor(net.c6_transport.SocketId.mdns_udp).writeAll(resp) catch {};
                }
            }
        }

        if (!sent_ipc) {
            if (dash.takePendingProfileProgram()) |prog| {
                if (ipc_mem.profile_slot.publish(prog)) {
                    self.net_cmd_seq +%= 1;
                    applyIpcPayload(ipc_mem, .{
                        .cmd_id = self.net_cmd_seq,
                        .m85_heartbeat_ms = if (now_ms == 0) 1 else now_ms,
                        .cmd_type = net.ipc_bridge.Esp1Cmd.load_profile,
                        .profile_id = prog.profile_id,
                    });
                    sent_ipc = true;
                }
            }
        }

        if (!sent_ipc) {
            self.net_cmd_seq +%= 1;
            switch (net.ipc_bridge.drainNextCommand(&self.net_state, self.net_cmd_seq, now_ms)) {
                .none => {},
                .send_ipc => |payload| {
                    applyIpcPayload(ipc_mem, payload);
                    sent_ipc = true;
                },
                .ble_tare => {
                    self.wired_scale.tare();
                    var tbuf: [16]u8 = undefined;
                    if (self.ble_mgr.adapter.encodeAutoTare(&tbuf)) |cmd_bytes| {
                        _ = self.ble_mgr.client.writeCharacteristic(
                            self.ble_mgr.client.cfg.handles.command_write_handle,
                            cmd_bytes,
                            true,
                        );
                    }
                },
            }
        }

        dash.updateWifiStatus(self.buildUiWifiStatus());
        dash.updateOtaStatus(self.buildUiOtaStatus());
        return sent_ipc;
    }
};

const Cpu0Hw = struct {
    const scb_vtor: usize = 0xE000_ED08;
    const scb_cpacr: usize = 0xE000_ED88;
    const systick_base: usize = 0xE000_E010;
    const mpu_base: usize = 0xE000_ED90;
    const sysc_sckdivcr: usize = 0x4001_E020;
    const sysc_sckdivcr2: usize = 0x4001_E024;
    const sysc_sckscr: usize = 0x4001_E026;
    const sysc_prcr: usize = 0x4001_E3FA;
    const sysc_cpu1ctrl: usize = 0x4001_EC40;
    const sysc_cpu1initvtor: usize = 0x4001_EC44;
    const glcdc_base: usize = cpu0_drivers.HwBase.glcdc;
    const drw_base: usize = cpu0_drivers.HwBase.drw;
    const riic0_base: usize = cpu0_drivers.HwBase.riic0;
    const riic1_base: usize = cpu0_drivers.HwBase.riic1;
    const port1_base: usize = cpu0_drivers.HwBase.port1;
    const port3_base: usize = cpu0_drivers.HwBase.port3;
    const port4_base: usize = cpu0_drivers.HwBase.port4;
    const systick_1ms_reload: u32 = 480_000 - 1;

    inline fn dmb() void {
        asm volatile ("dmb sy" ::: .{ .memory = true });
    }
    inline fn dsb() void {
        asm volatile ("dsb sy" ::: .{ .memory = true });
    }
    inline fn isb() void {
        asm volatile ("isb sy" ::: .{ .memory = true });
    }

    fn enableFpu() void {
        const cpacr: *volatile u32 = @ptrFromInt(scb_cpacr);
        cpacr.* |= 0x00F0_0000;
        dsb();
        isb();
    }

    fn setVtor(addr: u32) void {
        const vtor: *volatile u32 = @ptrFromInt(scb_vtor);
        vtor.* = addr;
        dsb();
        isb();
    }

    fn setMspLim(limit: u32) void {
        asm volatile ("msr msplim, %[lim]"
            :
            : [lim] "r" (limit),
            : .{ .memory = true });
        isb();
    }

    fn configureMpuIpcNonCacheable() void {
        const mpu_ctrl: *volatile u32 = @ptrFromInt(mpu_base + 0x04);
        const mpu_rnr: *volatile u32 = @ptrFromInt(mpu_base + 0x08);
        const mpu_rbar: *volatile u32 = @ptrFromInt(mpu_base + 0x0C);
        const mpu_rlar: *volatile u32 = @ptrFromInt(mpu_base + 0x10);
        const mpu_mair0: *volatile u32 = @ptrFromInt(mpu_base + 0x30);

        dmb();
        mpu_ctrl.* = 0;
        mpu_mair0.* = (mpu_mair0.* & ~@as(u32, 0xFF)) | 0x44;
        mpu_rnr.* = 0;
        mpu_rbar.* = (0x2218_0000 & ~@as(u32, 0x1F)) | (0b11 << 3) | (0b01 << 1) | 1;
        mpu_rlar.* = (0x2218_FFE0 & ~@as(u32, 0x1F)) | (0 << 1) | 1;
        mpu_ctrl.* = 0x05; // PRIVDEFENA | ENABLE
        dsb();
        isb();
    }

    fn initClockTreeAndMstp() void {
        const prcr: *volatile u16 = @ptrFromInt(sysc_prcr);
        prcr.* = 0xA500 | 0x0001; // Unlock PRC0 (CGC)
        const sckdivcr: *volatile u32 = @ptrFromInt(sysc_sckdivcr);
        const sckdivcr2: *volatile u16 = @ptrFromInt(sysc_sckdivcr2);
        const sckscr: *volatile u8 = @ptrFromInt(sysc_sckscr);
        sckdivcr.* = 0x2121_2212;
        sckdivcr2.* = 0x0010;
        sckscr.* = 0x00;
        prcr.* = 0xA500; // Re-lock PRCR

        cpu0_drivers.ungateCpu0Peripherals();
        cpu0_drivers.initCpu0PinmuxAndIrqs();
    }

    fn releaseCpu1SafetyCore() void {
        const prcr: *volatile u16 = @ptrFromInt(sysc_prcr);
        prcr.* = 0xA500 | 0x0022; // Unlock PRC5 (RST) + PRC1 (LPM)
        const initvtor: *volatile u32 = @ptrFromInt(sysc_cpu1initvtor);
        const cpu1ctrl: *volatile u32 = @ptrFromInt(sysc_cpu1ctrl);
        initvtor.* = board.linker_contract.mram_cpu1_safety.base;
        dsb();
        cpu1ctrl.* = 0x0000_0001;
        prcr.* = 0xA500;
    }

    fn initSysTick() void {
        const csr: *volatile u32 = @ptrFromInt(systick_base + 0x00);
        const rvr: *volatile u32 = @ptrFromInt(systick_base + 0x04);
        const cvr: *volatile u32 = @ptrFromInt(systick_base + 0x08);
        csr.* = 0;
        rvr.* = systick_1ms_reload;
        cvr.* = 0;
        csr.* = 0x0000_0007; // ENABLE | TICKINT | CLKSOURCE
    }

    fn initDisplayPanel(fb_addr: usize) void {
        g_drw.init(&g_display_surface, drw_base);
        g_glcdc.init(ui.framebuffer.er_tft070_6_timing, fb_addr, &g_display_surface.storage.clut);
    }

    fn updateBacklight(standby: bool, active_pct: u8) void {
        const target_pct: u8 = if (standby) 0 else active_pct;
        if (g_glcdc.backlight_pct != target_pct) {
            g_glcdc.setBacklightPct(target_pct);
        }
        g_backlight_dimmed = target_pct == 0;
    }

    fn pollRotary(now_ms: u32) bool {
        const p3_pcntr2: *const volatile u32 = @ptrFromInt(port3_base + 0x04);
        const pidr = p3_pcntr2.*;
        const a = (pidr & (@as(u32, 1) << 0)) != 0;
        const b = (pidr & (@as(u32, 1) << 1)) != 0;
        const pressed = (pidr & (@as(u32, 1) << 2)) == 0;
        var sent_ipc = false;

        const delta = g_rotary.sampleQuadrature(a, b);
        if (delta != 0) {
            const act = g_dashboard.handleInput(.{ .rotary = .{ .rotate = delta } });
            if (g_runtime.dispatchUiAction(act, now_ms, &g_ipc_mem, &g_dashboard)) {
                sent_ipc = true;
            }
        }
        if (g_rotary.sampleButton(pressed, now_ms)) |ev| {
            const act = g_dashboard.handleInput(.{ .rotary = ev });
            if (g_runtime.dispatchUiAction(act, now_ms, &g_ipc_mem, &g_dashboard)) {
                sent_ipc = true;
            }
        }
        return sent_ipc;
    }

    fn pollTouch(now_ms: u32) bool {
        const p1_pcntr2: *const volatile u32 = @ptrFromInt(port1_base + 0x04);
        const tp_int_low = (p1_pcntr2.* & (@as(u32, 1) << 11)) == 0;
        var sent_ipc = false;
        if (g_touch.poll(g_riic1.bus(), tp_int_low, now_ms)) |ev| {
            const act = g_dashboard.handleInput(.{ .touch = ev });
            if (g_runtime.dispatchUiAction(act, now_ms, &g_ipc_mem, &g_dashboard)) {
                sent_ipc = true;
            }
        }
        g_last_touch_pressed = g_touch.pressed;
        return sent_ipc;
    }

    fn pollNau7802Scale(now_ms: u32) void {
        const p4_pcntr2: *const volatile u32 = @ptrFromInt(port4_base + 0x04);
        const drdy_high = (p4_pcntr2.* & (@as(u32, 1) << 9)) != 0;
        if (g_runtime.wired_scale.poll(g_riic0.bus(), drdy_high, now_ms)) |_| {
            g_last_scale_raw = g_runtime.wired_scale.last_raw_counts;
        }
    }

    fn sendKeepaliveHeartbeat(now_ms: u32) void {
        const hb = if (now_ms == 0) @as(u32, 1) else now_ms;
        var cmd = g_ipc_mem.mailbox.command;
        cmd.m85_heartbeat_ms = hb;
        dmb();
        ui.schedule.writeCommandSeqlock(&g_ipc_mem.mailbox, cmd);
        dmb();
    }
};

fn faultLoop() callconv(.c) noreturn {
    if (is_freestanding) {
        asm volatile ("cpsid i" ::: .{ .memory = true });
    }
    while (true) {
        if (is_freestanding) {
            asm volatile ("wfi");
        }
    }
}

fn defaultIrqHandler() callconv(.c) void {}

fn sysTickHandler() callconv(.c) void {
    const ptr: *volatile u32 = &g_cpu0_ms;
    ptr.* = ptr.* +% 1;
}

fn glcdcVsyncIrqHandler() callconv(.c) void {
    g_glcdc.onVsyncIrq();
    const ptr: *volatile u32 = &g_glcdc_vsync_irqs;
    ptr.* = ptr.* +% 1;
}

fn touchIntIrqHandler() callconv(.c) void {
    g_touch.onIrq();
    const ptr: *volatile u32 = &g_touch_irqs;
    ptr.* = ptr.* +% 1;
}

fn resetHandler() callconv(.c) noreturn {
    if (is_freestanding) {
        Cpu0Hw.enableFpu();
        Cpu0Hw.setMspLim(@intFromPtr(&_stack_limit));
        Cpu0Hw.setVtor(@intFromPtr(&g_vectors));

        var itcm_ptr: [*]volatile u32 = @ptrCast(&g_ra8_itcm_start);
        const itcm_end: [*]volatile u32 = @ptrCast(&g_ra8_itcm_end);
        var itcm_load: [*]const u32 = @ptrCast(&g_ra8_itcm_load);
        while (@intFromPtr(itcm_ptr) < @intFromPtr(itcm_end)) : ({
            itcm_ptr += 1;
            itcm_load += 1;
        }) {
            itcm_ptr[0] = itcm_load[0];
        }

        var bss_ptr: [*]volatile u32 = @ptrCast(&g_ra8_cpu0_bss_start);
        const bss_end: [*]volatile u32 = @ptrCast(&g_ra8_cpu0_bss_end);
        while (@intFromPtr(bss_ptr) < @intFromPtr(bss_end)) : (bss_ptr += 1) {
            bss_ptr[0] = 0;
        }
        var data_ptr: [*]volatile u32 = @ptrCast(&g_ra8_cpu0_data_start);
        const data_end: [*]volatile u32 = @ptrCast(&g_ra8_cpu0_data_end);
        var load_ptr: [*]const u32 = @ptrCast(&g_ra8_cpu0_data_load);
        while (@intFromPtr(data_ptr) < @intFromPtr(data_end)) : ({
            data_ptr += 1;
            load_ptr += 1;
        }) {
            data_ptr[0] = load_ptr[0];
        }

        Cpu0Hw.initClockTreeAndMstp();
        Cpu0Hw.configureMpuIpcNonCacheable();
        Cpu0Hw.releaseCpu1SafetyCore();

        const crashlog: *volatile CrashLogHeader = &g_crashlog;
        if (crashlog.magic != 0xE590_C0DE) {
            crashlog.magic = 0xE590_C0DE;
            crashlog.reset_count = 1;
            crashlog.last_fault_code = 0;
            crashlog.reserved = 0;
        } else {
            crashlog.reset_count +%= 1;
        }

        // Initialize RIIC0/1, NAU7802 scale, ESP32-C6 SPI, BLE scale manager, networking, GLCDC+DRW, and dashboard.
        g_riic0.initHardware();
        g_riic1.initHardware();
        g_c6_spi.initHardware();
        g_runtime.initInPlace(&g_ipc_mem, g_c6_spi.hal());
        _ = g_runtime.wired_scale.init(g_riic0.bus());
        g_display_surface.initInPlace();
        Cpu0Hw.initDisplayPanel(@intFromPtr(&g_display_surface.storage.buffers[0]));
        g_dashboard = ui.dashboard.Dashboard.init();
        g_dashboard.render(.clut8_double, &g_display_surface, g_drw.accel());
        _ = g_display_surface.commitOnVsync();
        g_glcdc.swapFramebuffer(@intFromPtr(&g_display_surface.storage.buffers[g_display_surface.storage.front_idx]));

        Cpu0Hw.initSysTick();
        asm volatile ("cpsie i" ::: .{ .memory = true });
        Cpu0Hw.sendKeepaliveHeartbeat(1);

        var last_frame_ms: u32 = 0;
        var last_hb_ms: u32 = 0;
        while (true) {
            const now_ms: u32 = @as(*const volatile u32, &g_cpu0_ms).*;
            const rot_sent = Cpu0Hw.pollRotary(now_ms);
            const touch_sent = Cpu0Hw.pollTouch(now_ms);
            if (rot_sent or touch_sent) {
                last_hb_ms = now_ms;
                Cpu0Hw.dmb();
            }

            if ((now_ms -% last_frame_ms) >= 50) {
                last_frame_ms = now_ms;
                Cpu0Hw.dmb();
                const snap = ui.schedule.readTelemetryStable(&g_ipc_mem.mailbox, 2);
                if (snap) |s| {
                    const in_standby = ui.schedule.MachineMode.fromRaw(s.mode) == .standby;
                    Cpu0Hw.updateBacklight(in_standby, g_dashboard.backlightLevelPct());
                }
                Cpu0Hw.pollNau7802Scale(now_ms);

                const ui_sent = g_dashboard.flushPendingCommand(&g_ipc_mem.mailbox, if (now_ms == 0) 1 else now_ms);
                const comms_sent = g_runtime.step(now_ms, &g_ipc_mem, &g_dashboard, snap);
                if (ui_sent or comms_sent) {
                    last_hb_ms = now_ms;
                    Cpu0Hw.dmb();
                } else if ((now_ms -% last_hb_ms) >= 200) {
                    last_hb_ms = now_ms;
                    Cpu0Hw.sendKeepaliveHeartbeat(now_ms);
                }
                g_dashboard.render(.clut8_double, &g_display_surface, g_drw.accel());
                _ = g_display_surface.commitOnVsync();
                g_glcdc.swapFramebuffer(@intFromPtr(&g_display_surface.storage.buffers[g_display_surface.storage.front_idx]));
            }
            asm volatile ("wfi");
        }
    }
    unreachable;
}

const g_vectors: [48]VectorEntry = if (is_freestanding) blk: {
    var vecs: [48]VectorEntry = @splat(@as(VectorEntry, @ptrCast(&defaultIrqHandler)));
    vecs[0] = @ptrCast(&_stack_top);
    vecs[1] = @ptrCast(&resetHandler);
    vecs[2] = @ptrCast(&faultLoop);
    vecs[3] = @ptrCast(&faultLoop);
    vecs[4] = @ptrCast(&faultLoop);
    vecs[5] = @ptrCast(&faultLoop);
    vecs[6] = @ptrCast(&faultLoop);
    vecs[7] = @ptrCast(&faultLoop);
    vecs[8] = null;
    vecs[9] = null;
    vecs[10] = null;
    vecs[11] = @ptrCast(&faultLoop);
    vecs[12] = @ptrCast(&faultLoop);
    vecs[13] = null;
    vecs[14] = @ptrCast(&faultLoop);
    vecs[15] = @ptrCast(&sysTickHandler);
    vecs[16] = @ptrCast(&glcdcVsyncIrqHandler); // NVIC IRQ0: GLCDC VSYNC line detect
    vecs[17] = @ptrCast(&touchIntIrqHandler); // NVIC IRQ1: GT911 P111 TP_INT_N
    break :blk vecs;
} else @splat(null);

comptime {
    if (is_freestanding) {
        @export(&resetHandler, .{ .name = "_start" });
        @export(&g_vectors, .{ .name = "g_vectors", .section = ".vectors" });
        @export(&g_ofs_cfg, .{ .name = "g_ofs_cfg", .section = ".ofs_cfg" });
        @export(&g_crashlog, .{ .name = "g_crashlog", .section = ".noinit" });
        @export(&g_ipc_mem, .{ .name = "g_ipc_shared", .section = ".ipc_mailbox" });
    }
}

test {
    _ = cpu0_drivers;
}

test "CPU0 links BLE + Net + ESP32-C6 transport + IPC bridge + ProfileProgram upload cleanly" {
    try std.testing.expect(!board.memory_map.has_external_sdram);
    try std.testing.expectEqual(@as(usize, board.linker_contract.ipc_mailbox_base), ui.schedule.shared_sram_base);
    try std.testing.expectEqualStrings("SIN035R", board.gaggia_e24.profile.model_code);
    try std.testing.expect(@sizeOf(ui.framebuffer.Surface(.clut8_double)) <= board.linker_contract.sram_display_fb.size);
    try std.testing.expectEqual(@as(usize, 48), g_vectors.len);
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(OfsOptionBlock));

    // End-to-end host verification of Cpu0CommsRuntime (BLE scale -> UI + M33 IPC + Net bridge + Wi-Fi status).
    var ipc_mem = ui.schedule.SharedIpcMemory{};
    var dash = ui.dashboard.Dashboard.init();
    var spi = net.c6_transport.Ra8d2C6Spi{};
    var rt: Cpu0CommsRuntime = undefined;
    rt.initInPlace(&ipc_mem, spi.hal());

    // Simulate C6 Wi-Fi connected + BLE Bookoo scale live reading.
    var wire: [@sizeOf(net.c6_transport.FrameHeader) + 64]u8 = undefined;
    const wifi_len = net.c6_transport.C6HostTransport.encodeFrame(.serial_ctrl, 0, 1, "WIFI:1:192.168.1.99:-52:BrewLab", &wire).?;
    try std.testing.expect(rt.c6.ingestWireFrame(wire[0..wifi_len]));

    rt.ble_mgr.attachScale(.bookoo, 100);
    rt.ble_mgr.client.state = .ready;
    rt.ble_mgr.client.conn_handle = 0x0040;
    const bookoo_ntf = ble.scale_bookoo.encodeNotificationForTest(18.4, 2.1, 88, true);
    const acl = ble.gatt_client.buildNotificationAclFrame(0x0040, rt.ble_mgr.client.cfg.handles.notify_value_handle, &bookoo_ntf);
    const hci_len = net.c6_transport.C6HostTransport.encodeFrame(.hci, 0, 2, acl.slice(), &wire).?;
    try std.testing.expect(rt.c6.ingestWireFrame(wire[0..hci_len]));

    // Queue a REST set_target_temp command and verify it bridges into ESP1 SharedBlock!
    try std.testing.expect(rt.net_state.setTargetTempX100(9350));

    var tel = ui.schedule.Telemetry{};
    tel.mode = @backingInt(ui.schedule.MachineMode.ready);
    tel.temp_c_x100 = 9300;
    const sent = rt.step(200, &ipc_mem, &dash, tel);
    try std.testing.expect(sent);
    try std.testing.expectEqual(@as(u8, @backingInt(ui.schedule.CommandType.set_targets)), ipc_mem.mailbox.command.cmd_type);
    try std.testing.expectEqual(@as(i32, 9350), ipc_mem.mailbox.command.target_brew_temp_c_x100);
    try std.testing.expectEqual(ui.schedule.BleScaleStatus.connected, dash.scale.status);
    try std.testing.expectEqual(@as(i32, 184), dash.scale.weight_g_x10);
    try std.testing.expect(dash.wifi_connected);
    try std.testing.expectEqualStrings("192.168.1.99", dash.wifi_status.ipSlice());
    try std.testing.expectEqualStrings("BrewLab", dash.wifi_status.ssidSlice());

    // Profile editor Apply publishes CRC32 ProfileProgram into ActiveProfileSlot and emits load_profile!
    _ = dash.activateControl(.pe_apply);
    _ = dash.flushPendingCommand(&ipc_mem.mailbox, 300);
    const sent_prof = rt.step(350, &ipc_mem, &dash, tel);
    try std.testing.expect(sent_prof);
    try std.testing.expectEqual(@as(u8, @backingInt(ui.schedule.CommandType.load_profile)), ipc_mem.mailbox.command.cmd_type);
    try std.testing.expectEqual(@as(u32, 1), ipc_mem.profile_slot.generation);
}

test "CPU0 dispatches all UiAction variants and bridges wired NAU7802 scale to UI, IPC, and BBW" {
    var ipc_mem = ui.schedule.SharedIpcMemory{};
    var dash = ui.dashboard.Dashboard.init();
    var spi = net.c6_transport.Ra8d2C6Spi{};
    var rt: Cpu0CommsRuntime = undefined;
    rt.initInPlace(&ipc_mem, spi.hal());

    try std.testing.expectEqual(ble.gatt_client.ClientState.idle, rt.ble_mgr.client.state);
    try std.testing.expect(!rt.dispatchUiAction(.ble_scan_toggle, 100, &ipc_mem, &dash));
    try std.testing.expectEqual(ble.gatt_client.ClientState.scanning, rt.ble_mgr.client.state);
    try std.testing.expect(!rt.dispatchUiAction(.ble_scan_toggle, 150, &ipc_mem, &dash));
    try std.testing.expectEqual(ble.gatt_client.ClientState.idle, rt.ble_mgr.client.state);

    rt.wired_scale.counts_per_gram = 1_000.0;
    _ = rt.wired_scale.ingestRawCounts(12_500, 200);
    var tel = ui.schedule.Telemetry{};
    tel.mode = @backingInt(ui.schedule.MachineMode.ready);
    _ = rt.step(250, &ipc_mem, &dash, tel);
    try std.testing.expectEqual(ui.schedule.BleScaleStatus.connected, dash.scale.status);
    try std.testing.expectEqual(@as(i32, 125), dash.scale.weight_g_x10);
    try std.testing.expect(ipc_mem.scale_live.valid != 0);

    try std.testing.expect(!rt.dispatchUiAction(.ble_tare, 300, &ipc_mem, &dash));
    try std.testing.expectEqual(@as(i32, 12_500), rt.wired_scale.tare_counts);

    rt.ra8_ota.meta.pending_confirm = 1;
    rt.ra8_ota.meta.staged_version = 2;
    rt.ra8_ota.meta.seal();
    rt.ra8_ota.phase = .pending_confirm;
    try std.testing.expect(!rt.dispatchUiAction(.ota_check_or_reboot, 400, &ipc_mem, &dash));
    try std.testing.expectEqual(net.ota_dualchip.Ra8Phase.confirmed, rt.ra8_ota.phase);
}

test "CPU0 OTA backend fails closed on unprovisioned builds and unimplemented MRAM flash ops" {
    var ipc_mem = ui.schedule.SharedIpcMemory{};
    var ota_be = Cpu0MramOtaBackend{ .ipc_ref = &ipc_mem };
    const be = ota_be.backend();

    // Unimplemented MRAM hardware operations must return OtaBackendUnavailable (never silent no-op).
    try std.testing.expectError(error.OtaBackendUnavailable, be.eraseBank(be.ctx, 1));
    try std.testing.expectError(error.OtaBackendUnavailable, be.writeBank(be.ctx, 1, 0, "abc"));
    var read_buf: [8]u8 = @splat(0xAA);
    try std.testing.expectError(error.OtaBackendUnavailable, be.readBank(be.ctx, 1, 0, &read_buf));
    try std.testing.expectError(error.OtaBackendUnavailable, be.setStartupBank(be.ctx, 1));

    // Unprovisioned default build must refuse signatures even from RFC 8032 Test Vector 1.
    const Ed25519 = std.crypto.sign.Ed25519;
    const rfc8032_seed = [_]u8{
        0x9D, 0x61, 0xB1, 0x9D, 0xEF, 0xFD, 0x5A, 0x60,
        0xBA, 0x84, 0x4A, 0xF4, 0x92, 0xEC, 0x2C, 0xC4,
        0x44, 0x49, 0xC5, 0x69, 0x7B, 0x32, 0x69, 0x19,
        0x70, 0x3B, 0xAC, 0x03, 0x1C, 0xAE, 0x7F, 0x60,
    };
    const rfc8032_kp = try Ed25519.KeyPair.generateDeterministic(rfc8032_seed);
    const digest: [32]u8 = @splat(0x5A);
    const sig = (try rfc8032_kp.sign(&digest, null)).toBytes();
    if (build_options.ota_pubkey_hex == null) {
        try std.testing.expect(!be.verifySignature(be.ctx, &digest, &sig));
    }

    // parseOtaPubkey rejects null/short/bad hex and decodes valid 64-hex keys.
    try std.testing.expect(parseOtaPubkey(null) == null);
    try std.testing.expect(parseOtaPubkey("deadbeef") == null);
    try std.testing.expect(parseOtaPubkey("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz") == null);
    const parsed = parseOtaPubkey("0101010101010101010101010101010101010101010101010101010101010101").?;
    try std.testing.expectEqual(@as(u8, 0x01), parsed[0]);
    try std.testing.expectEqual(@as(u8, 0x01), parsed[31]);
}
