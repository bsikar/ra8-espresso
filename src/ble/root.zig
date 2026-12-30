//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8D2 Cortex-M85 BLE GATT Client & Brew-by-Weight (BBW) scale subsystem (`RA8FW-2087`).
//! Zero heap, deterministic, modular across Bookoo / Decent / Acaia scales with
//! unconditional null-safe fallback when no scale is connected or disconnects mid-shot.

const std = @import("std");

pub const gatt_client = @import("gatt_client.zig");
pub const scale_adapter = @import("scale_adapter.zig");
pub const scale_bookoo = @import("scale_bookoo.zig");
pub const scale_decent = @import("scale_decent.zig");
pub const scale_acaia = @import("scale_acaia.zig");
pub const bbw_controller = @import("bbw_controller.zig");

/// Integrated zero-heap BLE scale + predictive BBW manager.
pub const EspressoBleScaleManager = struct {
    client: gatt_client.GattClient = .{},
    adapter: scale_adapter.ScaleAdapter = .{},
    bbw: bbw_controller.BbwController = .{},
    auto_tares_sent: u32 = 0,
    heartbeats_sent: u32 = 0,
    handshakes_sent: u32 = 0,

    pub fn init(client_cfg: gatt_client.ClientConfig, bbw_cfg: bbw_controller.BbwConfig) EspressoBleScaleManager {
        return .{
            .client = gatt_client.GattClient.init(client_cfg),
            .bbw = bbw_controller.BbwController.init(bbw_cfg),
        };
    }

    pub fn attachScale(self: *EspressoBleScaleManager, kind: scale_adapter.ScaleKind, now_ms: u32) void {
        self.adapter.attach(kind, now_ms);
        self.flushHandshake();
    }

    pub fn onBleDisconnect(self: *EspressoBleScaleManager, now_ms: u32) void {
        self.client.onDisconnect(now_ms);
        self.adapter.detach();
    }

    /// Synchronize BBW target yield and optional timed fallback from the active UI/plant profile.
    pub fn syncFromProfile(self: *EspressoBleScaleManager, target_yield_g_x10: u16, fallback_time_s: u16) void {
        self.bbw.syncProfileTarget(target_yield_g_x10, fallback_time_s);
    }

    /// Feed settled post-shot cup weight into the adaptive drip-offset estimator.
    pub fn recordSettledShotWeight(self: *EspressoBleScaleManager, actual_final_g: f32) f32 {
        return self.bbw.updateDripOffset(actual_final_g);
    }

    fn flushHandshake(self: *EspressoBleScaleManager) void {
        if (!self.client.isReady() or !self.adapter.connected) return;
        var hs_buf: [24]u8 = undefined;
        while (self.adapter.pollHandshake(&hs_buf)) |cmd| {
            if (self.client.writeCharacteristic(self.client.cfg.handles.command_write_handle, cmd, true)) {
                self.handshakes_sent +%= 1;
            } else {
                break;
            }
        }
    }

    /// Start a shot: sends reliable auto-tare (ATT Write Request) over GATT if scale is ready,
    /// otherwise arms no-scale fallback.
    pub fn onShotStart(self: *EspressoBleScaleManager, now_ms: u32) bool {
        const scale_ready = self.client.isReady() and self.adapter.connected;
        var tare_sent = false;
        if (scale_ready) {
            self.flushHandshake();
            var buf: [16]u8 = undefined;
            if (self.adapter.encodeAutoTare(&buf)) |cmd| {
                if (self.client.writeCharacteristic(self.client.cfg.handles.command_write_handle, cmd, true)) {
                    self.auto_tares_sent +%= 1;
                    tare_sent = true;
                }
            }
        }
        self.bbw.startShot(now_ms, scale_ready);
        return tare_sent;
    }

    /// Ingest one raw HCI ACL frame from ESP32-C6 SPI HCI.
    pub fn onHciAclRx(self: *EspressoBleScaleManager, acl_frame: []const u8, now_ms: u32) ?scale_adapter.ScaleReading {
        const ev = self.client.onAclRx(acl_frame) orelse return null;
        return self.adapter.ingestNotification(ev.slice(), now_ms);
    }

    /// Periodic control tick (e.g. 20-100 Hz): services auto-reconnect, Acaia handshake/heartbeat, and BBW stop.
    pub fn tick(self: *EspressoBleScaleManager, now_ms: u32) bbw_controller.BbwStepResult {
        _ = self.client.tickReconnect(now_ms);

        if (self.client.isReady() and self.adapter.connected) {
            self.flushHandshake();
            var hb_buf: [16]u8 = undefined;
            if (self.adapter.pollHeartbeat(now_ms, &hb_buf)) |hb_cmd| {
                if (self.client.writeCharacteristic(self.client.cfg.handles.command_write_handle, hb_cmd, false)) {
                    self.heartbeats_sent +%= 1;
                }
            }
        }

        const reading = if (self.client.isReady()) self.adapter.currentReading(now_ms) else null;
        return self.bbw.step(now_ms, reading);
    }
};

test {
    _ = gatt_client;
    _ = scale_adapter;
    _ = scale_bookoo;
    _ = scale_decent;
    _ = scale_acaia;
    _ = bbw_controller;
}
