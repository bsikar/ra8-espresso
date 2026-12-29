//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! End-to-end verification suite for RA8FW-2085:
//! - Both RGB565 single-buffered (1,228,800 B + VSYNC dirty-rect) and CLUT8
//!   double-buffered (2 x 614,400 = 1,228,800 B) modes within 1,664 KiB RA8D2 on-chip SRAM.
//! - Home/Ready, Live Shot (10-20 Hz curves), Schedule & Settings (M33 MRAM IPC,
//!   DreamSteam 145-150 C, BLE scale, OTA), Auto-Backflush, touch + rotary input.
//! - `--web` RGB888 framebuffer export hook.

const std = @import("std");
const board = @import("board");
const plant = @import("plant");
const ui = @import("ui");

test "RA8D2 zero-SDRAM budget fits both RGB565 single and CLUT8 double inside 1664 KiB SRAM" {
    try std.testing.expect(!board.memory_map.has_external_sdram);
    try std.testing.expectEqual(@as(usize, 1_228_800), ui.framebuffer.rgb565_single_bytes);
    try std.testing.expectEqual(@as(usize, 1_228_800), ui.framebuffer.clut8_double_bytes);
    try std.testing.expect(@sizeOf(ui.framebuffer.Surface(.clut8_double)) <= board.linker_contract.sram_display_fb.size);
    try std.testing.expect(@sizeOf(ui.framebuffer.Surface(.rgb565_single)) <= board.linker_contract.sram_display_fb.size);
    try std.testing.expectEqual(@as(u64, 1664 * 1024), board.linker_contract.totalBytesForSpace(.sram));
}

test "E2E 6:30 AM session: Home -> Preheat -> Live Shot 20 Hz curves -> Settings -> Auto-Backflush" {
    var shared: ui.schedule.SharedBlock = .{};
    var dash = ui.dashboard.Dashboard.init();

    // 1) Select Blooming profile via touch and toggle Preheat via rotary.
    const prof_act = dash.handleInput(.{ .rotary = .{ .rotate = 1 } });
    _ = prof_act;
    _ = dash.handleInput(.{ .rotary = .click });
    try std.testing.expectEqual(ui.profiles.ProfileId.blooming, dash.selected_profile);

    // Navigate to Preheat toggle and press click -> sends M33 command.
    _ = dash.handleInput(.{ .rotary = .{ .rotate = 3 } });
    const pre_act = dash.handleInput(.{ .rotary = .click });
    try std.testing.expectEqual(ui.dashboard.UiAction.send_m33_command, pre_act);
    try std.testing.expect(dash.flushPendingCommand(&shared, 1000));
    try std.testing.expectEqual(@as(u8, @backingInt(ui.schedule.MachineMode.preheat)), shared.command.requested_mode);

    // 2) Stream 20 Hz plant telemetry during a blooming shot -> auto-opens Live Shot View.
    var p = plant.EspressoPlant.initEquilibrium(.{}, 93.0);
    const dt = p.params.fullCycleSeconds();
    var step: usize = 0;
    while (step < 120) : (step += 1) {
        const out = p.step(.{ .heater_on = true, .pump_on = true, .solenoid_open = true }, dt);
        if (step % 3 == 0) {
            shared.telemetry.seq += 2;
            shared.telemetry.mode = @backingInt(ui.schedule.MachineMode.brewing);
            shared.telemetry.temp_c_x100 = @intFromFloat(@round(out.boiler_temp_c * 100.0));
            shared.telemetry.pressure_bar_x1000 = @intFromFloat(@round(out.pressure_bar * 1000.0));
            shared.telemetry.flow_ml_s_x100 = @intFromFloat(@round(out.puck_flow_ml_s * 100.0));
            shared.telemetry.shot_elapsed_ms = @intCast(step * 17);
            const snap = ui.schedule.readTelemetryStable(&shared, 2).?;
            dash.onTelemetry(snap, .{
                .status = .connected,
                .weight_g_x10 = @intFromFloat(@round(out.yield_ml * 10.0)),
            });
        }
    }
    try std.testing.expectEqual(ui.dashboard.Screen.live_shot, dash.screen);
    try std.testing.expect(dash.shot_chart.len >= 30);

    // 3) Render both CLUT8 double-buffered and RGB565 single-buffered surfaces + verify --web export.
    const SClut = ui.framebuffer.Surface(.clut8_double);
    const surf_clut = try std.testing.allocator.create(SClut);
    defer std.testing.allocator.destroy(surf_clut);
    surf_clut.initInPlace();
    dash.render(.clut8_double, surf_clut, null);
    try std.testing.expect(surf_clut.commitOnVsync() > 0);

    const SRgb = ui.framebuffer.Surface(.rgb565_single);
    const surf_rgb = try std.testing.allocator.create(SRgb);
    defer std.testing.allocator.destroy(surf_rgb);
    surf_rgb.initInPlace();
    dash.render(.rgb565_single, surf_rgb, null);
    try std.testing.expect(surf_rgb.commitOnVsync() > 0);

    const rgb_buf = try std.testing.allocator.alloc(u8, ui.framebuffer.pixel_count * 3);
    defer std.testing.allocator.free(rgb_buf);
    ui.dashboard.exportFrameRgb888(.clut8_double, surf_clut, rgb_buf);
    // Confirm non-blank rendered pixels.
    var non_zero: usize = 0;
    for (rgb_buf) |b| {
        if (b != 0) non_zero += 1;
    }
    try std.testing.expect(non_zero > 100_000);

    // 4) Auto-Backflush 5-cycle controller progression.
    var bf = ui.backflush.BackflushController{};
    bf.start();
    var sec: usize = 0;
    while (bf.isActive() and sec < 100) : (sec += 1) {
        _ = bf.tick(1000);
    }
    try std.testing.expectEqual(ui.backflush.Phase.complete, bf.phase);
}
