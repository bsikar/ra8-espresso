//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap GLCDC/DRW renderer for all 1024x600 espresso dashboard screens,
//! modals, maintenance overlays, and dirty-rect updates.

const std = @import("std");
const fb = @import("framebuffer.zig");
const gfx = @import("glcdc_drw.zig");
const ipc = @import("schedule.zig");
const profiles = @import("profiles.zig");
const chart = @import("live_shot.zig");
const icons = @import("icons.zig");
const labels = @import("dashboard_labels.zig");
const ui_layout = @import("dashboard_layout.zig");
const Dashboard = @import("dashboard.zig").Dashboard;

const layout = ui_layout.layout;
const Screen = ui_layout.Screen;
const ControlId = ui_layout.ControlId;
const SettingsTab = ui_layout.SettingsTab;
const tz_presets = labels.tz_presets;

pub fn render(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    drw: ?gfx.DrwAccel,
) void {
    // Standby stays deep dark OLED-style so it doesn't glow in a dark kitchen
    if (self.standby_dimmed and ipc.MachineMode.fromRaw(self.telemetry.mode) == .standby) {
        gfx.fillRect(mode, surf, .{ .x = 0, .y = 0, .w = fb.width, .h = fb.height }, .black, drw);
        var clk_buf: [16]u8 = undefined;
        const clk = labels.formatClock(&clk_buf, self.telemetry.rtc_hour, self.telemetry.rtc_minute, self.use_12h_clock);
        gfx.drawTextCenteredStyle(mode, surf, .{ .x = 0, .y = 220, .w = fb.width, .h = 72 }, .hero, .dim_text, clk);
        gfx.drawTextCenteredStyle(mode, surf, .{ .x = 0, .y = 304, .w = fb.width, .h = 24 }, .caption, .dim_text, "STANDBY");
        self.needs_full_redraw = false;
        return;
    }

    const do_full = switch (mode) {
        .clut8_double => true,
        .rgb565_single => self.needs_full_redraw,
    };

    if (do_full) {
        gfx.fillRect(mode, surf, .{ .x = 0, .y = 0, .w = fb.width, .h = fb.height }, .bg, drw);
    }

    renderTopBar(self, mode, surf, drw);

    const mach_mode = ipc.MachineMode.fromRaw(self.telemetry.mode);
    if (do_full) {
        switch (self.screen) {
            .home => renderHome(self, mode, surf, drw),
            .live_shot => renderLiveShot(self, mode, surf, drw),
            .settings => renderSettings(self, mode, surf, drw),
            .profile_edit => renderProfileEdit(self, mode, surf, drw),
            .shot_history => renderShotHistory(self, mode, surf, drw),
        }
    } else {
        switch (self.screen) {
            .home => renderHomeTempCard(self, mode, surf, drw),
            .live_shot => renderLiveShot(self, mode, surf, drw),
            .settings, .profile_edit, .shot_history => {},
        }
    }

    if (mach_mode == .backflush or mach_mode == .descale) {
        renderMaintenanceOverlay(self, mode, surf, mach_mode, drw);
    } else if (self.modal != .none) {
        renderModal(self, mode, surf, drw);
    }

    if (self.toast_len > 0 and self.modal == .none) {
        renderToast(self, mode, surf, drw);
    }

    self.needs_full_redraw = false;
    if (self.full_redraw_frames > 0) self.full_redraw_frames -= 1;
}

fn renderTopBar(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    drw: ?gfx.DrwAccel,
) void {
    if (self.telemetry.fault_flags != 0) {
        const flags = self.telemetry.fault_flags;
        const is_fatal = ipc.FaultFlags.hasFatal(flags);
        gfx.fillRect(mode, surf, layout.top_bar, if (is_fatal) .fault_bg else .warn_bg, drw);
        gfx.drawHLine(mode, surf, 0, 51, fb.width, .fault_red, drw);
        gfx.drawTextStyle(mode, surf, 20, 8, .label, if (is_fatal) .fault_red else .warn_amber, ipc.FaultFlags.primarySummary(flags));
        const n_faults = ipc.FaultFlags.activeCount(flags);
        if (n_faults > 1) {
            var mbuf: [24]u8 = undefined;
            gfx.drawTextStyle(mode, surf, 20, 30, .caption, .text_primary, labels.formatPlusMore(&mbuf, n_faults - 1));
        } else {
            gfx.drawTextStyle(mode, surf, 20, 30, .caption, .text_muted, if (is_fatal) "HEATER & PUMP SHUT OFF" else "CHECK MACHINE");
        }
        const btn_col: fb.ColorId = if (ipc.FaultFlags.isHardLatched(flags)) .panel_alt else .btn_danger;
        drawFlatBtn(mode, surf, layout.fault_clear_btn, btn_col, .fault_red, self.isFocused(.fault_clear), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.fault_clear_btn, .caption, if (ipc.FaultFlags.isHardLatched(flags)) .text_primary else .white, ipc.FaultFlags.recoveryButtonLabel(flags));
        return;
    }

    gfx.fillRect(mode, surf, layout.top_bar, .bg, drw);
    gfx.drawHLine(mode, surf, 0, 51, fb.width, .border, drw);

    const tabs = [_]struct { scr: Screen, cid: ControlId, rect: fb.Rect, label: []const u8 }{
        .{ .scr = .home, .cid = .nav_home, .rect = layout.nav_home, .label = "BREW" },
        .{ .scr = .live_shot, .cid = .nav_live, .rect = layout.nav_live, .label = "LIVE" },
        .{ .scr = .settings, .cid = .nav_settings, .rect = layout.nav_settings, .label = "SETTINGS" },
    };
    for (tabs) |tab| {
        const active = self.screen == tab.scr or
            (tab.scr == .home and self.screen == .profile_edit) or
            (tab.scr == .live_shot and self.screen == .shot_history);
        if (self.isFocused(tab.cid)) {
            gfx.drawRectOutline(mode, surf, tab.rect, 1, .focus_ring, drw);
        }
        gfx.drawTextCenteredStyle(mode, surf, tab.rect, .label, if (active) .text_primary else .text_muted, tab.label);
        if (active) {
            gfx.fillRect(mode, surf, .{ .x = tab.rect.x + 8, .y = 49, .w = tab.rect.w - 16, .h = 2 }, .text_primary, drw);
        }
    }

    const m = ipc.MachineMode.fromRaw(self.telemetry.mode);
    const mode_color: fb.ColorId = switch (m) {
        .ready => if (self.telemetry.isHeatSoaked()) .ok_green else .text_primary,
        .preheat, .steaming, .backflush, .cooldown, .descale => .warn_amber,
        .brewing, .hot_water => .pressure_cyan,
        .fault => .fault_red,
        .standby => .text_muted,
    };
    const status_label: []const u8 = if (m == .steaming)
        (if (self.telemetry.isSteamReady()) "STEAM READY" else "HEATING STEAM")
    else if (m == .ready and !self.telemetry.isHeatSoaked() and self.telemetry.soakPct() > 0)
        "SOAKING"
    else
        m.label();

    var rx: u16 = 1004;

    var clk_buf: [16]u8 = undefined;
    const clk = labels.formatClock(&clk_buf, self.telemetry.rtc_hour, self.telemetry.rtc_minute, self.use_12h_clock);
    gfx.drawTextRightStyle(mode, surf, rx, 15, .label, .text_primary, clk);
    rx -|= gfx.textWidthStyle(.label, clk) + 14;
    gfx.drawVLine(mode, surf, rx, 16, 20, .border, drw);
    rx -|= 14;

    // Wi-Fi status icon (green = connected, amber = setup AP, muted = offline)
    const wifi_col: fb.ColorId = if (self.wifi_connected)
        .ok_green
    else if (self.wifi_status.provisioning_ap)
        .warn_amber
    else
        .dim_text;
    icons.drawIcon(mode, surf, @intCast(rx -| 10), 26, .wifi, wifi_col);
    rx -|= 26;
    gfx.drawVLine(mode, surf, rx, 16, 20, .border, drw);
    rx -|= 12;

    // Water-tank droplet status icon (red = low/empty tank, cyan = ok)
    const tank_low = (self.telemetry.fault_flags & ipc.FaultFlags.empty_tank) != 0;
    icons.drawIcon(mode, surf, @intCast(rx -| 8), 26, .droplet, if (tank_low) .fault_red else .pressure_cyan);
    rx -|= 22;
    gfx.drawVLine(mode, surf, rx, 16, 20, .border, drw);
    rx -|= 14;

    var ble_buf: [24]u8 = undefined;
    const ble_lbl = if (self.scale.status == .connected and self.scale.battery_pct > 0)
        (std.fmt.bufPrint(&ble_buf, "SCALE {d}%", .{@min(self.scale.battery_pct, 100)}) catch "SCALE")
    else if (self.scale.status == .connected)
        "SCALE OK"
    else if (self.scale.status == .scanning)
        "SCANNING"
    else if (self.scale.status == .connecting)
        "PAIRING"
    else
        "NO SCALE";
    gfx.drawTextRightStyle(mode, surf, rx, 18, .caption, if (self.scale.status == .connected) .text_primary else .text_muted, ble_lbl);
    rx -|= gfx.textWidthStyle(.caption, ble_lbl) + 18;
    gfx.drawVLine(mode, surf, rx, 16, 20, .border, drw);
    rx -|= 18;

    if (m != .standby and self.auto_sleep_min > 0 and self.telemetry.auto_sleep_remaining_s > 0) {
        var slp_buf: [16]u8 = undefined;
        const slp = labels.formatSleepMin(&slp_buf, (self.telemetry.auto_sleep_remaining_s + 59) / 60);
        gfx.drawTextRightStyle(mode, surf, rx, 18, .caption, .text_muted, slp);
        rx -|= gfx.textWidthStyle(.caption, slp) + 18;
        gfx.drawVLine(mode, surf, rx, 16, 20, .border, drw);
        rx -|= 18;
    }

    gfx.drawTextRightStyle(mode, surf, rx, 18, .caption, mode_color, status_label);
    const st_w = gfx.textWidthStyle(.caption, status_label);
    gfx.fillCircleAA(mode, surf, @as(i32, rx -| st_w) - 12, 26, 4, mode_color);
}

fn renderHomeTempCard(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    drw: ?gfx.DrwAccel,
) void {
    const m = ipc.MachineMode.fromRaw(self.telemetry.mode);
    const prof = self.profile_table[@backingInt(self.selected_profile)];
    gfx.fillRect(mode, surf, layout.home_temp_card, .bg, drw);

    const hdr = if (m == .steaming) "STEAM BOILER" else if (m == .cooldown) "COOLING DOWN" else "BOILER TEMP";
    gfx.drawTextStyle(mode, surf, 24, 66, .caption, if (m == .cooldown) .warn_amber else .text_muted, hdr);

    const duty_pct: u8 = @intCast(@min(@as(u16, 100), self.telemetry.heater_duty_permille / 10));
    if (duty_pct > 0) {
        var dbuf: [20]u8 = undefined;
        const dstr = std.fmt.bufPrint(&dbuf, "PWR {d}%", .{duty_pct}) catch "PWR";
        gfx.drawTextRightStyle(mode, surf, 480, 64, .caption, .temp_coral, dstr);
        gfx.drawProgressBar(mode, surf, .{ .x = 344, .y = 84, .w = 136, .h = 10 }, duty_pct, .temp_coral, drw);
    } else if (m == .ready and !self.telemetry.isHeatSoaked() and self.telemetry.soakPct() > 0) {
        var sbuf: [20]u8 = undefined;
        const sstr = std.fmt.bufPrint(&sbuf, "SOAK {d}%", .{self.telemetry.soakPct()}) catch "SOAK";
        gfx.drawTextRightStyle(mode, surf, 480, 64, .caption, .warn_amber, sstr);
        gfx.drawProgressBar(mode, surf, .{ .x = 344, .y = 84, .w = 136, .h = 10 }, self.telemetry.soakPct(), .warn_amber, drw);
    } else if (m == .ready and self.telemetry.isHeatSoaked()) {
        gfx.drawTextRightStyle(mode, surf, 480, 66, .caption, .ok_green, "READY");
    } else if (self.telemetry.isShotStopLatched()) {
        gfx.drawTextRightStyle(mode, surf, 480, 66, .caption, .warn_amber, "SWITCH RESET REQ");
    }

    var tbuf: [16]u8 = undefined;
    const temp_str = self.formatTemp(&tbuf, self.telemetry.temp_c_x100);
    gfx.drawTextStyle(mode, surf, 22, 98, .hero, .text_primary, temp_str);

    var set_buf: [24]u8 = undefined;
    var s_raw: [16]u8 = undefined;
    const tgt_val = if (m == .steaming) self.steam_target_c_x100 else prof.brew_temp_c_x100;
    const set_str = std.fmt.bufPrint(&set_buf, "SET {s}", .{self.formatTemp(&s_raw, tgt_val)}) catch "";
    gfx.drawTextRightStyle(mode, surf, 480, 140, .caption, .text_muted, set_str);

    gfx.drawHLine(mode, surf, 0, 188, 504, .border, drw);

    gfx.drawVLine(mode, surf, 174, 188, 100, .grid_line, drw);
    gfx.drawVLine(mode, surf, 342, 188, 100, .grid_line, drw);

    gfx.drawTextStyle(mode, surf, 24, 202, .caption, .text_muted, "SCALE");
    var wbuf: [16]u8 = undefined;
    gfx.drawTextStyle(mode, surf, 24, 224, .heading, .weight_gold, labels.formatTenths(&wbuf, self.scale.weight_g_x10, " g"));
    gfx.drawTextStyle(mode, surf, 24, 260, .caption, .dim_text, self.scale.deviceName());

    gfx.drawTextStyle(mode, surf, 190, 202, .caption, .text_muted, "PRESSURE");
    var pbuf: [16]u8 = undefined;
    gfx.drawTextStyle(mode, surf, 190, 224, .heading, chart.col_pressure, self.formatPressure(&pbuf, self.telemetry.pressure_bar_x1000));
    var fbuf: [16]u8 = undefined;
    gfx.drawTextStyle(mode, surf, 190, 260, .caption, chart.col_flow, labels.formatTenths(&fbuf, @intCast(self.telemetry.flow_ml_s_x100 / 10), " mL/s"));

    gfx.drawTextStyle(mode, surf, 358, 202, .caption, .text_muted, "RATIO");
    var rat_buf: [16]u8 = undefined;
    const ratio_x10: u16 = if (prof.dose_g_x10 > 0) @intCast((@as(u32, prof.target_yield_g_x10) * 10) / prof.dose_g_x10) else 20;
    gfx.drawTextStyle(mode, surf, 358, 224, .heading, .text_primary, labels.formatRatio(&rat_buf, ratio_x10));
    var d_y_buf: [24]u8 = undefined;
    const dy_str = std.fmt.bufPrint(&d_y_buf, "{d}g -> {d}g", .{ prof.dose_g_x10 / 10, prof.target_yield_g_x10 / 10 }) catch "";
    gfx.drawTextStyle(mode, surf, 358, 260, .caption, .dim_text, dy_str);

    gfx.drawHLine(mode, surf, 0, 288, 504, .border, drw);

    gfx.drawTextStyle(mode, surf, 24, 326, .label, .text_muted, if (m == .steaming) "STEAM TEMP" else "BREW TEMP");
    drawFlatBtn(mode, surf, layout.home_temp_minus, .panel_alt, .border, self.isFocused(.brew_temp_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.home_temp_minus, .heading, .text_primary, "-");
    var t_val_buf: [16]u8 = undefined;
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 292, .y = 310, .w = 132, .h = 52 }, .heading, .text_primary, self.formatTemp(&t_val_buf, tgt_val));
    drawFlatBtn(mode, surf, layout.home_temp_plus, .panel_alt, .border, self.isFocused(.brew_temp_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.home_temp_plus, .heading, .text_primary, "+");

    gfx.drawHLine(mode, surf, 24, 384, 456, .grid_line, drw);

    if (m != .steaming) {
        var ybuf: [16]u8 = undefined;
        const tgt_lbl: []const u8 = switch (prof.stop_mode) {
            .gravimetric => "TARGET WEIGHT",
            .volumetric => "TARGET VOLUME",
            .timed => "TARGET TIME",
            .manual => "TARGET YIELD",
        };
        const tgt_val_str: []const u8 = switch (prof.stop_mode) {
            .gravimetric, .manual => labels.formatTenths(&ybuf, prof.target_yield_g_x10, " g"),
            .volumetric => labels.formatIntSuffix(&ybuf, prof.target_volume_ml, " mL"),
            .timed => labels.formatIntSuffix(&ybuf, prof.target_time_s, " s"),
        };
        const tgt_col: fb.ColorId = switch (prof.stop_mode) {
            .gravimetric => chart.col_weight,
            .volumetric => chart.col_flow,
            .timed => .text_primary,
            .manual => .text_muted,
        };
        gfx.drawTextStyle(mode, surf, 24, 422, .label, .text_muted, tgt_lbl);
        drawFlatBtn(mode, surf, layout.home_yield_minus, .panel_alt, .border, self.isFocused(.yield_minus), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.home_yield_minus, .heading, .text_primary, "-");
        gfx.drawTextCenteredStyle(mode, surf, .{ .x = 292, .y = 406, .w = 132, .h = 52 }, .heading, tgt_col, tgt_val_str);
        drawFlatBtn(mode, surf, layout.home_yield_plus, .panel_alt, .border, self.isFocused(.yield_plus), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.home_yield_plus, .heading, .text_primary, "+");
    }
}

fn renderHome(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    drw: ?gfx.DrwAccel,
) void {
    renderHomeTempCard(self, mode, surf, drw);
    const m = ipc.MachineMode.fromRaw(self.telemetry.mode);

    gfx.drawVLine(mode, surf, 504, 52, 548, .border, drw);
    gfx.drawHLine(mode, surf, 0, 480, fb.width, .border, drw);

    const is_standby = m == .standby;
    drawFlatBtn(
        mode,
        surf,
        layout.home_power_btn,
        if (is_standby) .text_primary else .panel_alt,
        if (is_standby) .text_primary else .border,
        self.isFocused(.toggle_power),
        drw,
    );
    gfx.drawTextCenteredStyle(mode, surf, layout.home_power_btn, .caption, if (is_standby) .white else .text_primary, if (is_standby) "PREHEAT" else "STANDBY");

    const sw_active = m == .steaming or m == .hot_water;
    const sw_lbl: []const u8 = if (m == .steaming) "HOT H2O" else if (m == .hot_water) "BREW" else "STEAM/H2O";
    drawFlatBtn(
        mode,
        surf,
        layout.home_steam_water_btn,
        if (sw_active) .warn_bg else .panel_alt,
        if (sw_active) .warn_amber else .border,
        self.isFocused(.home_steam_water),
        drw,
    );
    gfx.drawTextCenteredStyle(mode, surf, layout.home_steam_water_btn, .caption, if (sw_active) .warn_amber else .text_primary, sw_lbl);

    if (m != .steaming) {
        drawFlatBtn(
            mode,
            surf,
            layout.home_backflush_btn,
            if (self.backflush_active) .btn_danger else .panel_alt,
            if (self.backflush_active) .fault_red else .border,
            self.isFocused(.auto_backflush),
            drw,
        );
        gfx.drawTextCenteredStyle(mode, surf, layout.home_backflush_btn, .caption, if (self.backflush_active) .white else .text_primary, if (self.backflush_active) "ABORT" else "BACKFLUSH");
    } else {
        drawFlatBtn(mode, surf, layout.home_backflush_btn, .warn_bg, .warn_amber, false, drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.home_backflush_btn, .caption, .warn_amber, "STEAM");
    }

    drawFlatBtn(mode, surf, layout.home_ble_tare_btn, .panel_alt, .border, self.isFocused(.ble_tare), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.home_ble_tare_btn, .caption, .text_primary, "TARE");

    if (m == .steaming) {
        gfx.drawTextStyle(mode, surf, 528, 74, .heading, .warn_amber, "STEAM MODE");
        gfx.drawHLine(mode, surf, 505, 114, 519, .border, drw);
        gfx.drawTextStyle(mode, surf, 528, 140, .body, .text_primary, "1. Wait for STEAM READY");
        gfx.drawTextStyle(mode, surf, 528, 180, .body, .text_primary, "2. Purge wand briefly");
        gfx.drawTextStyle(mode, surf, 528, 220, .body, .text_primary, "3. Flip Steam switch OFF when done");
    } else {
        gfx.drawTextStyle(mode, surf, 524, 71, .caption, .text_muted, "SHOT PROFILES");

        drawFlatBtn(mode, surf, layout.home_new_profile_btn, .text_primary, .text_primary, self.isFocused(.home_new_profile), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.home_new_profile_btn, .caption, .white, "+ NEW");

        drawFlatBtn(mode, surf, layout.home_profile_page_btn, .panel_alt, .border, self.isFocused(.profile_page_toggle), drw);
        var pglbl_buf: [24]u8 = undefined;
        const pglbl = std.fmt.bufPrint(&pglbl_buf, "PAGE {d}/{d} | NEXT >", .{ self.profile_page + 1, self.profilePageCount() }) catch "NEXT >";
        gfx.drawTextCenteredStyle(mode, surf, layout.home_profile_page_btn, .caption, .text_primary, pglbl);
        gfx.drawHLine(mode, surf, 505, 106, 519, .border, drw);

        const base_idx: usize = @as(usize, self.profile_page) * 4;
        var slot: usize = 0;
        while (slot < 4) : (slot += 1) {
            const idx = base_idx + slot;
            const cid: ControlId = @fromBackingInt(@intCast(@backingInt(ControlId.profile_0) + slot));
            const r = layout.home_profile_cards[slot];

            if (idx >= profiles.profile_count and !self.custom_slot_used[idx - profiles.profile_count]) {
                gfx.fillRect(mode, surf, r, .bg, drw);
                if (self.isFocused(cid)) gfx.drawRectOutline(mode, surf, r, 1, .focus_ring, drw);
                if (slot < 3) gfx.drawHLine(mode, surf, 524, r.bottom(), 480, .grid_line, drw);
                gfx.drawTextStyle(mode, surf, r.x + 22, r.y + 34, .body, .dim_text, "+ Tap to create custom profile");
                continue;
            }

            const prof = self.profile_table[idx];
            const selected = @backingInt(self.selected_profile) == idx;
            const row_bg: fb.ColorId = if (selected) .btn_active else .bg;
            gfx.fillRect(mode, surf, r, row_bg, drw);
            if (selected) {
                gfx.fillRect(mode, surf, .{ .x = r.x, .y = r.y, .w = 4, .h = r.h }, .text_primary, drw);
            }
            if (self.isFocused(cid)) {
                gfx.drawRectOutline(mode, surf, r, 1, .focus_ring, drw);
            }
            if (slot < 3) {
                gfx.drawHLine(mode, surf, 524, r.bottom(), 480, .grid_line, drw);
            }

            const pname = prof.displayName();
            gfx.drawTextStyle(mode, surf, r.x + 22, r.y + 14, .heading, if (selected) .text_primary else .text_muted, pname);

            const cat_x = r.x + 22 + gfx.textWidthStyle(.heading, pname) + 12;
            if (cat_x + 76 < r.x + 360) {
                gfx.drawTextStyle(mode, surf, cat_x, r.y + 22, .caption, .dim_text, prof.category.label());
            }

            var meta_buf: [56]u8 = undefined;
            const meta = self.formatProfileSummary(&meta_buf, &prof);
            gfx.drawTextStyle(mode, surf, r.x + 22, r.y + 52, .caption, if (selected) .text_primary else .text_muted, meta);

            const spark_rect: fb.Rect = .{ .x = r.x + 364, .y = r.y + 18, .w = 132, .h = 54 };
            chart.renderProfileCurvePreview(mode, surf, spark_rect, &prof, if (selected) .text_primary else .pressure_cyan, row_bg, false, null, drw);
        }

        drawFlatBtn(mode, surf, layout.home_edit_profile_btn, .panel_alt, .border, self.isFocused(.open_profile_edit), drw);
        gfx.drawTextCenteredStyle(
            mode,
            surf,
            layout.home_edit_profile_btn,
            .label,
            if (self.guest_mode) .text_muted else .text_primary,
            if (self.guest_mode) "GUEST MODE (LOCKED)" else "OPEN PROFILE STUDIO",
        );
    }
}

fn renderLiveShot(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    drw: ?gfx.DrwAccel,
) void {
    const prof = self.profile_table[@backingInt(self.selected_profile)];
    const tgt_temp_x10: i32 = @divTrunc(prof.brew_temp_c_x100, 10);
    const is_brewing = ipc.MachineMode.fromRaw(self.telemetry.mode) == .brewing;
    const is_summary = !is_brewing and self.last_shot_summary.valid;

    const chart_rect = if (is_summary) layout.live_chart_summary else layout.live_chart_full;
    self.shot_chart.renderWithProfile(mode, surf, chart_rect, &prof, tgt_temp_x10, drw);

    gfx.drawVLine(mode, surf, 736, 52, 548, .border, drw);

    if (is_summary) {
        renderGrindAdvisorBar(self, mode, surf, &prof, self.last_shot_summary, drw);
    }

    const display_elapsed = if (is_summary)
        self.last_shot_summary.elapsed_ms
    else
        self.telemetry.shot_elapsed_ms;

    gfx.fillRect(mode, surf, .{ .x = 737, .y = 52, .w = 287, .h = 548 }, .bg, drw);
    const phase_label: []const u8 = if (is_summary)
        "COMPLETE"
    else if (self.telemetry.activePhaseRaw() != 0)
        profiles.ShotPhase.fromRaw(self.telemetry.activePhaseRaw()).label()
    else
        prof.evaluateAt(display_elapsed).phase.label();

    gfx.drawTextStyle(mode, surf, 756, 66, .caption, if (is_summary) .ok_green else .text_primary, phase_label);
    gfx.drawTextRightStyle(mode, surf, 1000, 66, .caption, .text_muted, prof.displayName());

    var tm_buf: [16]u8 = undefined;
    gfx.drawTextStyle(mode, surf, 754, 96, .hero, .text_primary, labels.formatShotTimer(&tm_buf, display_elapsed));
    gfx.drawHLine(mode, surf, 737, 180, 287, .border, drw);

    var pbuf: [16]u8 = undefined;
    var fbuf: [16]u8 = undefined;
    var wbuf: [16]u8 = undefined;
    var tbuf: [16]u8 = undefined;

    const MetricRow = struct { k: []const u8, v: []const u8, col: fb.ColorId };
    const rows: [4]MetricRow = if (is_summary) blk: {
        const s = self.last_shot_summary;
        break :blk .{
            .{ .k = if (self.use_psi) "PEAK PSI" else "PEAK BAR", .v = self.formatPressure(&pbuf, @as(u32, s.peak_pressure_bar_x100) * 10), .col = chart.col_pressure },
            .{ .k = "RATIO", .v = labels.formatRatio(&fbuf, s.brewRatioX10()), .col = chart.col_flow },
            .{ .k = "YIELD", .v = labels.formatTenths(&wbuf, s.final_weight_g_x10, " g"), .col = chart.col_weight },
            .{ .k = "AVG TEMP", .v = self.formatTemp(&tbuf, @as(i32, s.avg_temp_c_x10) * 10), .col = chart.col_temp },
        };
    } else .{
        .{ .k = "PRESSURE", .v = self.formatPressure(&pbuf, self.telemetry.pressure_bar_x1000), .col = chart.col_pressure },
        .{ .k = "FLOW", .v = labels.formatTenths(&fbuf, @intCast(self.telemetry.flow_ml_s_x100 / 10), " mL/s"), .col = chart.col_flow },
        .{ .k = "YIELD", .v = labels.formatTenths(&wbuf, self.scale.weight_g_x10, " g"), .col = chart.col_weight },
        .{ .k = "TEMP", .v = self.formatTemp(&tbuf, self.telemetry.temp_c_x100), .col = chart.col_temp },
    };

    for (rows, 0..) |row, idx| {
        const ry: u16 = 180 + @as(u16, @intCast(idx)) * 60;
        gfx.drawTextStyle(mode, surf, 756, ry + 22, .caption, .text_muted, row.k);
        gfx.drawTextRightStyle(mode, surf, 1000, ry + 16, .heading, row.col, row.v);
        gfx.drawHLine(mode, surf, 756, ry + 59, 244, .grid_line, drw);
    }

    if (is_brewing) {
        drawFlatBtn(mode, surf, layout.live_tare_btn, .panel_alt, .border, self.isFocused(.live_tare), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.live_tare_btn, .label, .text_primary, "TARE SCALE");

        drawFlatBtn(mode, surf, layout.live_stop_btn, .btn_danger, .fault_red, self.isFocused(.manual_stop), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.live_stop_btn, .label, .white, "STOP SHOT");
    } else if (is_summary) {
        drawFlatBtn(mode, surf, layout.live_history_btn, .panel_alt, .border, self.isFocused(.live_history), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.live_history_btn, .label, .text_primary, "HISTORY");

        drawFlatBtn(mode, surf, layout.live_clear_btn, .panel_alt, .border, self.isFocused(.live_clear_summary), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.live_clear_btn, .label, .text_muted, "CLEAR");

        drawFlatBtn(mode, surf, layout.live_stop_btn, .text_primary, .text_primary, self.isFocused(.manual_stop), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.live_stop_btn, .label, .white, "DONE");
    } else {
        drawFlatBtn(mode, surf, layout.live_tare_btn, .panel_alt, .border, self.isFocused(.live_tare), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.live_tare_btn, .label, .text_primary, "TARE SCALE");

        drawFlatBtn(mode, surf, layout.live_stop_btn, .panel_alt, .border, self.isFocused(.live_history), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.live_stop_btn, .label, .text_primary, "SHOT HISTORY");
    }
}

fn renderGrindAdvisorBar(
    self: *const Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    prof: *const profiles.Profile,
    sum: chart.ShotSummary,
    drw: ?gfx.DrwAccel,
) void {
    _ = self;
    const bar = layout.live_grind_bar;
    gfx.fillRect(mode, surf, bar, .panel, drw);
    gfx.drawHLine(mode, surf, bar.x, bar.y, bar.w, .border, drw);

    const adv = sum.grind_advice;
    const col = adv.verdict.color();
    gfx.fillRect(mode, surf, .{ .x = bar.x, .y = bar.y + 1, .w = 4, .h = bar.h - 1 }, col, drw);

    gfx.drawTextStyle(mode, surf, 22, bar.y + 14, .caption, .text_muted, "MANUAL GRIND ADVISOR");

    var win_buf: [36]u8 = undefined;
    const win_str = std.fmt.bufPrint(&win_buf, "WINDOW {d}-{d}s | {s}", .{ prof.target_time_min_s, prof.target_time_max_s, prof.stop_mode.label() }) catch "";
    gfx.drawTextRightStyle(mode, surf, bar.right() - 20, bar.y + 14, .caption, .text_muted, win_str);

    var head_buf: [40]u8 = undefined;
    const head = if (adv.severity != .none)
        (std.fmt.bufPrint(&head_buf, "{s} ({s})", .{ adv.verdict.label(), adv.severity.label() }) catch adv.verdict.label())
    else
        adv.verdict.label();
    gfx.drawTextStyle(mode, surf, 22, bar.y + 42, .heading, col, head);

    var diag_buf: [64]u8 = undefined;
    var p_str_buf: [16]u8 = undefined;
    var f_str_buf: [16]u8 = undefined;
    const p_str = labels.formatTenths(&p_str_buf, adv.peak_bar_x10, " bar");
    const f_str = labels.formatTenths(&f_str_buf, adv.avg_flow_x10, " mL/s");
    const diag = if (adv.delta_s < 0)
        (std.fmt.bufPrint(&diag_buf, "{d}s fast | peak {s} | avg {s}", .{ -adv.delta_s, p_str, f_str }) catch "")
    else if (adv.delta_s > 0)
        (std.fmt.bufPrint(&diag_buf, "+{d}s slow | peak {s} | avg {s}", .{ adv.delta_s, p_str, f_str }) catch "")
    else
        (std.fmt.bufPrint(&diag_buf, "on target | peak {s} | avg {s}", .{ p_str, f_str }) catch "");
    gfx.drawTextRightStyle(mode, surf, bar.right() - 20, bar.y + 48, .body, .text_primary, diag);
}

fn renderShotHistory(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    drw: ?gfx.DrwAccel,
) void {
    gfx.drawHLine(mode, surf, 0, 106, fb.width, .border, drw);
    gfx.drawVLine(mode, surf, 594, 106, 494, .border, drw);

    var hdr_buf: [40]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "SHOT HISTORY ({d})", .{self.shot_history.count}) catch "SHOT HISTORY";
    gfx.drawTextStyle(mode, surf, 24, 64, .heading, .text_primary, hdr);

    const max_page: u8 = if (self.shot_history.count == 0) 0 else @intCast((self.shot_history.count - 1) / 6);
    var pg_buf: [20]u8 = undefined;
    const pg_str = std.fmt.bufPrint(&pg_buf, "PAGE {d}/{d}", .{ self.history_page + 1, max_page + 1 }) catch "";
    gfx.drawTextStyle(mode, surf, 340, 70, .caption, .text_muted, pg_str);

    drawFlatBtn(mode, surf, layout.hist_prev_page, .panel_alt, .border, self.isFocused(.hist_prev_page), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.hist_prev_page, .caption, if (self.history_page > 0) .text_primary else .dim_text, "< PREV");

    drawFlatBtn(mode, surf, layout.hist_next_page, .panel_alt, .border, self.isFocused(.hist_next_page), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.hist_next_page, .caption, if (self.history_page < max_page) .text_primary else .dim_text, "NEXT >");

    drawFlatBtn(mode, surf, layout.hist_clear, .panel_alt, .border, self.isFocused(.hist_clear), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.hist_clear, .caption, if (self.shot_history.count > 0) .fault_red else .dim_text, "CLEAR");

    drawFlatBtn(mode, surf, layout.hist_back, .text_primary, .text_primary, self.isFocused(.hist_back), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.hist_back, .caption, .white, "BACK");

    if (self.shot_history.count == 0) {
        gfx.drawTextCenteredStyle(mode, surf, .{ .x = 16, .y = 140, .w = 568, .h = 360 }, .body, .dim_text, "NO SHOTS RECORDED YET");
        gfx.drawTextCenteredStyle(mode, surf, .{ .x = 604, .y = 140, .w = 400, .h = 360 }, .caption, .text_muted, "Pull a shot to log curves, ratio & grind feedback");
        return;
    }

    if (self.history_selected_idx >= self.shot_history.count) {
        self.history_selected_idx = 0;
    }

    const base_idx: usize = @as(usize, self.history_page) * 6;
    var slot: usize = 0;
    while (slot < 6) : (slot += 1) {
        const idx = base_idx + slot;
        const r = layout.hist_rows[slot];
        const cid: ControlId = @fromBackingInt(@intCast(@backingInt(ControlId.hist_row_0) + slot));
        if (self.shot_history.getFromNewest(idx)) |shot| {
            const selected = idx == self.history_selected_idx;
            drawFlatBtn(mode, surf, r, if (selected) .btn_active else .bg, if (selected) .text_primary else .border, self.isFocused(cid), drw);
            if (selected) {
                gfx.fillRect(mode, surf, .{ .x = r.x, .y = r.y + 1, .w = 4, .h = r.h - 2 }, .text_primary, drw);
            }

            const p_name = self.profile_table[@min(@as(usize, shot.profile_id), profiles.max_profiles - 1)].displayName();
            var top_buf: [48]u8 = undefined;
            var clk_buf: [16]u8 = undefined;
            const clk = labels.formatClock(&clk_buf, shot.rtc_hour, shot.rtc_minute, self.use_12h_clock);
            const shot_num = self.shot_history.count - idx;
            const top_line = std.fmt.bufPrint(&top_buf, "#{d}  {s}  ({s})", .{ shot_num, p_name, clk }) catch p_name;
            gfx.drawTextStyle(mode, surf, r.x + 16, r.y + 12, .label, .text_primary, top_line);

            var tm_b: [16]u8 = undefined;
            var w_b: [16]u8 = undefined;
            var r_b: [16]u8 = undefined;
            var p_b: [16]u8 = undefined;
            var sub_buf: [64]u8 = undefined;
            const sub = std.fmt.bufPrint(&sub_buf, "{s} | {s} | {s} | {s}", .{
                labels.formatShotTimer(&tm_b, shot.elapsed_ms),
                labels.formatTenths(&w_b, shot.final_weight_g_x10, "g"),
                labels.formatRatio(&r_b, shot.brewRatioX10()),
                self.formatPressure(&p_b, @as(u32, shot.peak_pressure_bar_x100) * 10),
            }) catch "";
            gfx.drawTextStyle(mode, surf, r.x + 16, r.y + 42, .caption, .text_muted, sub);

            const v_lbl = shot.grind_advice.verdict.label();
            if (v_lbl.len > 0) {
                gfx.drawTextRightStyle(mode, surf, r.right() - 14, r.y + 14, .caption, shot.grind_advice.verdict.color(), v_lbl);
            }
        }
    }

    // Right-side selected shot details + delta vs previous shot
    if (self.shot_history.getFromNewest(self.history_selected_idx)) |sel| {
        const p_name = self.profile_table[@min(@as(usize, sel.profile_id), profiles.max_profiles - 1)].displayName();
        gfx.drawTextStyle(mode, surf, 616, 124, .caption, .text_muted, "SELECTED SHOT");
        gfx.drawTextStyle(mode, surf, 616, 148, .heading, .text_primary, p_name);
        gfx.drawHLine(mode, surf, 616, 186, 384, .border, drw);

        var tm_b: [16]u8 = undefined;
        var fd_b: [16]u8 = undefined;
        var dy_b: [32]u8 = undefined;
        var d_b: [16]u8 = undefined;
        var y_b: [16]u8 = undefined;
        var rat_b: [16]u8 = undefined;
        var pk_b: [16]u8 = undefined;
        var tp_b: [16]u8 = undefined;

        const dy_str = std.fmt.bufPrint(&dy_b, "{s} -> {s}", .{
            labels.formatTenths(&d_b, sel.dose_g_x10, "g"),
            labels.formatTenths(&y_b, sel.final_weight_g_x10, "g"),
        }) catch "";

        const DetailRow = struct { k: []const u8, v: []const u8, col: fb.ColorId };
        const drows = [_]DetailRow{
            .{ .k = "DURATION", .v = labels.formatShotTimer(&tm_b, sel.elapsed_ms), .col = .text_primary },
            .{ .k = "FIRST DRIP", .v = labels.formatShotTimer(&fd_b, sel.first_drip_ms), .col = .text_muted },
            .{ .k = "DOSE -> YIELD", .v = dy_str, .col = chart.col_weight },
            .{ .k = "BREW RATIO", .v = labels.formatRatio(&rat_b, sel.brewRatioX10()), .col = chart.col_flow },
            .{ .k = "PEAK PRESSURE", .v = self.formatPressure(&pk_b, @as(u32, sel.peak_pressure_bar_x100) * 10), .col = chart.col_pressure },
            .{ .k = "AVG TEMP", .v = self.formatTemp(&tp_b, @as(i32, sel.avg_temp_c_x10) * 10), .col = chart.col_temp },
        };
        for (drows, 0..) |dr, idx| {
            const ry: u16 = 198 + @as(u16, @intCast(idx)) * 46;
            gfx.drawTextStyle(mode, surf, 616, ry + 10, .caption, .text_muted, dr.k);
            gfx.drawTextRightStyle(mode, surf, 1000, ry + 6, .label, dr.col, dr.v);
            gfx.drawHLine(mode, surf, 616, ry + 40, 384, .grid_line, drw);
        }

        // Grind verdict & comparison against previous shot (if any)
        gfx.drawTextStyle(mode, surf, 616, 486, .caption, .text_muted, "GRIND ADVISOR");
        const gv = sel.grind_advice.verdict.label();
        gfx.drawTextRightStyle(mode, surf, 1000, 486, .label, sel.grind_advice.verdict.color(), if (gv.len > 0) gv else "N/A");

        if (self.shot_history.getFromNewest(self.history_selected_idx + 1)) |prev| {
            const dt_ds: i32 = @divTrunc(@as(i32, @intCast(sel.elapsed_ms)) - @as(i32, @intCast(prev.elapsed_ms)), 100);
            const dw_x10: i32 = @as(i32, sel.final_weight_g_x10) - @as(i32, prev.final_weight_g_x10);
            var dt_s_buf: [16]u8 = undefined;
            var dw_s_buf: [16]u8 = undefined;
            var cmp_buf: [56]u8 = undefined;
            const cmp = std.fmt.bufPrint(&cmp_buf, "VS PREV: {s} | {s}", .{
                labels.formatSignedTenths(&dt_s_buf, dt_ds, "s"),
                labels.formatSignedTenths(&dw_s_buf, dw_x10, "g"),
            }) catch "";
            gfx.drawTextStyle(mode, surf, 616, 528, .caption, .text_primary, cmp);
        }
    }
}

fn renderProfileEdit(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    drw: ?gfx.DrwAccel,
) void {
    const prof = self.profile_table[@backingInt(self.selected_profile)];
    if (self.edit_stage_idx >= prof.stage_count) self.edit_stage_idx = 0;

    // Studio sub-header bar (y=52..102)
    const pname = prof.displayName();
    gfx.drawHLine(mode, surf, 0, 102, fb.width, .border, drw);
    gfx.drawTextStyle(mode, surf, 24, 68, .caption, .text_muted, "STUDIO /");
    gfx.drawTextStyle(mode, surf, 96, 61, .heading, .text_primary, pname);
    const cat_x = 96 + gfx.textWidthStyle(.heading, pname) + 12;
    if (cat_x + 74 < layout.pe_profile_rename.x) {
        gfx.drawTextStyle(mode, surf, cat_x, 68, .caption, .dim_text, prof.category.label());
    }

    drawFlatBtn(mode, surf, layout.pe_profile_rename, .panel_alt, .border, self.isFocused(.pe_profile_rename), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_profile_rename, .caption, .text_primary, "RENAME");

    // Mode tabs: STAGES | RECIPE + NEW button
    const stg_act = self.profile_edit_mode == .stages;
    if (self.isFocused(.pe_mode_stages)) gfx.drawRectOutline(mode, surf, layout.pe_mode_stages, 1, .focus_ring, drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_mode_stages, .caption, if (stg_act) .text_primary else .text_muted, "STAGES");
    if (stg_act) gfx.fillRect(mode, surf, .{ .x = layout.pe_mode_stages.x + 12, .y = 100, .w = layout.pe_mode_stages.w - 24, .h = 2 }, .text_primary, drw);

    const ov_act = self.profile_edit_mode == .overview;
    if (self.isFocused(.pe_mode_overview)) gfx.drawRectOutline(mode, surf, layout.pe_mode_overview, 1, .focus_ring, drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_mode_overview, .caption, if (ov_act) .text_primary else .text_muted, "RECIPE");
    if (ov_act) gfx.fillRect(mode, surf, .{ .x = layout.pe_mode_overview.x + 12, .y = 100, .w = layout.pe_mode_overview.w - 24, .h = 2 }, .text_primary, drw);

    drawFlatBtn(mode, surf, layout.pe_profile_new, .panel_alt, .border, self.isFocused(.pe_profile_new), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_profile_new, .caption, .text_primary, "DUPLICATE");

    // Live multi-curve stage preview (Pressure + Flow + PID Temp offset + selected stage highlight)
    chart.renderProfileCurvePreview(
        mode,
        surf,
        layout.pe_preview,
        &prof,
        .pressure_cyan,
        .panel_alt,
        true,
        if (stg_act) @as(?usize, self.edit_stage_idx) else null,
        drw,
    );

    gfx.drawHLine(mode, surf, 0, 488, fb.width, .border, drw);

    if (stg_act) {
        renderProfileEditStages(self, mode, surf, &prof, drw);
    } else {
        renderProfileEditOverview(self, mode, surf, &prof, drw);
    }

    // Shared Studio footer: APPLY | DELETE (custom) / RESET (preset) | BACK
    drawFlatBtn(mode, surf, layout.pe_apply, .text_primary, .text_primary, self.isFocused(.pe_apply), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_apply, .label, .white, "APPLY PROFILE");

    if (prof.is_builtin) {
        drawFlatBtn(mode, surf, layout.pe_profile_del_reset, .panel_alt, .border, self.isFocused(.pe_profile_delete_or_reset), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.pe_profile_del_reset, .label, .text_muted, "RESET DEFAULT");
    } else {
        drawFlatBtn(mode, surf, layout.pe_profile_del_reset, .btn_danger, .fault_red, self.isFocused(.pe_profile_delete_or_reset), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.pe_profile_del_reset, .label, .white, "DELETE PROFILE");
    }

    drawFlatBtn(mode, surf, layout.pe_back, .panel_alt, .border, self.isFocused(.pe_back), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_back, .label, .text_primary, "BACK");
}

fn renderProfileEditStages(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    prof: *const profiles.Profile,
    drw: ?gfx.DrwAccel,
) void {
    const st = prof.stages[self.edit_stage_idx];

    // Stage selector + control/exit/add/delete strip (y=234..282)
    drawFlatBtn(mode, surf, layout.pe_stage_prev, .panel_alt, .border, self.isFocused(.pe_stage_prev), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_prev, .heading, .text_primary, "<");

    var st_hdr: [32]u8 = undefined;
    const sh = std.fmt.bufPrint(&st_hdr, "STAGE {d}/{d} | {s}", .{ self.edit_stage_idx + 1, prof.stage_count, st.phase.shortLabel() }) catch "STAGE";
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 80, .y = 234, .w = 260, .h = 48 }, .label, .text_primary, sh);

    drawFlatBtn(mode, surf, layout.pe_stage_next, .panel_alt, .border, self.isFocused(.pe_stage_next), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_next, .heading, .text_primary, ">");

    var ctrl_buf: [24]u8 = undefined;
    const ctrl_lbl = std.fmt.bufPrint(&ctrl_buf, "LAW: {s}", .{st.control.label()}) catch "LAW";
    drawFlatBtn(mode, surf, layout.pe_stage_ctrl_cycle, .panel_alt, .border, self.isFocused(.pe_stage_ctrl_cycle), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_ctrl_cycle, .caption, if (st.control == .flow) chart.col_flow else if (st.control == .soak) .text_muted else chart.col_pressure, ctrl_lbl);

    var exit_buf: [24]u8 = undefined;
    const exit_lbl = std.fmt.bufPrint(&exit_buf, "EXIT: {s}", .{st.exit_cond.label()}) catch "EXIT";
    drawFlatBtn(mode, surf, layout.pe_stage_exit_cycle, .panel_alt, .border, self.isFocused(.pe_stage_exit_cycle), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_exit_cycle, .caption, .text_primary, exit_lbl);

    drawFlatBtn(mode, surf, layout.pe_stage_add, .panel_alt, .border, self.isFocused(.pe_stage_add), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_add, .caption, if (prof.stage_count < profiles.max_stages) .text_primary else .dim_text, "+ STAGE");

    drawFlatBtn(mode, surf, layout.pe_stage_del, .panel_alt, .border, self.isFocused(.pe_stage_del), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_del, .caption, if (prof.stage_count > 1) .fault_red else .dim_text, "DEL STG");

    gfx.drawHLine(mode, surf, 0, 292, fb.width, .border, drw);
    gfx.drawVLine(mode, surf, 512, 292, 196, .border, drw);
    gfx.drawHLine(mode, surf, 24, 358, 466, .grid_line, drw);
    gfx.drawHLine(mode, surf, 536, 358, 464, .grid_line, drw);
    gfx.drawHLine(mode, surf, 24, 420, 466, .grid_line, drw);
    gfx.drawHLine(mode, surf, 536, 420, 464, .grid_line, drw);

    var b0: [16]u8 = undefined;
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    var b3: [16]u8 = undefined;
    var b4: [16]u8 = undefined;

    // Row 0: Start & End Target (Pressure bar or Flow mL/s or Soak 0)
    const start_lbl = if (st.control == .flow) "START FLOW" else "START BAR";
    const end_lbl = if (st.control == .flow) "END FLOW" else "END BAR";
    const start_val = switch (st.control) {
        .pressure => labels.formatTenths(&b0, @intCast(st.pressure_start_mbar / 100), " bar"),
        .flow => labels.formatTenths(&b0, @intCast(st.flow_start_ml_s_x100 / 10), " mL/s"),
        .soak => "0.0 (SOAK)",
    };
    const end_val = switch (st.control) {
        .pressure => labels.formatTenths(&b1, @intCast(st.pressure_end_mbar / 100), " bar"),
        .flow => labels.formatTenths(&b1, @intCast(st.flow_end_ml_s_x100 / 10), " mL/s"),
        .soak => "0.0 (SOAK)",
    };
    const v_col: fb.ColorId = if (st.control == .flow) chart.col_flow else if (st.control == .soak) .text_muted else chart.col_pressure;

    gfx.drawTextStyle(mode, surf, 24, 320, .caption, .text_muted, start_lbl);
    drawFlatBtn(mode, surf, layout.pe_stage_start_minus, .panel_alt, .border, self.isFocused(.pe_stage_start_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_start_minus, .heading, .text_primary, "-");
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 286, .y = 304, .w = 150, .h = 48 }, .label, v_col, start_val);
    drawFlatBtn(mode, surf, layout.pe_stage_start_plus, .panel_alt, .border, self.isFocused(.pe_stage_start_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_start_plus, .heading, .text_primary, "+");

    gfx.drawTextStyle(mode, surf, 536, 320, .caption, .text_muted, end_lbl);
    drawFlatBtn(mode, surf, layout.pe_stage_end_minus, .panel_alt, .border, self.isFocused(.pe_stage_end_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_end_minus, .heading, .text_primary, "-");
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 790, .y = 304, .w = 156, .h = 48 }, .label, v_col, end_val);
    drawFlatBtn(mode, surf, layout.pe_stage_end_plus, .panel_alt, .border, self.isFocused(.pe_stage_end_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_end_plus, .heading, .text_primary, "+");

    // Row 1: Duration & PID Temp Offset
    gfx.drawTextStyle(mode, surf, 24, 382, .caption, .text_muted, "DURATION");
    drawFlatBtn(mode, surf, layout.pe_stage_dur_minus, .panel_alt, .border, self.isFocused(.pe_stage_dur_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_dur_minus, .heading, .text_primary, "-");
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 286, .y = 366, .w = 150, .h = 48 }, .label, .text_primary, labels.formatIntSuffix(&b2, st.duration_s, " s"));
    drawFlatBtn(mode, surf, layout.pe_stage_dur_plus, .panel_alt, .border, self.isFocused(.pe_stage_dur_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_dur_plus, .heading, .text_primary, "+");

    gfx.drawTextStyle(mode, surf, 536, 382, .caption, .text_muted, "PID TEMP OFFSET");
    drawFlatBtn(mode, surf, layout.pe_stage_temp_minus, .panel_alt, .border, self.isFocused(.pe_stage_temp_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_temp_minus, .heading, .text_primary, "-");
    const td_x10: i32 = @divTrunc(@as(i32, st.temp_delta_c_x100), 10);
    const td_str = labels.formatSignedTenths(&b3, td_x10, "\x7FC");
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 790, .y = 366, .w = 156, .h = 48 }, .label, .temp_coral, td_str);
    drawFlatBtn(mode, surf, layout.pe_stage_temp_plus, .panel_alt, .border, self.isFocused(.pe_stage_temp_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_temp_plus, .heading, .text_primary, "+");

    // Row 2 Left: Dynamic Safety Cap (PRESSURE CAP on Flow stages, FLOW LIMIT CAP on Pressure stages)
    const cap_lbl: []const u8 = switch (st.control) {
        .pressure => "FLOW LIMIT CAP",
        .flow => "PRESSURE CAP",
        .soak => "SOAK VALVE",
    };
    const cap_val: []const u8 = switch (st.control) {
        .pressure => labels.formatTenths(&b4, @intCast(st.flow_limit_ml_s_x100 / 10), " mL/s"),
        .flow => labels.formatTenths(&b4, @intCast(st.pressure_limit_mbar / 100), " bar"),
        .soak => "SEALED",
    };
    const cap_col: fb.ColorId = switch (st.control) {
        .pressure => chart.col_flow,
        .flow => chart.col_pressure,
        .soak => .text_muted,
    };
    gfx.drawTextStyle(mode, surf, 24, 444, .caption, .text_muted, cap_lbl);
    drawFlatBtn(mode, surf, layout.pe_stage_flow_minus, .panel_alt, .border, self.isFocused(.pe_stage_flow_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_flow_minus, .heading, .text_primary, "-");
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 286, .y = 428, .w = 150, .h = 48 }, .label, cap_col, cap_val);
    drawFlatBtn(mode, surf, layout.pe_stage_flow_plus, .panel_alt, .border, self.isFocused(.pe_stage_flow_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_flow_plus, .heading, .text_primary, "+");

    // Row 2 Right: Interactive Stage Exit Target (Weight g / Volume mL / Pressure bar / Time s)
    var b5: [16]u8 = undefined;
    const ex_lbl: []const u8 = switch (st.exit_cond) {
        .time_s => "EXIT TIME",
        .weight_g => "EXIT WEIGHT",
        .volume_ml => "EXIT VOLUME",
        .pressure_ge => "EXIT PRESS >=",
    };
    const ex_val: []const u8 = switch (st.exit_cond) {
        .time_s => labels.formatIntSuffix(&b5, st.duration_s, " s"),
        .weight_g => labels.formatTenths(&b5, if (st.exit_value_x10 > 0) st.exit_value_x10 else prof.target_yield_g_x10, " g"),
        .volume_ml => labels.formatIntSuffix(&b5, if (st.exit_value_x10 > 0) st.exit_value_x10 / 10 else prof.target_volume_ml, " mL"),
        .pressure_ge => labels.formatTenths(&b5, if (st.exit_value_x10 > 0) st.exit_value_x10 else 40, " bar"),
    };
    const ex_col: fb.ColorId = switch (st.exit_cond) {
        .time_s => .text_primary,
        .weight_g => chart.col_weight,
        .volume_ml => chart.col_flow,
        .pressure_ge => chart.col_pressure,
    };
    gfx.drawTextStyle(mode, surf, 536, 444, .caption, .text_muted, ex_lbl);
    drawFlatBtn(mode, surf, layout.pe_stage_exit_minus, .panel_alt, .border, self.isFocused(.pe_stage_exit_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_exit_minus, .heading, .text_primary, "-");
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 790, .y = 428, .w = 156, .h = 48 }, .label, ex_col, ex_val);
    drawFlatBtn(mode, surf, layout.pe_stage_exit_plus, .panel_alt, .border, self.isFocused(.pe_stage_exit_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_exit_plus, .heading, .text_primary, "+");
}

fn renderProfileEditOverview(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    prof: *const profiles.Profile,
    drw: ?gfx.DrwAccel,
) void {
    gfx.drawHLine(mode, surf, 0, 240, fb.width, .border, drw);
    gfx.drawVLine(mode, surf, 512, 240, 248, .border, drw);
    gfx.drawHLine(mode, surf, 24, 318, 466, .grid_line, drw);
    gfx.drawHLine(mode, surf, 536, 318, 464, .grid_line, drw);
    gfx.drawHLine(mode, surf, 24, 396, 466, .grid_line, drw);
    gfx.drawHLine(mode, surf, 536, 396, 464, .grid_line, drw);

    var b0: [16]u8 = undefined;
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    var b3: [16]u8 = undefined;
    var b4: [16]u8 = undefined;

    // Row 0: Brew Temp | Target Yield
    gfx.drawTextStyle(mode, surf, 24, 270, .caption, .text_muted, "BREW TEMP");
    drawFlatBtn(mode, surf, layout.pe_temp_minus, .panel_alt, .border, self.isFocused(.pe_temp_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_temp_minus, .heading, .text_primary, "-");
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 286, .y = 254, .w = 150, .h = 50 }, .heading, .text_primary, self.formatTemp(&b0, prof.brew_temp_c_x100));
    drawFlatBtn(mode, surf, layout.pe_temp_plus, .panel_alt, .border, self.isFocused(.pe_temp_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_temp_plus, .heading, .text_primary, "+");

    const ov_tgt_lbl: []const u8 = switch (prof.stop_mode) {
        .gravimetric => "TARGET WEIGHT",
        .volumetric => "TARGET VOLUME",
        .timed => "TARGET TIME",
        .manual => "TARGET YIELD",
    };
    const ov_tgt_val: []const u8 = switch (prof.stop_mode) {
        .gravimetric, .manual => labels.formatTenths(&b1, prof.target_yield_g_x10, " g"),
        .volumetric => labels.formatIntSuffix(&b1, prof.target_volume_ml, " mL"),
        .timed => labels.formatIntSuffix(&b1, prof.target_time_s, " s"),
    };
    const ov_tgt_col: fb.ColorId = switch (prof.stop_mode) {
        .gravimetric => chart.col_weight,
        .volumetric => chart.col_flow,
        .timed => .text_primary,
        .manual => .text_muted,
    };
    gfx.drawTextStyle(mode, surf, 536, 270, .caption, .text_muted, ov_tgt_lbl);
    drawFlatBtn(mode, surf, layout.pe_yield_minus, .panel_alt, .border, self.isFocused(.pe_yield_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_yield_minus, .heading, .text_primary, "-");
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 790, .y = 254, .w = 156, .h = 50 }, .heading, ov_tgt_col, ov_tgt_val);
    drawFlatBtn(mode, surf, layout.pe_yield_plus, .panel_alt, .border, self.isFocused(.pe_yield_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_yield_plus, .heading, .text_primary, "+");

    // Row 1: Dose | Stop Mode (WEIGHT / VOLUME / MANUAL)
    gfx.drawTextStyle(mode, surf, 24, 348, .caption, .text_muted, "DOSE WEIGHT");
    drawFlatBtn(mode, surf, layout.pe_dose_minus, .panel_alt, .border, self.isFocused(.pe_dose_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_dose_minus, .heading, .text_primary, "-");
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 286, .y = 332, .w = 150, .h = 50 }, .heading, .text_primary, labels.formatTenths(&b2, prof.dose_g_x10, " g"));
    drawFlatBtn(mode, surf, layout.pe_dose_plus, .panel_alt, .border, self.isFocused(.pe_dose_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_dose_plus, .heading, .text_primary, "+");

    gfx.drawTextStyle(mode, surf, 536, 348, .caption, .text_muted, "STOP TRIGGER");
    var sm_buf: [24]u8 = undefined;
    const sm_lbl = std.fmt.bufPrint(&sm_buf, "STOP: {s}", .{prof.stop_mode.label()}) catch "STOP";
    drawFlatBtn(mode, surf, layout.pe_stop_mode_cycle, .panel_alt, .border, self.isFocused(.pe_stop_mode_cycle), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_stop_mode_cycle, .label, .text_primary, sm_lbl);

    // Row 2: Pre-Infuse | Bloom
    gfx.drawTextStyle(mode, surf, 24, 426, .caption, .text_muted, "PRE-INFUSE");
    drawFlatBtn(mode, surf, layout.pe_pi_minus, .panel_alt, .border, self.isFocused(.pe_pi_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_pi_minus, .heading, .text_primary, "-");
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 286, .y = 410, .w = 150, .h = 50 }, .heading, .pressure_cyan, labels.formatIntSuffix(&b3, prof.preinfuse_s, " s"));
    drawFlatBtn(mode, surf, layout.pe_pi_plus, .panel_alt, .border, self.isFocused(.pe_pi_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_pi_plus, .heading, .text_primary, "+");

    gfx.drawTextStyle(mode, surf, 536, 426, .caption, .text_muted, "BLOOM SOAK");
    drawFlatBtn(mode, surf, layout.pe_bloom_minus, .panel_alt, .border, self.isFocused(.pe_bloom_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_bloom_minus, .heading, .text_primary, "-");
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 790, .y = 410, .w = 156, .h = 50 }, .heading, .flow_emerald, labels.formatIntSuffix(&b4, prof.bloom_s, " s"));
    drawFlatBtn(mode, surf, layout.pe_bloom_plus, .panel_alt, .border, self.isFocused(.pe_bloom_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.pe_bloom_plus, .heading, .text_primary, "+");
}

fn renderSettings(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    drw: ?gfx.DrwAccel,
) void {
    gfx.drawHLine(mode, surf, 0, 102, fb.width, .border, drw);
    const subtabs = [_]struct { tab: SettingsTab, cid: ControlId, rect: fb.Rect, lbl: []const u8 }{
        .{ .tab = .schedule, .cid = .set_tab_sched, .rect = layout.set_tab_sched, .lbl = "SCHEDULE" },
        .{ .tab = .machine, .cid = .set_tab_machine, .rect = layout.set_tab_machine, .lbl = "STEAM & CLEAN" },
        .{ .tab = .system, .cid = .set_tab_system, .rect = layout.set_tab_system, .lbl = "SYSTEM" },
    };
    for (subtabs) |st| {
        const active = self.settings_tab == st.tab;
        if (self.isFocused(st.cid)) {
            gfx.drawRectOutline(mode, surf, st.rect, 1, .focus_ring, drw);
        }
        gfx.drawTextCenteredStyle(mode, surf, st.rect, .caption, if (active) .text_primary else .text_muted, st.lbl);
        if (active) {
            gfx.fillRect(mode, surf, .{ .x = st.rect.x + 12, .y = 100, .w = st.rect.w - 24, .h = 2 }, .text_primary, drw);
        }
    }

    gfx.drawVLine(mode, surf, 512, 102, 498, .border, drw);
    gfx.drawHLine(mode, surf, 0, 480, fb.width, .border, drw);

    switch (self.settings_tab) {
        .schedule => renderSettingsSchedule(self, mode, surf, drw),
        .machine => renderSettingsMachine(self, mode, surf, drw),
        .system => renderSettingsSystem(self, mode, surf, drw),
    }
}

fn renderSettingsSchedule(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    drw: ?gfx.DrwAccel,
) void {
    const day_names = [7][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
    const d = self.schedule[self.edit_day];

    drawFlatBtn(mode, surf, layout.sched_day_prev, .panel_alt, .border, self.isFocused(.sched_day_prev), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sched_day_prev, .heading, .text_primary, "<");
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 80, .y = 124, .w = 130, .h = 48 }, .heading, .text_primary, day_names[self.edit_day]);
    drawFlatBtn(mode, surf, layout.sched_day_next, .panel_alt, .border, self.isFocused(.sched_day_next), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sched_day_next, .heading, .text_primary, ">");

    drawFlatBtn(
        mode,
        surf,
        layout.sched_enable,
        if (d.enabled != 0) .ok_bg else .panel_alt,
        if (d.enabled != 0) .ok_green else .border,
        self.isFocused(.sched_enable),
        drw,
    );
    gfx.drawTextCenteredStyle(mode, surf, layout.sched_enable, .caption, if (d.enabled != 0) .ok_green else .text_muted, if (d.enabled != 0) "ON" else "OFF");

    drawFlatBtn(mode, surf, layout.sched_copy_wkday, .panel_alt, .border, self.isFocused(.sched_copy_wkday), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sched_copy_wkday, .caption, .text_primary, "COPY M-F");

    gfx.drawHLine(mode, surf, 24, 192, 464, .grid_line, drw);

    drawFlatBtn(mode, surf, layout.sched_hour_minus, .panel_alt, .border, self.isFocused(.sched_hour_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sched_hour_minus, .caption, .text_primary, "-1H");
    drawFlatBtn(mode, surf, layout.sched_hour_plus, .panel_alt, .border, self.isFocused(.sched_hour_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sched_hour_plus, .caption, .text_primary, "+1H");

    var cbuf: [16]u8 = undefined;
    const wake_str = labels.formatClock(&cbuf, d.hour, d.minute, self.use_12h_clock);
    gfx.drawTextCenteredStyle(
        mode,
        surf,
        .{ .x = 148, .y = 216, .w = 216, .h = 68 },
        if (self.use_12h_clock) .heading else .hero,
        if (d.enabled != 0) .text_primary else .dim_text,
        wake_str,
    );

    drawFlatBtn(mode, surf, layout.sched_min_minus, .panel_alt, .border, self.isFocused(.sched_min_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sched_min_minus, .caption, .text_primary, "-1M");
    drawFlatBtn(mode, surf, layout.sched_min_plus, .panel_alt, .border, self.isFocused(.sched_min_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sched_min_plus, .caption, .text_primary, "+1M");

    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 24, .y = 304, .w = 464, .h = 24 }, .caption, .dim_text, "AUTO-PREHEAT WAKE TIME");

    drawFlatBtn(
        mode,
        surf,
        layout.sched_vacation,
        if (self.vacation_mode) .warn_bg else .panel_alt,
        if (self.vacation_mode) .warn_amber else .border,
        self.isFocused(.sched_vacation),
        drw,
    );
    gfx.drawTextCenteredStyle(mode, surf, layout.sched_vacation, .caption, if (self.vacation_mode) .warn_amber else .text_primary, if (self.vacation_mode) "VACATION: ON" else "VACATION: OFF");

    drawFlatBtn(
        mode,
        surf,
        layout.sched_skip_next,
        if (self.skip_next_wake) .warn_bg else .panel_alt,
        if (self.skip_next_wake) .warn_amber else .border,
        self.isFocused(.sched_skip_next),
        drw,
    );
    gfx.drawTextCenteredStyle(mode, surf, layout.sched_skip_next, .caption, if (self.skip_next_wake) .warn_amber else .text_primary, if (self.skip_next_wake) "SKIP NEXT: ON" else "SKIP NEXT: OFF");

    drawFlatBtn(mode, surf, layout.sched_save, .text_primary, .text_primary, self.isFocused(.sched_save), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sched_save, .label, .white, if (self.schedule_dirty) "SAVE SCHEDULE *" else "SAVE SCHEDULE");

    gfx.drawTextStyle(mode, surf, 536, 128, .caption, .text_muted, "AUTO-SLEEP");
    drawFlatBtn(mode, surf, layout.autosleep_cycle, .panel_alt, .border, self.isFocused(.autosleep_cycle), drw);
    var abuf: [24]u8 = undefined;
    const albl = if (self.auto_sleep_min == 0) "AUTO-SLEEP: OFF" else labels.formatSleepOpt(&abuf, self.auto_sleep_min);
    gfx.drawTextCenteredStyle(mode, surf, layout.autosleep_cycle, .label, .text_primary, albl);

    gfx.drawHLine(mode, surf, 513, 248, 511, .border, drw);

    gfx.drawTextStyle(mode, surf, 536, 272, .caption, .text_muted, "CLOCK & TIMEZONE");
    gfx.drawTextRightStyle(mode, surf, 1000, 272, .caption, .text_primary, tz_presets[self.tz_idx].label);
    var clk_only: [16]u8 = undefined;
    const c_only = labels.formatClock(&clk_only, self.edit_clock_hour, self.edit_clock_min, self.use_12h_clock);
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 536, .y = 304, .w = 464, .h = 60 }, if (self.use_12h_clock) .heading else .hero, .text_primary, c_only);

    drawFlatBtn(mode, surf, layout.clock_hour_plus, .panel_alt, .border, self.isFocused(.clock_hour_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.clock_hour_plus, .label, .text_primary, "+HR");
    drawFlatBtn(mode, surf, layout.clock_min_plus, .panel_alt, .border, self.isFocused(.clock_min_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.clock_min_plus, .label, .text_primary, "+MIN");
    drawFlatBtn(mode, surf, layout.clock_tz_cycle, .panel_alt, .border, self.isFocused(.clock_tz_cycle), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.clock_tz_cycle, .label, .text_primary, tz_presets[self.tz_idx].label);

    drawFlatBtn(mode, surf, layout.clock_save, .panel_alt, .border, self.isFocused(.clock_save), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.clock_save, .label, .text_primary, "SET CLOCK");
}

fn renderSettingsMachine(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    drw: ?gfx.DrwAccel,
) void {
    gfx.drawTextStyle(mode, surf, 24, 128, .caption, .text_muted, "STEAM BOILER TARGET");
    gfx.drawTextRightStyle(mode, surf, 488, 128, .caption, .dim_text, if (self.use_fahrenheit) "275 - 302 \x7FF" else "135 - 150 \x7FC");

    drawFlatBtn(mode, surf, layout.steam_minus, .panel_alt, .border, self.isFocused(.steam_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.steam_minus, .heading, .text_primary, "-");
    var stbuf: [16]u8 = undefined;
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 96, .y = 198, .w = 320, .h = 68 }, .hero, .text_primary, self.formatTemp(&stbuf, self.steam_target_c_x100));
    drawFlatBtn(mode, surf, layout.steam_plus, .panel_alt, .border, self.isFocused(.steam_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.steam_plus, .heading, .text_primary, "+");

    gfx.drawHLine(mode, surf, 0, 310, 512, .border, drw);

    gfx.drawTextStyle(mode, surf, 24, 334, .caption, .text_muted, "BLUETOOTH SCALE");
    const sc_lbl = switch (self.scale.status) {
        .connected => "CONNECTED",
        .scanning => "SCANNING",
        .connecting => "PAIRING",
        .disconnected => "OFFLINE",
    };
    gfx.drawTextRightStyle(mode, surf, 488, 334, .caption, if (self.scale.status == .connected) .ok_green else .text_muted, sc_lbl);

    var dev_buf: [40]u8 = undefined;
    const dev_line = if (self.scale.status == .connected and self.scale.battery_pct > 0)
        (std.fmt.bufPrint(&dev_buf, "{s}  |  {d}%", .{ self.scale.deviceName(), @min(self.scale.battery_pct, 100) }) catch self.scale.deviceName())
    else
        self.scale.deviceName();
    gfx.drawTextStyle(mode, surf, 24, 376, .heading, .text_primary, dev_line);

    drawFlatBtn(mode, surf, layout.ble_pair_btn, .panel_alt, .border, self.isFocused(.ble_pair_toggle), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.ble_pair_btn, .label, .text_primary, if (self.scale.status == .disconnected) "SCAN SCALE" else "DISCONNECT");

    drawFlatBtn(
        mode,
        surf,
        layout.ble_autotare_btn,
        if (self.scale.auto_tare) .ok_bg else .panel_alt,
        if (self.scale.auto_tare) .ok_green else .border,
        self.isFocused(.ble_autotare_toggle),
        drw,
    );
    gfx.drawTextCenteredStyle(mode, surf, layout.ble_autotare_btn, .label, if (self.scale.auto_tare) .ok_green else .text_primary, if (self.scale.auto_tare) "AUTO-TARE: ON" else "AUTO-TARE: OFF");

    gfx.drawTextStyle(mode, surf, 536, 128, .caption, .text_muted, "MAINTENANCE COUNTERS");

    var cnt_buf: [16]u8 = undefined;
    var bf_buf: [16]u8 = undefined;
    var ds_buf: [16]u8 = undefined;
    const c_str = std.fmt.bufPrint(&cnt_buf, "{d}", .{self.total_shots_count}) catch "0";
    const bf_str = std.fmt.bufPrint(&bf_buf, "{d}", .{self.shots_since_backflush}) catch "0";
    const ds_str = std.fmt.bufPrint(&ds_buf, "{d}", .{self.shots_since_descale}) catch "0";

    const stat_rows = [_]struct { lbl: []const u8, val: []const u8, col: fb.ColorId }{
        .{ .lbl = "TOTAL SHOTS", .val = c_str, .col = .text_primary },
        .{ .lbl = "SINCE BACKFLUSH", .val = bf_str, .col = .text_primary },
        .{ .lbl = "SINCE DESCALE", .val = ds_str, .col = if (self.shots_since_descale >= self.descale_interval_shots) .fault_red else .warn_amber },
    };
    for (stat_rows, 0..) |sr, idx| {
        const ry: u16 = 176 + @as(u16, @intCast(idx)) * 78;
        gfx.drawTextStyle(mode, surf, 536, ry + 14, .caption, .text_muted, sr.lbl);
        gfx.drawTextRightStyle(mode, surf, 1000, ry + 8, .heading, sr.col, sr.val);
        gfx.drawHLine(mode, surf, 536, ry + 58, 464, .grid_line, drw);
    }

    drawFlatBtn(mode, surf, layout.maint_backflush_btn, .panel_alt, .border, self.isFocused(.auto_backflush), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.maint_backflush_btn, .label, .text_primary, "BACKFLUSH");

    drawFlatBtn(mode, surf, layout.maint_descale_btn, .panel_alt, .border, self.isFocused(.maint_descale), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.maint_descale_btn, .label, .warn_amber, "DESCALE (58\x7FC)");
}

fn renderSettingsSystem(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    drw: ?gfx.DrwAccel,
) void {
    gfx.drawTextStyle(mode, surf, 24, 124, .caption, .text_muted, "DISPLAY, UNITS & PID");

    drawFlatBtn(mode, surf, layout.sys_unit_btn, .panel_alt, .border, self.isFocused(.sys_unit_toggle), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sys_unit_btn, .caption, .text_primary, if (self.use_fahrenheit) "TEMP: \x7FF" else "TEMP: \x7FC");

    drawFlatBtn(mode, surf, layout.sys_pressure_unit_btn, .panel_alt, .border, self.isFocused(.sys_pressure_unit), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sys_pressure_unit_btn, .caption, .text_primary, if (self.use_psi) "PRESS: PSI" else "PRESS: BAR");

    drawFlatBtn(mode, surf, layout.sys_clock_fmt_btn, .panel_alt, .border, self.isFocused(.sys_clock_fmt), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sys_clock_fmt_btn, .caption, .text_primary, if (self.use_12h_clock) "CLOCK: 12H" else "CLOCK: 24H");

    drawFlatBtn(
        mode,
        surf,
        layout.sys_guest_btn,
        if (self.guest_mode) .text_primary else .panel_alt,
        if (self.guest_mode) .text_primary else .border,
        self.isFocused(.sys_guest_mode),
        drw,
    );
    gfx.drawTextCenteredStyle(mode, surf, layout.sys_guest_btn, .caption, if (self.guest_mode) .white else .text_primary, if (self.guest_mode) "GUEST: ON" else "GUEST: OFF");

    drawFlatBtn(
        mode,
        surf,
        layout.sys_lock_btn,
        if (self.settings_locked) .warn_bg else .panel_alt,
        if (self.settings_locked) .warn_amber else .border,
        self.isFocused(.sys_settings_lock),
        drw,
    );
    gfx.drawTextCenteredStyle(mode, surf, layout.sys_lock_btn, .caption, if (self.settings_locked) .warn_amber else .text_primary, if (self.settings_locked) "LOCK: ON" else "LOCK: OFF");

    drawFlatBtn(
        mode,
        surf,
        layout.sys_beeper_btn,
        if (self.beeper_enabled) .ok_bg else .panel_alt,
        if (self.beeper_enabled) .ok_green else .border,
        self.isFocused(.sys_beeper_toggle),
        drw,
    );
    gfx.drawTextCenteredStyle(mode, surf, layout.sys_beeper_btn, .caption, if (self.beeper_enabled) .ok_green else .text_muted, if (self.beeper_enabled) "BEEPER: ON" else "BEEPER: OFF");

    drawFlatBtn(
        mode,
        surf,
        layout.sys_dim_btn,
        if (self.standby_screensaver_enabled) .ok_bg else .panel_alt,
        if (self.standby_screensaver_enabled) .ok_green else .border,
        self.isFocused(.sys_dim_standby),
        drw,
    );
    gfx.drawTextCenteredStyle(mode, surf, layout.sys_dim_btn, .caption, if (self.standby_screensaver_enabled) .ok_green else .text_primary, if (self.standby_screensaver_enabled) "STANDBY DIM: ON" else "STANDBY DIM: OFF");

    drawFlatBtn(mode, surf, layout.sys_pid_btn, .panel_alt, .border, self.isFocused(.sys_pid_cycle), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sys_pid_btn, .caption, .text_primary, self.pid_profile.label());

    // Brightness stepper (20..100%)
    drawFlatBtn(mode, surf, layout.sys_bright_minus, .panel_alt, .border, self.isFocused(.sys_brightness_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sys_bright_minus, .heading, .text_primary, "-");
    var br_buf: [24]u8 = undefined;
    const br_lbl = std.fmt.bufPrint(&br_buf, "BRIGHTNESS {d}%", .{self.brightness_pct}) catch "BRIGHTNESS";
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 88, .y = 338, .w = 336, .h = 28 }, .caption, .text_primary, br_lbl);
    gfx.drawProgressBar(mode, surf, .{ .x = 96, .y = 372, .w = 320, .h = 10 }, self.brightness_pct, .text_primary, drw);
    drawFlatBtn(mode, surf, layout.sys_bright_plus, .panel_alt, .border, self.isFocused(.sys_brightness_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sys_bright_plus, .heading, .text_primary, "+");

    // Descale interval stepper (50..500 shots)
    drawFlatBtn(mode, surf, layout.sys_descale_int_minus, .panel_alt, .border, self.isFocused(.sys_descale_int_minus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sys_descale_int_minus, .heading, .text_primary, "-");
    var di_buf: [32]u8 = undefined;
    const di_lbl = std.fmt.bufPrint(&di_buf, "DESCALE: {d} SHOTS", .{self.descale_interval_shots}) catch "DESCALE";
    gfx.drawTextCenteredStyle(mode, surf, .{ .x = 88, .y = 400, .w = 336, .h = 52 }, .caption, .text_primary, di_lbl);
    drawFlatBtn(mode, surf, layout.sys_descale_int_plus, .panel_alt, .border, self.isFocused(.sys_descale_int_plus), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.sys_descale_int_plus, .heading, .text_primary, "+");

    gfx.drawTextStyle(mode, surf, 536, 128, .caption, .text_muted, "NETWORK & FIRMWARE");
    const wifi_lbl = if (self.wifi_connected)
        "WI-FI ONLINE"
    else if (self.wifi_status.provisioning_ap)
        "SETUP AP"
    else
        "OFFLINE";
    gfx.drawTextRightStyle(mode, surf, 1000, 128, .caption, if (self.wifi_connected) .ok_green else .warn_amber, wifi_lbl);

    const ota_lbl = switch (self.ota.phase) {
        .idle => "UP TO DATE",
        .checking => "CHECKING...",
        .downloading => "DOWNLOADING",
        .verifying => "VERIFYING",
        .ready_reboot => "REBOOT READY",
        .pending_confirm => "SELF-TEST",
        .failed => "FAILED",
    };
    const ota_col: fb.ColorId = if (self.ota.phase == .failed) .fault_red else if (self.ota.phase == .idle) .ok_green else .text_primary;

    var ip_mqtt_buf: [48]u8 = undefined;
    const ip_mqtt = std.fmt.bufPrint(&ip_mqtt_buf, "{s} | MQTT:{s}", .{
        self.wifi_status.ipSlice(),
        if (self.wifi_status.mqtt_connected) "ON" else "OFF",
    }) catch self.wifi_ip_buf[0..self.wifi_ip_len];

    var fw_buf: [40]u8 = undefined;
    const fw_lbl = std.fmt.bufPrint(&fw_buf, "v{d}.{d}.{d} (Bank {s})", .{
        self.ota.version_major,
        self.ota.version_minor,
        self.ota.version_patch,
        if (self.ota.active_bank == 0) "A" else "B",
    }) catch "v1.0.0 (Bank A)";

    const spec_rows = [_]struct { k: []const u8, v: []const u8, col: fb.ColorId }{
        .{ .k = "WEB UI", .v = "http://ra8-espresso.local", .col = .text_primary },
        .{ .k = "IP / MQTT", .v = ip_mqtt, .col = .text_primary },
        .{ .k = "FIRMWARE", .v = fw_lbl, .col = .text_primary },
        .{ .k = "OTA STATUS", .v = ota_lbl, .col = ota_col },
    };
    for (spec_rows, 0..) |sr, idx| {
        const ry: u16 = 172 + @as(u16, @intCast(idx)) * 66;
        gfx.drawTextStyle(mode, surf, 536, ry + 12, .caption, .text_muted, sr.k);
        gfx.drawTextRightStyle(mode, surf, 1000, ry + 10, .label, sr.col, sr.v);
        gfx.drawHLine(mode, surf, 536, ry + 50, 464, .grid_line, drw);
    }

    if (self.ota.phase == .downloading or self.ota.phase == .verifying) {
        gfx.drawProgressBar(mode, surf, .{ .x = 536, .y = 446, .w = 464, .h = 12 }, self.ota.progress_pct, .ok_green, drw);
    }

    drawFlatBtn(mode, surf, layout.ota_btn, .panel_alt, .border, self.isFocused(.ota_action), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.ota_btn, .label, .text_primary, "CHECK FOR UPDATES");
}

fn renderModal(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    drw: ?gfx.DrwAccel,
) void {
    surf.dimRect(.{ .x = 0, .y = 0, .w = fb.width, .h = fb.height }, 46, 100);
    if (self.modal == .rename_profile) {
        renderRenameKeyboardModal(self, mode, surf, drw);
        return;
    }
    gfx.fillRect(mode, surf, layout.modal_box, .panel_alt, drw);
    gfx.drawRectOutline(mode, surf, layout.modal_box, 1, .text_primary, drw);

    switch (self.modal) {
        .confirm_backflush => {
            gfx.drawTextCenteredStyle(mode, surf, .{ .x = 212, .y = 186, .w = 600, .h = 34 }, .heading, .text_primary, "START AUTO-BACKFLUSH");
            gfx.drawHLine(mode, surf, 244, 232, 536, .grid_line, drw);
            gfx.drawTextCenteredStyle(mode, surf, .{ .x = 244, .y = 256, .w = 536, .h = 26 }, .body, .text_primary, "Insert blind basket and cleaner tablet.");
            gfx.drawTextCenteredStyle(mode, surf, .{ .x = 244, .y = 290, .w = 536, .h = 24 }, .caption, .text_muted, "5 CYCLES | 10s PRESSURE / 5s VENT");

            drawFlatBtn(mode, surf, layout.modal_confirm, .text_primary, .text_primary, self.isFocused(.modal_confirm), drw);
            gfx.drawTextCenteredStyle(mode, surf, layout.modal_confirm, .label, .white, "START");
        },
        .confirm_descale => {
            gfx.drawTextCenteredStyle(mode, surf, .{ .x = 212, .y = 186, .w = 600, .h = 34 }, .heading, .text_primary, "START DESCALE CYCLE");
            gfx.drawHLine(mode, surf, 244, 232, 536, .grid_line, drw);
            gfx.drawTextCenteredStyle(mode, surf, .{ .x = 244, .y = 256, .w = 536, .h = 26 }, .body, .text_primary, "Fill water tank with descaler solution.");
            gfx.drawTextCenteredStyle(mode, surf, .{ .x = 244, .y = 290, .w = 536, .h = 24 }, .caption, .text_muted, "58\x7FC SOAK + GROUP RINSE");

            drawFlatBtn(mode, surf, layout.modal_confirm, .text_primary, .text_primary, self.isFocused(.modal_confirm), drw);
            gfx.drawTextCenteredStyle(mode, surf, layout.modal_confirm, .label, .white, "START");
        },
        .confirm_standby => {
            gfx.drawTextCenteredStyle(mode, surf, .{ .x = 212, .y = 186, .w = 600, .h = 34 }, .heading, .text_primary, "ENTER STANDBY");
            gfx.drawHLine(mode, surf, 244, 232, 536, .grid_line, drw);
            gfx.drawTextCenteredStyle(mode, surf, .{ .x = 244, .y = 266, .w = 536, .h = 26 }, .body, .text_primary, "Turn boiler heater OFF and dim display?");

            drawFlatBtn(mode, surf, layout.modal_confirm, .text_primary, .text_primary, self.isFocused(.modal_confirm), drw);
            gfx.drawTextCenteredStyle(mode, surf, layout.modal_confirm, .label, .white, "STANDBY");
        },
        .confirm_delete_profile => {
            const pname = self.profile_table[@backingInt(self.selected_profile)].displayName();
            gfx.drawTextCenteredStyle(mode, surf, .{ .x = 212, .y = 186, .w = 600, .h = 34 }, .heading, .fault_red, "DELETE CUSTOM PROFILE");
            gfx.drawHLine(mode, surf, 244, 232, 536, .grid_line, drw);
            var dbuf: [48]u8 = undefined;
            const dmsg = std.fmt.bufPrint(&dbuf, "Delete \"{s}\" permanently?", .{pname}) catch "Delete custom profile?";
            gfx.drawTextCenteredStyle(mode, surf, .{ .x = 244, .y = 264, .w = 536, .h = 26 }, .body, .text_primary, dmsg);

            drawFlatBtn(mode, surf, layout.modal_confirm, .btn_danger, .fault_red, self.isFocused(.modal_confirm), drw);
            gfx.drawTextCenteredStyle(mode, surf, layout.modal_confirm, .label, .white, "DELETE");
        },
        .rename_profile, .none => {},
    }

    drawFlatBtn(mode, surf, layout.modal_cancel, .bg, .border, self.isFocused(.modal_cancel), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.modal_cancel, .label, .text_primary, "CANCEL");
}

fn renderRenameKeyboardModal(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    drw: ?gfx.DrwAccel,
) void {
    gfx.fillRect(mode, surf, layout.kb_box, .bg, drw);
    gfx.drawRectOutline(mode, surf, layout.kb_box, 1, .text_primary, drw);

    gfx.drawTextStyle(mode, surf, 60, 56, .caption, .text_muted, "RENAME PROFILE");
    var cnt_buf: [16]u8 = undefined;
    const cnt_str = std.fmt.bufPrint(&cnt_buf, "{d} / {d}", .{ self.kb_len, profiles.max_name_len }) catch "";
    gfx.drawTextRightStyle(mode, surf, 964, 56, .caption, .text_muted, cnt_str);

    // Input field with solid caret
    gfx.fillRect(mode, surf, layout.kb_input, .panel_alt, drw);
    gfx.drawRectOutline(mode, surf, layout.kb_input, 1, .text_primary, drw);
    const draft = self.kbDraft();
    if (draft.len > 0) {
        gfx.drawTextStyle(mode, surf, layout.kb_input.x + 18, layout.kb_input.y + 14, .heading, .text_primary, draft);
    } else {
        gfx.drawTextStyle(mode, surf, layout.kb_input.x + 18, layout.kb_input.y + 18, .body, .dim_text, "Enter profile name...");
    }
    const caret_x: u16 = layout.kb_input.x + 18 + gfx.textWidthStyle(.heading, draft) + 4;
    if (caret_x + 4 < layout.kb_input.right()) {
        gfx.fillRect(mode, surf, .{ .x = caret_x, .y = layout.kb_input.y + 12, .w = 2, .h = 32 }, .text_primary, drw);
    }

    // Tactile keycap rows (1-0, QWERTY, ASDF, Shift/ZXCV/-/)
    for (layout.kb_keys) |k| {
        const is_shift = k.code == layout.kb_key_shift;
        const fill_c: fb.ColorId = if (is_shift and self.kb_shift) .text_primary else .panel_alt;
        const txt_c: fb.ColorId = if (is_shift and self.kb_shift) .white else .text_primary;
        drawFlatBtn(mode, surf, k.rect, fill_c, if (is_shift and self.kb_shift) .text_primary else .border, false, drw);

        var lbuf: [2]u8 = undefined;
        const lbl: []const u8 = if (!is_shift and k.code >= 'A' and k.code <= 'Z' and !self.kb_shift) blk: {
            lbuf[0] = k.code + ('a' - 'A');
            break :blk lbuf[0..1];
        } else k.label;
        gfx.drawTextCenteredStyle(mode, surf, k.rect, .label, txt_c, lbl);
    }

    // Bottom action bar: CLEAR | SPACE | BKSP | CANCEL | SAVE
    drawFlatBtn(mode, surf, layout.kb_clear, .panel, .border, false, drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.kb_clear, .caption, .text_muted, "CLEAR");

    drawFlatBtn(mode, surf, layout.kb_space, .panel_alt, .border, false, drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.kb_space, .caption, .text_muted, "SPACE");

    drawFlatBtn(mode, surf, layout.kb_bksp, .panel, .border, false, drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.kb_bksp, .caption, .text_primary, "BKSP");

    drawFlatBtn(mode, surf, layout.kb_cancel, .panel_alt, .border, self.isFocused(.modal_cancel), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.kb_cancel, .label, .text_primary, "CANCEL");

    drawFlatBtn(mode, surf, layout.kb_save, .text_primary, .text_primary, self.isFocused(.modal_confirm), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.kb_save, .label, .white, "SAVE");
}

fn renderMaintenanceOverlay(
    self: *Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    mach_mode: ipc.MachineMode,
    drw: ?gfx.DrwAccel,
) void {
    surf.dimRect(.{ .x = 0, .y = 0, .w = fb.width, .h = fb.height }, 46, 100);
    gfx.fillRect(mode, surf, layout.modal_box, .panel_alt, drw);
    gfx.drawRectOutline(mode, surf, layout.modal_box, 1, .warn_amber, drw);
    if (mach_mode == .backflush) {
        gfx.drawTextCenteredStyle(mode, surf, .{ .x = 212, .y = 176, .w = 600, .h = 34 }, .heading, .warn_amber, "BACKFLUSH RUNNING");
        var cbuf: [32]u8 = undefined;
        const cyc_str = labels.formatCycle(&cbuf, self.backflush_ctrl.current_cycle, self.backflush_ctrl.cfg.total_cycles);
        gfx.drawTextCenteredStyle(mode, surf, .{ .x = 212, .y = 220, .w = 600, .h = 28 }, .label, .text_primary, cyc_str);
        gfx.drawTextCenteredStyle(mode, surf, .{ .x = 212, .y = 256, .w = 600, .h = 24 }, .caption, .text_muted, self.backflush_ctrl.phase.label());
        gfx.drawProgressBar(mode, surf, .{ .x = 252, .y = 300, .w = 520, .h = 16 }, self.backflush_ctrl.progressPercent(), .text_primary, drw);
    } else {
        gfx.drawTextCenteredStyle(mode, surf, .{ .x = 212, .y = 176, .w = 600, .h = 34 }, .heading, .warn_amber, "DESCALE RUNNING (58\x7FC)");
        gfx.drawTextCenteredStyle(mode, surf, .{ .x = 212, .y = 232, .w = 600, .h = 28 }, .body, .text_primary, self.descale_ctrl.phase.label());
        gfx.drawProgressBar(mode, surf, .{ .x = 252, .y = 300, .w = 520, .h = 16 }, self.descale_ctrl.progressPercent(), .pressure_cyan, drw);
    }
    drawFlatBtn(mode, surf, layout.maint_abort, .btn_danger, .fault_red, self.isFocused(.maint_abort), drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.maint_abort, .label, .white, "ABORT");
}

fn renderToast(
    self: *const Dashboard,
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    drw: ?gfx.DrwAccel,
) void {
    const msg = self.toastMessage();
    const col: fb.ColorId = if (self.toast_is_error) .fault_red else .ok_green;
    gfx.fillRect(mode, surf, layout.hint_bar, if (self.toast_is_error) .fault_bg else .ok_bg, drw);
    gfx.drawTextCenteredStyle(mode, surf, layout.hint_bar, .caption, col, msg);
}

fn drawFlatBtn(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    rect: fb.Rect,
    fill_color: fb.ColorId,
    border_color: fb.ColorId,
    focused: bool,
    drw: ?gfx.DrwAccel,
) void {
    gfx.drawRoundedCard(mode, surf, rect, 4, fill_color, border_color, focused, drw);
}

pub fn exportFrameRgb888(
    comptime mode: fb.BufferMode,
    surf: *const fb.Surface(mode),
    out_rgb: []u8,
) void {
    std.debug.assert(out_rgb.len >= fb.pixel_count * 3);
    var y: u16 = 0;
    while (y < fb.height) : (y += 1) {
        const row_start = @as(usize, y) * @as(usize, fb.width) * 3;
        surf.exportScanlineRgb888(y, out_rgb[row_start..][0 .. @as(usize, fb.width) * 3]);
    }
}
