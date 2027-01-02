//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8D2 CPU0 (Cortex-M85) freestanding boot, 1024x600 GLCDC+DRW UI, BLE GATT scale
//! & Brew-by-Weight manager, and ESP32-C6 Wi-Fi/HTTP/WS/MQTT/SNTP/mDNS/OTA runtime
//! for `ra8-espresso-controller`.
//!
//! Built exclusively on `ra8_hal`, `ra8_mpu`, `ra8_target_model`, `fw_arch_armv8m`,
//! `fw_drv_ext`, `fw_wdt_supervisor`, `ra8_c6proto`, `fw_c6link`, `ra8_ble_host`,
//! `ra8_tcpip`, `fw_ota`, and `ra8_dfu` with ZERO raw `@ptrFromInt` and ZERO SDRAM.

const builtin = @import("builtin");
const std = @import("std");
const build_options = @import("build_options");
const board = @import("board");
const ui = @import("ui");
const ble = @import("ble");
const net = @import("net");
const ra8_hal = @import("ra8_hal");
const ra8_ble_host = @import("ra8_ble_host");
const fw_ota = @import("fw_ota");
const ra8_dfu = @import("ra8_dfu");
pub const cpu0_board = @import("board/cpu0_board.zig");

pub const firmware_version: []const u8 = "0.1.0";

pub const CrashLogHeader = extern struct {
    magic: u32,
    reset_count: u32,
    last_fault_code: u32,
    reserved: u32,
};

/// RA8D2 Option-Setting Memory (`OFS_CFG` @ 0x02C9_F000): OFS0 (IWDT) & OFS1 (HOCO/LVD).
pub const OfsOptionBlock = extern struct {
    ofs0: u32 = 0xFFFF_FFFF,
    ofs1: u32 = 0xFFFF_FFFD,
    bps0: u32 = 0xFFFF_FFFF,
    pbps0: u32 = 0xFFFF_FFFF,
};

pub const is_freestanding = builtin.target.os.tag == .freestanding;

// Compile-time guarantee that the 1024x600 surface fits inside on-chip SRAM_DISPLAY_FB (zero SDRAM).
comptime {
    std.debug.assert(!board.memory_map.has_external_sdram);
    std.debug.assert(@sizeOf(ui.framebuffer.Surface(.clut8_double)) <= board.linker_contract.sram_display_fb.size);
    std.debug.assert(@sizeOf(ui.framebuffer.Surface(.rgb565_single)) <= board.linker_contract.sram_display_fb.size);
    // Keep `ra8_dfu` and `ra8_ble_host.bond_store_mram` wired into the build graph.
    _ = ra8_dfu;
    _ = ra8_ble_host.bond_store_mram;
}

const VectorEntry = ?*const anyopaque;

extern const _stack_top: u8;
extern const _stack_limit: u8;
extern var g_ra8_cpu1_vtor_base: u8;
extern var g_ra8_cpu1_stack_top_addr: u8;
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

/// CPU0 peripheral adapters backed by `ra8_hal` and `fw_drv_ext`.
var g_riic0: cpu0_board.HalI2cBus = .{ .channel = board.pinmux.i2c.scale_channel };
var g_riic1: cpu0_board.HalI2cBus = .{ .channel = board.pinmux.i2c.touch_channel };
var g_glcdc: cpu0_board.GlcdcPanel = .{};
var g_drw: cpu0_board.DrwAccelAdapter = .{};
var g_touch: cpu0_board.Gt911Adapter = .{};
var g_c6_spi: net.c6_transport.Ra8d2C6Spi = .{};
var g_runtime: Cpu0CommsRuntime = undefined;

pub var g_backlight_dimmed: bool = false;
pub var g_glcdc_vsync_irqs: u32 = 0;
pub var g_touch_irqs: u32 = 0;
pub var g_last_touch_pressed: bool = false;
pub var g_last_scale_raw: i32 = 0;

/// Parse an optional 64-char hex Ed25519 verifying key passed via `-Dota-pubkey=<hex>`.
/// Returns `null` when unprovisioned (strict fail-closed).
pub fn parseOtaPubkey(comptime maybe_hex: ?[]const u8) ?[32]u8 {
    const hex = maybe_hex orelse return null;
    if (hex.len != 64) return null;
    var out: [32]u8 = undefined;
    for (&out, 0..) |*byte, i| {
        const hi = std.fmt.charToDigit(hex[i * 2], 16) catch return null;
        const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch return null;
        byte.* = (@as(u8, @intCast(hi)) << 4) | @as(u8, @intCast(lo));
    }
    return out;
}

const configured_ota_pubkey: ?[32]u8 = parseOtaPubkey(build_options.ota_pubkey_hex);

/// Concrete RA8D2 Code-MRAM A/B OTA backend wired to `fw_ota.ra8_mram_bank.MramHalOps`
/// (`ra8_hal.flash` / real `MRMS` `0x4013_C000` + `MACI` `0x4013_E000`).
/// Always fails closed on Ed25519 signature verification unless `-Dota-pubkey=<64-hex>` is provisioned.
pub const Cpu0MramOtaBackend = struct {
    meta: net.ota_dualchip.BankMetadata = .{},
    ipc_ref: *ui.schedule.SharedIpcMemory,
    hal_ops: ?fw_ota.ra8_mram_bank.MramHalOps = if (is_freestanding)
        fw_ota.ra8_mram_bank.MramHalOps.bindHal(ra8_hal)
    else
        null,
    reboot_requested: bool = false,

    fn bankBase(bank: u8) net.ota_dualchip.OtaError!u32 {
        return switch (bank) {
            0 => board.linker_contract.mram_app_slot_a.base,
            1 => board.linker_contract.mram_app_slot_b.base,
            else => error.InvalidArg,
        };
    }

    fn eraseBank(ctx: *anyopaque, bank: u8) net.ota_dualchip.OtaError!void {
        const self: *Cpu0MramOtaBackend = @ptrCast(@alignCast(ctx));
        const ops = self.hal_ops orelse return error.OtaBackendUnavailable;
        const base = try bankBase(bank);
        if (ops.open) |open_fn| {
            if (open_fn(ops.ctx) != 0) return error.StorageError;
        }
        const rc = ops.eraseBlock(ops.ctx, base, fw_ota.ra8_mram_bank.world_ns);
        if (rc != 0) return error.StorageError;
    }

    fn writeBank(ctx: *anyopaque, bank: u8, offset: u32, data: []const u8) net.ota_dualchip.OtaError!void {
        const self: *Cpu0MramOtaBackend = @ptrCast(@alignCast(ctx));
        const ops = self.hal_ops orelse return error.OtaBackendUnavailable;
        if (data.len == 0) return;
        const base = try bankBase(bank);
        const slot_size = board.linker_contract.mram_app_slot_a.size;
        if (@as(u64, offset) + data.len > slot_size) return error.ImageTooLarge;
        const rc = ops.writeBlock(ops.ctx, base + offset, data.ptr, @intCast(data.len), fw_ota.ra8_mram_bank.world_ns);
        if (rc != 0) return error.StorageError;
    }

    fn readBank(ctx: *anyopaque, bank: u8, offset: u32, out: []u8) net.ota_dualchip.OtaError!void {
        const self: *Cpu0MramOtaBackend = @ptrCast(@alignCast(ctx));
        const ops = self.hal_ops orelse return error.OtaBackendUnavailable;
        if (out.len == 0) return;
        const base = try bankBase(bank);
        const slot_size = board.linker_contract.mram_app_slot_a.size;
        if (@as(u64, offset) + out.len > slot_size) return error.InvalidArg;
        const rc = ops.readMem(ops.ctx, base + offset, out.ptr, @intCast(out.len));
        if (rc != 0) return error.StorageError;
    }

    fn setStartupBank(ctx: *anyopaque, bank: u8) net.ota_dualchip.OtaError!void {
        const self: *Cpu0MramOtaBackend = @ptrCast(@alignCast(ctx));
        const ops = self.hal_ops orelse return error.OtaBackendUnavailable;
        if (bank > 1) return error.InvalidArg;
        const rc = ops.setStartupArea(ops.ctx, bank, false);
        if (rc != 0) return error.StorageError;
    }

    fn verifySig(_: *anyopaque, digest: *const [net.ota_dualchip.sha256_len]u8, sig: []const u8) bool {
        const pubkey = configured_ota_pubkey orelse return false;
        return net.ota_dualchip.verifyEd25519(&pubkey, digest, sig);
    }

    fn saveMeta(ctx: *anyopaque, meta: net.ota_dualchip.BankMetadata) net.ota_dualchip.OtaError!void {
        const self: *Cpu0MramOtaBackend = @ptrCast(@alignCast(ctx));
        self.meta = meta;
    }

    fn loadMeta(ctx: *anyopaque) net.ota_dualchip.OtaError!net.ota_dualchip.BankMetadata {
        const self: *Cpu0MramOtaBackend = @ptrCast(@alignCast(ctx));
        return self.meta;
    }

    fn requestReboot(ctx: *anyopaque) void {
        const self: *Cpu0MramOtaBackend = @ptrCast(@alignCast(ctx));
        self.reboot_requested = true;
        if (self.hal_ops) |ops| {
            if (ops.systemReset) |rst_fn| rst_fn(ops.ctx);
        }
    }

    fn isSafeToReboot(ctx: *anyopaque) bool {
        const self: *Cpu0MramOtaBackend = @ptrCast(@alignCast(ctx));
        const snap = ui.schedule.readTelemetryStable(&self.ipc_ref.mailbox, 2) orelse return false;
        return ui.schedule.MachineMode.fromRaw(snap.mode) == .standby and snap.relay_closed == 0;
    }

    pub fn backend(self: *Cpu0MramOtaBackend) net.ota_dualchip.MramBankBackend {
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
    ble_bonds: ra8_ble_host.bond_store.BondStore = .{},
    wired_scale: cpu0_board.Nau7802Adapter = .{},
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
        self.ble_bonds = .{};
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

        var hci_buf: [260]u8 = undefined;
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

        if (self.c6.rxAvailable(net.c6_transport.SocketId.http) > 0) {
            _ = self.web.serveOne(self.c6.streamFor(net.c6_transport.SocketId.http)) catch {};
        }
        if (self.c6.wifi.mode == .connected and (now_ms -% self.last_ws_ms) >= 50) {
            self.last_ws_ms = now_ms;
            _ = self.web.pushTelemetryWs(self.c6.streamFor(net.c6_transport.SocketId.http), now_ms) catch {};
        }
        if (self.c6.rxAvailable(net.c6_transport.SocketId.mqtt) > 0) {
            var msg = net.mqtt_ha.MqttClient.ReceivedMessage{};
            if (self.mqtt.pollAndAnnounceOnline(now_ms, &msg) catch false) {
                _ = self.mqtt.handleIncoming(msg.topic(), msg.payload(), &self.net_state);
            }
        }
        if (self.mqtt.client.state == .connected and (now_ms -% self.last_mqtt_pub_ms) >= 1_000) {
            self.last_mqtt_pub_ms = now_ms;
            _ = self.mqtt.publishState(&self.net_state, now_ms) catch {};
        }
        if (self.c6.rxAvailable(net.c6_transport.SocketId.sntp_udp) >= net.ntp_rtc.sntp_packet_len) {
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
        if (self.c6.rxAvailable(net.c6_transport.SocketId.mdns_udp) > 0) {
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
                .ble_scan => {
                    _ = self.ble_mgr.client.startScan();
                },
            }
        }

        dash.updateWifiStatus(self.buildUiWifiStatus());
        dash.updateOtaStatus(self.buildUiOtaStatus());
        return sent_ipc;
    }
};

fn sendKeepaliveHeartbeat(now_ms: u32) void {
    const hb = if (now_ms == 0) @as(u32, 1) else now_ms;
    var cmd = g_ipc_mem.mailbox.command;
    cmd.m85_heartbeat_ms = hb;
    cpu0_board.dmb();
    ui.schedule.writeCommandSeqlock(&g_ipc_mem.mailbox, cmd);
    cpu0_board.dmb();
}

fn updateBacklight(standby: bool, active_pct: u8) void {
    const target_pct: u8 = if (standby) 0 else active_pct;
    if (g_glcdc.backlight_pct != target_pct) {
        g_glcdc.setBacklightPct(target_pct);
    }
    g_backlight_dimmed = target_pct == 0;
}

fn pollRotary(now_ms: u32) bool {
    const r = cpu0_board.readRotaryPins();
    var sent_ipc = false;
    const delta = g_rotary.sampleQuadrature(r.a, r.b);
    if (delta != 0) {
        const act = g_dashboard.handleInput(.{ .rotary = .{ .rotate = delta } });
        if (g_runtime.dispatchUiAction(act, now_ms, &g_ipc_mem, &g_dashboard)) {
            sent_ipc = true;
        }
    }
    if (g_rotary.sampleButton(r.pressed, now_ms)) |ev| {
        const act = g_dashboard.handleInput(.{ .rotary = ev });
        if (g_runtime.dispatchUiAction(act, now_ms, &g_ipc_mem, &g_dashboard)) {
            sent_ipc = true;
        }
    }
    return sent_ipc;
}

fn pollTouch(now_ms: u32) bool {
    const tp_int_low = cpu0_board.readTouchIntLow();
    var sent_ipc = false;
    if (g_touch.poll(tp_int_low, now_ms)) |ev| {
        const act = g_dashboard.handleInput(.{ .touch = ev });
        if (g_runtime.dispatchUiAction(act, now_ms, &g_ipc_mem, &g_dashboard)) {
            sent_ipc = true;
        }
    }
    g_last_touch_pressed = g_touch.pressed;
    return sent_ipc;
}

fn pollNau7802Scale(now_ms: u32) void {
    const drdy_high = cpu0_board.readScaleDrdyHigh();
    if (g_runtime.wired_scale.poll(drdy_high, now_ms)) |_| {
        g_last_scale_raw = g_runtime.wired_scale.last_raw_counts;
    }
}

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
        cpu0_board.enableFpu();
        cpu0_board.setMspLim(@intFromPtr(&_stack_limit));
        cpu0_board.setVtor(@intFromPtr(&g_vectors));

        var itcm_ptr: [*]volatile u32 = @ptrCast(&g_ra8_itcm_start);
        const itcm_end: [*]volatile u32 = @ptrCast(&g_ra8_itcm_end);
        var itcm_load: [*]const u32 = @ptrCast(&g_ra8_itcm_load);
        while (@intFromPtr(itcm_ptr) < @intFromPtr(itcm_end)) : ({
            itcm_ptr += 1;
            itcm_load += 1;
        }) {
            itcm_ptr[0] = itcm_load[0];
        }

        var data_dst: [*]volatile u32 = @ptrCast(&g_ra8_cpu0_data_start);
        const data_end: [*]volatile u32 = @ptrCast(&g_ra8_cpu0_data_end);
        var data_src: [*]const u32 = @ptrCast(&g_ra8_cpu0_data_load);
        while (@intFromPtr(data_dst) < @intFromPtr(data_end)) : ({
            data_dst += 1;
            data_src += 1;
        }) {
            data_dst[0] = data_src[0];
        }

        var bss_ptr: [*]volatile u32 = @ptrCast(&g_ra8_cpu0_bss_start);
        const bss_end: [*]volatile u32 = @ptrCast(&g_ra8_cpu0_bss_end);
        while (@intFromPtr(bss_ptr) < @intFromPtr(bss_end)) : (bss_ptr += 1) {
            bss_ptr[0] = 0;
        }

        // Configure MPU (Non-Cacheable SRAM_IPC), PLL1 clocks, MSTP, verified pinmux, and release CPU1 via `ra8_hal.dual_core`.
        cpu0_board.configureMpuIpcNonCacheable();
        cpu0_board.initClocksMstpAndPinmux();
        _ = cpu0_board.releaseCpu1(@ptrCast(&g_ra8_cpu1_vtor_base), @ptrCast(&g_ra8_cpu1_stack_top_addr));

        const crashlog: *volatile CrashLogHeader = &g_crashlog;
        if (crashlog.magic != 0xE590_C0DE) {
            crashlog.magic = 0xE590_C0DE;
            crashlog.reset_count = 1;
            crashlog.last_fault_code = 0;
            crashlog.reserved = 0;
        } else {
            crashlog.reset_count +%= 1;
        }

        // Initialize RIIC0/1, GT911 touch, NAU7802 scale, ESP32-C6 SPI, BLE, networking, GLCDC+DRW, and dashboard.
        g_riic0 = cpu0_board.HalI2cBus.init(board.pinmux.i2c.scale_channel, board.pinmux.i2c.scale_speed_hz);
        g_riic1 = cpu0_board.HalI2cBus.init(board.pinmux.i2c.touch_channel, board.pinmux.i2c.touch_speed_hz);
        g_touch.attach(g_riic1.bus());
        g_c6_spi.initHardware();
        g_runtime.initInPlace(&g_ipc_mem, g_c6_spi.hal());
        _ = g_runtime.wired_scale.attach(g_riic0.bus());

        g_display_surface.initInPlace();
        g_drw.init(&g_display_surface);
        g_glcdc.init(
            ui.framebuffer.er_tft070_6_timing,
            @intFromPtr(&g_display_surface.storage.buffers[0]),
            &g_display_surface.storage.clut,
        );
        g_dashboard = ui.dashboard.Dashboard.init();
        g_dashboard.render(.clut8_double, &g_display_surface, g_drw.accel());
        _ = g_display_surface.commitOnVsync();
        g_glcdc.swapFramebuffer(@intFromPtr(&g_display_surface.storage.buffers[g_display_surface.storage.front_idx]));

        cpu0_board.initSysTick();
        asm volatile ("cpsie i" ::: .{ .memory = true });
        sendKeepaliveHeartbeat(1);

        var last_frame_ms: u32 = 0;
        var last_hb_ms: u32 = 0;
        while (true) {
            const now_ms: u32 = @as(*const volatile u32, &g_cpu0_ms).*;
            const rot_sent = pollRotary(now_ms);
            const touch_sent = pollTouch(now_ms);
            if (rot_sent or touch_sent) {
                last_hb_ms = now_ms;
                cpu0_board.dmb();
            }

            if ((now_ms -% last_frame_ms) >= 50) {
                last_frame_ms = now_ms;
                cpu0_board.dmb();
                const snap = ui.schedule.readTelemetryStable(&g_ipc_mem.mailbox, 2);
                if (snap) |s| {
                    const in_standby = ui.schedule.MachineMode.fromRaw(s.mode) == .standby;
                    updateBacklight(in_standby, g_dashboard.backlightLevelPct());
                }
                pollNau7802Scale(now_ms);

                const ui_sent = g_dashboard.flushPendingCommand(&g_ipc_mem.mailbox, if (now_ms == 0) 1 else now_ms);
                const comms_sent = g_runtime.step(now_ms, &g_ipc_mem, &g_dashboard, snap);
                if (ui_sent or comms_sent) {
                    last_hb_ms = now_ms;
                    cpu0_board.dmb();
                } else if ((now_ms -% last_hb_ms) >= 200) {
                    last_hb_ms = now_ms;
                    sendKeepaliveHeartbeat(now_ms);
                }
                cpu0_board.refreshWdt0();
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
    vecs[16] = @ptrCast(&glcdcVsyncIrqHandler);
    vecs[17] = @ptrCast(&touchIntIrqHandler);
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

test "CPU0 links BLE + Net + ra8_c6proto transport + IPC bridge + ProfileProgram upload cleanly" {
    try std.testing.expect(!board.memory_map.has_external_sdram);
    try std.testing.expectEqual(@as(usize, board.linker_contract.ipc_mailbox_base), ui.schedule.shared_sram_base);
    try std.testing.expectEqualStrings("SIN035R", board.gaggia_e24.profile.model_code);
    try std.testing.expect(@sizeOf(ui.framebuffer.Surface(.clut8_double)) <= board.linker_contract.sram_display_fb.size);
    try std.testing.expectEqual(@as(usize, 48), g_vectors.len);
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(OfsOptionBlock));

    var ipc_mem = ui.schedule.SharedIpcMemory{};
    var dash = ui.dashboard.Dashboard.init();
    var spi = net.c6_transport.Ra8d2C6Spi{};
    var rt: Cpu0CommsRuntime = undefined;
    rt.initInPlace(&ipc_mem, spi.hal());

    // Inject Wi-Fi connected event + REST target change over canonical ESP-Hosted-MCU SPI framing.
    var wire: [128]u8 = undefined;
    const wlen = net.c6_transport.C6HostTransport.encodeFrame(
        .serial_ctrl,
        0,
        1,
        "WIFI:1:192.168.1.99:-52:BrewLab",
        &wire,
    ).?;
    try std.testing.expect(rt.c6.ingestWireFrame(wire[0..wlen]));

    // Connect a Bookoo BLE scale and stream 18.4 g weight.
    rt.ble_mgr.attachScale(.bookoo, 100);
    _ = rt.ble_mgr.client.startScan();
    _ = rt.ble_mgr.client.onScanResult(.{ 1, 2, 3, 4, 5, 6 }, ble.scale_bookoo.service_uuid16, ble.scale_bookoo.service_uuid16);
    _ = rt.ble_mgr.client.onConnectionComplete(0x0040, 8);
    _ = rt.ble_mgr.client.onConnectionUpdateComplete(0x0040, 8);
    rt.ble_mgr.client.state = .ready;
    _ = rt.ble_mgr.adapter.ingestNotification(&.{ 0x03, 0x0B, 0x00, 0x00, 0x00, 0x00, 0x2B, 0x00, 0x07, 0x30, 0x00, 0x00, 0x00, 0x55, 0x00, 0x00, 0x00, 0x00, 0x00, 0x62 }, 150);

    try std.testing.expect(rt.net_state.setTargetTempX100(9350));
    var tel = ui.schedule.Telemetry{};
    tel.mode = @backingInt(ui.schedule.MachineMode.ready);
    const sent = rt.step(200, &ipc_mem, &dash, tel);
    try std.testing.expect(sent);
    try std.testing.expectEqual(@as(u8, @backingInt(ui.schedule.CommandType.set_targets)), ipc_mem.mailbox.command.cmd_type);
    try std.testing.expectEqual(@as(i32, 9350), ipc_mem.mailbox.command.target_brew_temp_c_x100);
    try std.testing.expectEqual(ui.schedule.BleScaleStatus.connected, dash.scale.status);
    try std.testing.expectEqual(@as(i32, 184), dash.scale.weight_g_x10);
    try std.testing.expect(dash.wifi_connected);
    try std.testing.expectEqualStrings("192.168.1.99", dash.wifi_status.ipSlice());
    try std.testing.expectEqualStrings("BrewLab", dash.wifi_status.ssidSlice());

    // Profile editor Apply publishes CRC32 ProfileProgram into ActiveProfileSlot and emits load_profile.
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

test "CPU0 OTA backend wires fw_ota.ra8_mram_bank and fails closed on unprovisioned Ed25519 builds" {
    var ipc_mem = ui.schedule.SharedIpcMemory{};
    var ota_be = Cpu0MramOtaBackend{ .ipc_ref = &ipc_mem };
    const be = ota_be.backend();

    // On host without injected HAL ops, flash ops cleanly return OtaBackendUnavailable.
    try std.testing.expectError(error.OtaBackendUnavailable, be.eraseBank(be.ctx, 1));
    try std.testing.expectError(error.OtaBackendUnavailable, be.writeBank(be.ctx, 1, 0, "abc"));
    var read_buf: [8]u8 = @splat(0xAA);
    try std.testing.expectError(error.OtaBackendUnavailable, be.readBank(be.ctx, 1, 0, &read_buf));
    try std.testing.expectError(error.OtaBackendUnavailable, be.setStartupBank(be.ctx, 1));

    // With fw_ota.ra8_mram_bank MramHalOps bound, erase/write/read/swap execute end-to-end.
    const MockMram = struct {
        buf: [64]u8 = @splat(0xFF),
        startup_bank: u8 = 0,
        fn erase(ctx: ?*anyopaque, _: u32, _: u8) u16 {
            const m: *@This() = @ptrCast(@alignCast(ctx.?));
            @memset(&m.buf, 0xFF);
            return 0;
        }
        fn write(ctx: ?*anyopaque, addr: u32, src: [*]const u8, len: u32, _: u8) u16 {
            const m: *@This() = @ptrCast(@alignCast(ctx.?));
            const off = addr - board.linker_contract.mram_app_slot_b.base;
            @memcpy(m.buf[off..][0..len], src[0..len]);
            return 0;
        }
        fn read(ctx: ?*anyopaque, addr: u32, dst: [*]u8, len: u32) u16 {
            const m: *@This() = @ptrCast(@alignCast(ctx.?));
            const off = addr - board.linker_contract.mram_app_slot_b.base;
            @memcpy(dst[0..len], m.buf[off..][0..len]);
            return 0;
        }
        fn swap(ctx: ?*anyopaque, target: u8, _: bool) u16 {
            const m: *@This() = @ptrCast(@alignCast(ctx.?));
            m.startup_bank = target;
            return 0;
        }
        fn wdtArm(_: ?*anyopaque, _: u32) u16 {
            return 0;
        }
        fn wdtRefresh(_: ?*anyopaque) u16 {
            return 0;
        }
    };
    var mm = MockMram{};
    ota_be.hal_ops = .{
        .ctx = @ptrCast(&mm),
        .eraseBlock = &MockMram.erase,
        .writeBlock = &MockMram.write,
        .readMem = &MockMram.read,
        .setStartupArea = &MockMram.swap,
        .wdtArm = &MockMram.wdtArm,
        .wdtRefresh = &MockMram.wdtRefresh,
    };
    try be.eraseBank(be.ctx, 1);
    try be.writeBank(be.ctx, 1, 0, "ESPRESSO");
    try be.readBank(be.ctx, 1, 0, &read_buf);
    try std.testing.expectEqualStrings("ESPRESSO", &read_buf);
    try be.setStartupBank(be.ctx, 1);
    try std.testing.expectEqual(@as(u8, 1), mm.startup_bank);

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

    try std.testing.expect(parseOtaPubkey(null) == null);
    try std.testing.expect(parseOtaPubkey("deadbeef") == null);
    try std.testing.expect(parseOtaPubkey("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz") == null);
    const parsed = parseOtaPubkey("0101010101010101010101010101010101010101010101010101010101010101").?;
    try std.testing.expectEqual(@as(u8, 0x01), parsed[0]);
    try std.testing.expectEqual(@as(u8, 0x01), parsed[31]);
}
