//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Deterministic E2E verification suite for RA8FW-2087 (BLE GATT Client, Bookoo/Decent/Acaia
//! scale adapters, predictive BBW stop within +-0.5 g across >=10 consecutive cycles per
//! adapter, and mid-shot scale power-off / no-scale fallback recovery).

const std = @import("std");
const ble = @import("ble");

const gatt = ble.gatt_client;
const adapter = ble.scale_adapter;
const bookoo = ble.scale_bookoo;
const decent = ble.scale_decent;
const acaia = ble.scale_acaia;
const bbw_mod = ble.bbw_controller;

fn connectMockScale(mgr: *ble.EspressoBleScaleManager, kind: adapter.ScaleKind, now_ms: u32) !void {
    try std.testing.expect(mgr.client.startScan());
    _ = mgr.client.popTx();
    const mac = [6]u8{ 0xDE, 0xCA, 0xFB, 0xAD, 0x00, @backingInt(kind) };
    try std.testing.expect(mgr.client.onScanResult(mac, kind.serviceUuid16(), kind.serviceUuid16()));
    _ = mgr.client.popTx();
    // Connect at 10.0 ms interval (8 * 1.25 ms, strictly inside 7.5..15.0 ms).
    try std.testing.expect(mgr.client.onConnectionComplete(0x0042, 8));
    _ = mgr.client.popTx();
    try std.testing.expect(mgr.client.onAttWriteResponse(0x0042));
    try std.testing.expect(mgr.client.isReady());
    mgr.attachScale(kind, now_ms);
}

fn encodeVendorWeight(kind: adapter.ScaleKind, weight_g: f32, flow_g_per_s: f32, now_ms: u32, out: *[24]u8) []const u8 {
    switch (kind) {
        .bookoo => {
            const f = bookoo.encodeNotificationForTest(weight_g, flow_g_per_s, 95, true);
            @memcpy(out[0..f.len], &f);
            return out[0..f.len];
        },
        .decent => {
            const f = decent.encodeNotificationForTest(weight_g, false, now_ms);
            @memcpy(out[0..f.len], &f);
            return out[0..f.len];
        },
        .acaia => {
            const f = acaia.encodeNotificationForTest(weight_g, false);
            @memcpy(out[0..f.len], &f);
            return out[0..f.len];
        },
    }
}

/// Run 12 consecutive auto-tare + predictive-stop shots on a given scale adapter
/// against a realistic cup-fill + hydraulic-lag + residual-drip physical model.
fn runConsecutiveBbwCycles(kind: adapter.ScaleKind) !void {
    const hydraulic_lag_s: f32 = 0.45;
    const residual_drip_g: f32 = 0.60;

    var mgr = ble.EspressoBleScaleManager.init(.{}, .{
        .target_weight_g = 36.0,
        .hydraulic_lag_s = hydraulic_lag_s,
        .residual_drip_g = residual_drip_g,
        .min_weight_guard_g = 5.0,
        .min_shot_time_ms = 4_000,
    });

    var now_ms: u32 = 1_000;
    try connectMockScale(&mgr, kind, now_ms);

    const targets = [_]f32{ 36.0, 38.0, 34.0, 40.0, 36.0, 32.0, 42.0, 36.5, 35.0, 39.0, 37.0, 36.0 };
    const flows = [_]f32{ 1.8, 2.2, 1.5, 2.5, 2.0, 1.6, 2.6, 1.9, 2.1, 2.3, 1.7, 2.0 };

    for (targets, flows, 0..) |target_g, steady_flow, cycle_idx| {
        mgr.bbw.cfg.target_weight_g = target_g;
        const tare_sent = mgr.onShotStart(now_ms);
        try std.testing.expect(tare_sent);
        // Drain GATT auto-tare write command from TX ring.
        const tare_hci = mgr.client.popTx() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u8, @backingInt(gatt.HciPacketType.acl_data)), tare_hci.data[0]);

        var cup_weight_g: f32 = 0.0;
        var stop_weight_g: f32 = 0.0;
        var stopped = false;

        // 10 Hz notification loop (dt = 100 ms), pre-infusion ramp 0..4 s then steady flow.
        var step: u32 = 0;
        while (step < 400) : (step += 1) {
            now_ms += 100;
            const elapsed_s = @as(f32, @floatFromInt(step + 1)) * 0.1;
            const inst_flow: f32 = if (elapsed_s < 2.0) 0.0 else if (elapsed_s < 4.0) steady_flow * 0.5 else steady_flow;
            cup_weight_g += inst_flow * 0.1;

            var payload_buf: [24]u8 = undefined;
            const payload = encodeVendorWeight(kind, cup_weight_g, inst_flow, now_ms, &payload_buf);
            const acl = gatt.buildNotificationAclFrame(0x0042, mgr.client.cfg.handles.notify_value_handle, payload);
            _ = mgr.onHciAclRx(acl.slice(), now_ms) orelse return error.TestUnexpectedResult;

            const dec = mgr.tick(now_ms);
            // Drain any Acaia heartbeat TX frames so ring never fills.
            while (mgr.client.popTx() != null) {}

            if (dec.should_stop) {
                try std.testing.expectEqual(bbw_mod.StopReason.bbw_predictive_target, dec.reason);
                try std.testing.expect(!dec.fallback_active);
                stop_weight_g = cup_weight_g;
                stopped = true;
                break;
            }
        }

        try std.testing.expect(stopped);
        // After pump cutoff, hydraulic lag + residual drip lands in the cup.
        const final_cup_weight_g = stop_weight_g + (steady_flow * hydraulic_lag_s + residual_drip_g);
        const err_g = @abs(final_cup_weight_g - target_g);
        if (err_g > 0.5) {
            std.debug.print("cycle {d} ({s}): target={d:.2}g final={d:.2}g err={d:.2}g\n", .{
                cycle_idx,
                @tagName(kind),
                target_g,
                final_cup_weight_g,
                err_g,
            });
            return error.TestExpectedApproxEqAbs;
        }
        now_ms += 2_000;
    }

    try std.testing.expectEqual(@as(u32, targets.len), mgr.auto_tares_sent);
    if (kind == .acaia) {
        try std.testing.expect(mgr.heartbeats_sent >= 10);
    }
}

test "BLE BBW E2E: Bookoo Themis Mini passes 12 consecutive auto-tare + predictive-stop cycles within +-0.5 g" {
    try runConsecutiveBbwCycles(.bookoo);
}

test "BLE BBW E2E: Decent Scale v1/v1.3 passes 12 consecutive auto-tare + predictive-stop cycles within +-0.5 g" {
    try runConsecutiveBbwCycles(.decent);
}

test "BLE BBW E2E: Acaia Lunar/Pearl passes 12 consecutive auto-tare + predictive-stop cycles within +-0.5 g" {
    try runConsecutiveBbwCycles(.acaia);
}

test "BLE BBW E2E: Mid-shot scale power-off triggers zero-crash fallback and auto-reconnects cleanly" {
    var mgr = ble.EspressoBleScaleManager.init(.{}, .{
        .target_weight_g = 36.0,
        .fallback_shot_time_ms = 25_000,
    });
    var now_ms: u32 = 1_000;
    try connectMockScale(&mgr, .bookoo, now_ms);

    try std.testing.expect(mgr.onShotStart(now_ms));
    while (mgr.client.popTx() != null) {}

    // Pull smoothly up to 18 g (~10 s).
    var step: u32 = 0;
    var w: f32 = 0.0;
    while (step < 100) : (step += 1) {
        now_ms += 100;
        w += 0.18;
        var pbuf: [24]u8 = undefined;
        const p = encodeVendorWeight(.bookoo, w, 1.8, now_ms, &pbuf);
        const acl = gatt.buildNotificationAclFrame(0x0042, mgr.client.cfg.handles.notify_value_handle, p);
        _ = mgr.onHciAclRx(acl.slice(), now_ms);
        const d = mgr.tick(now_ms);
        try std.testing.expect(!d.should_stop);
        try std.testing.expect(!d.fallback_active);
    }

    // Scale suddenly powers off mid-shot!
    mgr.onBleDisconnect(now_ms);
    try std.testing.expectEqual(gatt.ClientState.reconnecting, mgr.client.state);
    try std.testing.expect(!mgr.adapter.connected);

    // Shot continues cleanly in fallback mode and terminates deterministically at 25 s.
    var fell_back = false;
    var stopped_fallback = false;
    while (step < 260) : (step += 1) {
        now_ms += 100;
        const d = mgr.tick(now_ms);
        while (mgr.client.popTx() != null) {}
        if (d.fallback_active) fell_back = true;
        if (d.should_stop) {
            try std.testing.expectEqual(bbw_mod.StopReason.fallback_timed, d.reason);
            stopped_fallback = true;
            break;
        }
    }
    try std.testing.expect(fell_back);
    try std.testing.expect(stopped_fallback);
    // Reconnect attempt was automatically issued via HCI!
    try std.testing.expectEqual(gatt.ClientState.connecting, mgr.client.state);
}

test "BLE BBW E2E: Unconditional no-scale operation works without pairing any BLE device" {
    var mgr = ble.EspressoBleScaleManager.init(.{}, .{
        .target_weight_g = 36.0,
        .fallback_shot_time_ms = 20_000,
    });
    try std.testing.expect(!mgr.onShotStart(500));
    const mid = mgr.tick(10_500);
    try std.testing.expect(!mid.should_stop);
    try std.testing.expect(mid.fallback_active);

    const end = mgr.tick(20_500);
    try std.testing.expect(end.should_stop);
    try std.testing.expectEqual(bbw_mod.StopReason.fallback_timed, end.reason);
    try std.testing.expect(end.fallback_active);
}
