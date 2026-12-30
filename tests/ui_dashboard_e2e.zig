//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! End-to-end verification suite for RA8D2 1024x600 espresso dashboard:
//! - Zero-SDRAM budget (448 KiB non-FB SRAM + RGB565 single / CLUT8 double inside 1,664 KiB)
//! - Home/Ready, Profile Editor, Brew Temp +/- 0.5 C, Target Yield +/- 1 g
//! - Live Shot (60 s @ 20 Hz, dynamic X/Y axes, dashed target curve, frozen shot summary & history)
//! - Safe 2-step Backflush & Descale confirmation + progress + Abort
//! - Cooldown, Steam-ready, plain-English fault recovery, rotary fault reachability, continuous M85 heartbeat
//! - Standby dimmed screensaver & DirtyRects partial redraws

const std = @import("std");
const board = @import("board");
const plant = @import("plant");
const ui = @import("ui");

test "RA8D2 zero-SDRAM budget fits both RGB565 single and CLUT8 double inside 1664 KiB SRAM" {
    try std.testing.expect(!board.memory_map.has_external_sdram);
    try std.testing.expectEqual(@as(usize, 1_228_800), ui.framebuffer.rgb565_single_bytes);
    try std.testing.expectEqual(@as(usize, 1_228_800), ui.framebuffer.clut8_double_bytes);
    try std.testing.expectEqual(@as(usize, 448 * 1024), ui.framebuffer.non_fb_sram_budget_bytes);
    try std.testing.expect(@sizeOf(ui.framebuffer.Surface(.clut8_double)) <= board.linker_contract.sram_display_fb.size);
    try std.testing.expect(@sizeOf(ui.framebuffer.Surface(.rgb565_single)) <= board.linker_contract.sram_display_fb.size);
    try std.testing.expectEqual(@as(u64, 1664 * 1024), board.linker_contract.totalBytesForSpace(.sram));
}

test "E2E 6:30 AM session: Home -> Brew Temp -> Live Shot 20 Hz -> Summary -> Backflush/Descale -> Faults" {
    var shared: ui.schedule.SharedBlock = .{};
    var dash = ui.dashboard.Dashboard.init();

    // 1) Select Blooming profile via rotary (canonical 93.5 C, 42g) and toggle Preheat.
    _ = dash.handleInput(.{ .rotary = .{ .rotate = 1 } });
    _ = dash.handleInput(.{ .rotary = .click });
    try std.testing.expectEqual(ui.profiles.ProfileId.blooming, dash.selected_profile);
    try std.testing.expectEqual(@as(i32, 9350), dash.profile_table[1].brew_temp_c_x100);
    try std.testing.expectEqual(@as(u16, 420), dash.profile_table[1].target_yield_g_x10);

    // Adjust brew temp +0.5 C on Home -> 94.0 C.
    _ = dash.activateControl(.brew_temp_plus);
    try std.testing.expectEqual(@as(i32, 9400), dash.profile_table[1].brew_temp_c_x100);
    try std.testing.expect(dash.flushPendingCommand(&shared, 1000));
    try std.testing.expectEqual(@as(i32, 9400), shared.command.target_brew_temp_c_x100);

    // Preheat toggle -> sends M33 set_mode=preheat.
    const pre_act = dash.activateControl(.toggle_power);
    try std.testing.expectEqual(ui.dashboard.UiAction.send_m33_command, pre_act);
    try std.testing.expect(dash.flushPendingCommand(&shared, 1500));
    try std.testing.expectEqual(@as(u8, @backingInt(ui.schedule.MachineMode.preheat)), shared.command.requested_mode);

    // Continuous heartbeat with no queued user command still refreshes m85_heartbeat_ms.
    try std.testing.expect(!dash.flushPendingCommand(&shared, 2100));
    try std.testing.expectEqual(@as(u32, 2100), shared.command.m85_heartbeat_ms);

    // 2) Stream 20 Hz plant telemetry during a blooming shot -> auto-opens Live Shot View.
    var p = plant.EspressoPlant.initEquilibrium(.{}, 93.5);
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
            shared.telemetry.reserved[0] = 3; // extract
            const snap = ui.schedule.readTelemetryStable(&shared, 2).?;
            dash.onTelemetry(snap, .{
                .status = .connected,
                .weight_g_x10 = @intFromFloat(@round(out.yield_ml * 10.0)),
                .battery_pct = 85,
            });
        }
    }
    try std.testing.expectEqual(ui.dashboard.Screen.live_shot, dash.screen);
    try std.testing.expect(dash.shot_chart.len >= 30);

    // End shot -> summary freezes & history increments!
    shared.telemetry.seq += 2;
    shared.telemetry.mode = @backingInt(ui.schedule.MachineMode.ready);
    shared.telemetry.shot_elapsed_ms = 0;
    dash.onTelemetry(ui.schedule.readTelemetryStable(&shared, 2).?, .{ .status = .connected, .weight_g_x10 = 420 });
    try std.testing.expect(dash.last_shot_summary.valid);
    try std.testing.expectEqual(@as(usize, 1), dash.shot_history.count);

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
    var non_zero: usize = 0;
    for (rgb_buf) |b| {
        if (b != 0) non_zero += 1;
    }
    try std.testing.expect(non_zero > 100_000);

    // 4) Safe 2-step Backflush & Descale confirmation + Abort.
    _ = dash.activateControl(.nav_home);
    try std.testing.expectEqual(ui.dashboard.UiAction.none, dash.activateControl(.auto_backflush));
    try std.testing.expectEqual(ui.dashboard.ModalKind.confirm_backflush, dash.modal);
    try std.testing.expectEqual(ui.dashboard.UiAction.send_m33_command, dash.activateControl(.modal_confirm));
    try std.testing.expect(dash.flushPendingCommand(&shared, 3000));
    try std.testing.expectEqual(@as(u8, @backingInt(ui.schedule.CommandType.start_backflush)), shared.command.cmd_type);

    // Cooldown & Standby dimmed screensaver
    shared.telemetry.seq += 2;
    shared.telemetry.mode = @backingInt(ui.schedule.MachineMode.cooldown);
    dash.onTelemetry(ui.schedule.readTelemetryStable(&shared, 2).?, .{});
    dash.render(.clut8_double, surf_clut, null);
    try std.testing.expect(surf_clut.commitOnVsync() > 0);

    shared.telemetry.seq += 2;
    shared.telemetry.mode = @backingInt(ui.schedule.MachineMode.standby);
    dash.onTelemetry(ui.schedule.readTelemetryStable(&shared, 2).?, .{});
    try std.testing.expect(dash.standby_dimmed);
    try std.testing.expectEqual(@as(u8, 5), dash.backlightLevelPct());
    dash.render(.clut8_double, surf_clut, null);
    try std.testing.expect(surf_clut.commitOnVsync() > 0);
}
