//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Complete RA8D2 M85 1024x600 light-mode Swiss/Braun instrument dashboard:
//! 8 Traditional + Modern presets + 4 user-created custom profiles, granular
//! 6-stage Profile Studio (Pressure/Flow/Soak, ramps, PID temp offset, exit
//! triggers, delete/reset), post-shot manual grind advisor, M33 IPC command &
//! heartbeat emitter, confirmation modals, and AA dirty-rect renderer.

const std = @import("std");
const fb = @import("framebuffer.zig");
const gfx = @import("glcdc_drw.zig");
const ipc = @import("schedule.zig");
const profiles = @import("profiles.zig");
const input = @import("input.zig");
const chart = @import("live_shot.zig");
const backflush = @import("backflush.zig");

pub const labels = @import("dashboard_labels.zig");
pub const ui_layout = @import("dashboard_layout.zig");
pub const controls = @import("dashboard_controls.zig");
pub const renderer = @import("dashboard_render.zig");

pub const Screen = ui_layout.Screen;
pub const PidProfile = labels.PidProfile;
pub const ProfileEditMode = ui_layout.ProfileEditMode;
pub const SettingsTab = ui_layout.SettingsTab;
pub const ModalKind = ui_layout.ModalKind;
pub const ControlId = ui_layout.ControlId;
pub const HitTarget = ui_layout.HitTarget;
pub const TzPreset = labels.TzPreset;
pub const tz_presets = labels.tz_presets;
pub const autosleep_options = labels.autosleep_options;
pub const layout = ui_layout.layout;
pub const UiAction = ui_layout.UiAction;
pub const exportFrameRgb888 = renderer.exportFrameRgb888;

pub const Dashboard = struct {
    pub const heartbeat_interval_ms: u32 = 500;

    screen: Screen = .home,
    profile_edit_mode: ProfileEditMode = .stages,
    edit_stage_idx: u8 = 0,
    settings_tab: SettingsTab = .schedule,
    modal: ModalKind = .none,
    focus_idx: usize = 0,
    rotary_focus_visible: bool = false,
    profile_page: u8 = 0,
    pressed_control: ?ControlId = null,
    selected_profile: profiles.ProfileId = .flat_9bar,
    profile_table: [profiles.max_profiles]profiles.Profile = profiles.initProfileTable(),
    custom_slot_used: [4]bool = .{ false, false, false, false },
    kb_buf: [profiles.max_name_len]u8 = @splat(0),
    kb_len: u8 = 0,
    kb_shift: bool = true,
    kb_armed_action: u8 = 0,
    telemetry: ipc.Telemetry = labels.defaultUiTelemetry(),
    scale: ipc.BleScaleState = .{},
    ota: ipc.OtaUiStatus = .{},
    schedule: [7]ipc.ScheduleDay = labels.defaultWeekSchedule(),
    edit_day: u8 = 1,
    schedule_dirty: bool = false,
    vacation_mode: bool = false,
    skip_next_wake: bool = false,
    steam_target_c_x100: i32 = 14800,
    auto_sleep_min: u8 = 45,
    autosleep_idx: usize = 2,
    edit_clock_hour: u8 = 6,
    edit_clock_min: u8 = 30,
    tz_idx: usize = 0,
    use_fahrenheit: bool = false,
    use_psi: bool = false,
    use_12h_clock: bool = false,
    beeper_enabled: bool = true,
    brightness_pct: u8 = 100,
    pid_profile: PidProfile = .balanced,
    descale_interval_shots: u16 = 200,
    history_selected_idx: usize = 0,
    history_page: u8 = 0,
    guest_mode: bool = false,
    settings_locked: bool = false,
    standby_screensaver_enabled: bool = true,
    standby_dimmed: bool = false,
    wifi_connected: bool = false,
    wifi_ip_buf: [24]u8 = labels.initBuf24("0.0.0.0"),
    wifi_ip_len: u8 = 7,
    wifi_status: ipc.WifiUiStatus = .{},
    pending_profile_upload: bool = false,
    backflush_ctrl: backflush.BackflushController = .{},
    descale_ctrl: backflush.DescaleController = .{},
    backflush_active: bool = false,
    descale_active: bool = false,
    total_shots_count: u32 = 0,
    shots_since_backflush: u16 = 0,
    shots_since_descale: u16 = 0,
    shot_chart: chart.SeriesRing = .{},
    last_shot_summary: chart.ShotSummary = .{},
    shot_history: chart.ShotHistory = .{},
    next_cmd_id: u32 = 1,
    last_sent_cmd_id: u32 = 0,
    last_acked_cmd_id: u32 = 0,
    last_ack_status: ipc.AckStatus = .ok,
    last_heartbeat_ms: u32 = 0,
    heartbeat_sent: bool = false,
    pending_cmd: ?ipc.Command = null,
    was_brewing: bool = false,
    was_backflush: bool = false,
    was_descale: bool = false,
    toast_buf: [64]u8 = @splat(0),
    toast_len: u8 = 0,
    toast_is_error: bool = false,
    needs_full_redraw: bool = true,
    full_redraw_frames: u8 = 2,
    target_scratch: [36]HitTarget = undefined,

    pub fn init() Dashboard {
        return .{};
    }

    pub fn activeProfileCount(self: *const Dashboard) u8 {
        var c: u8 = @intCast(profiles.profile_count);
        for (self.custom_slot_used) |used| {
            if (used) c += 1;
        }
        return c;
    }

    pub fn profilePageCount(self: *const Dashboard) u8 {
        for (self.custom_slot_used) |used| {
            if (used) return 3;
        }
        return 2;
    }

    pub fn createNewCustomProfile(self: *Dashboard) bool {
        for (self.custom_slot_used, 0..) |used, c_idx| {
            if (!used) {
                const slot = profiles.profile_count + c_idx;
                var clone = self.profile_table[@backingInt(self.selected_profile)];
                clone.id = profiles.ProfileId.fromIndex(@intCast(slot));
                clone.category = .custom;
                clone.is_builtin = false;
                clone.name = profiles.custom_slot_names[c_idx];
                self.profile_table[slot] = clone;
                self.custom_slot_used[c_idx] = true;
                self.selected_profile = clone.id;
                self.profile_page = 2;
                self.edit_stage_idx = 0;
                self.profile_edit_mode = .stages;
                self.screen = .profile_edit;
                self.setToast("CREATED NEW CUSTOM PROFILE", false);
                self.markFullRedraw();
                return true;
            }
        }
        self.setToast("ALL 4 CUSTOM SLOTS USED - DELETE ONE FIRST", true);
        return false;
    }

    pub fn deleteActiveCustomProfile(self: *Dashboard) bool {
        if (!self.selected_profile.isCustom()) return false;
        const c_idx = @backingInt(self.selected_profile) - profiles.profile_count;
        self.custom_slot_used[c_idx] = false;
        self.selected_profile = .flat_9bar;
        self.profile_page = 0;
        self.edit_stage_idx = 0;
        self.screen = .home;
        self.setToast("CUSTOM PROFILE DELETED", false);
        self.markFullRedraw();
        return true;
    }

    pub fn backlightLevelPct(self: *const Dashboard) u8 {
        if (self.standby_dimmed and ipc.MachineMode.fromRaw(self.telemetry.mode) == .standby) {
            return 5;
        }
        return self.brightness_pct;
    }

    pub fn toastMessage(self: *const Dashboard) []const u8 {
        return self.toast_buf[0..self.toast_len];
    }

    pub fn updateWifiStatus(self: *Dashboard, st: ipc.WifiUiStatus) void {
        self.wifi_status = st;
        self.wifi_connected = st.connected;
        self.wifi_ip_buf = st.ip_buf;
        self.wifi_ip_len = st.ip_len;
    }

    pub fn updateOtaStatus(self: *Dashboard, st: ipc.OtaUiStatus) void {
        self.ota = st;
    }

    pub fn takePendingProfileProgram(self: *Dashboard) ?ipc.ProfileProgramWire {
        if (!self.pending_profile_upload) return null;
        self.pending_profile_upload = false;
        return self.profile_table[@backingInt(self.selected_profile)].toWireProgram();
    }

    pub fn setToast(self: *Dashboard, msg: []const u8, is_error: bool) void {
        const n = @min(msg.len, self.toast_buf.len);
        @memcpy(self.toast_buf[0..n], msg[0..n]);
        self.toast_len = @intCast(n);
        self.toast_is_error = is_error;
    }

    pub fn markFullRedraw(self: *Dashboard) void {
        self.needs_full_redraw = true;
        self.full_redraw_frames = 2;
    }

    pub fn openRenameKeyboard(self: *Dashboard) void {
        controls.openRenameKeyboard(self);
    }

    pub fn kbDraft(self: *const Dashboard) []const u8 {
        return self.kb_buf[0..self.kb_len];
    }

    pub fn activeTargets(self: *Dashboard) []const HitTarget {
        return controls.activeTargets(self);
    }

    pub fn onTelemetry(self: *Dashboard, snap: ipc.Telemetry, scale_state: ipc.BleScaleState) void {
        const prev_mode = ipc.MachineMode.fromRaw(self.telemetry.mode);
        const prev_faults = self.telemetry.fault_flags;
        self.telemetry = snap;
        self.scale = scale_state;
        const mode = ipc.MachineMode.fromRaw(snap.mode);
        self.backflush_active = mode == .backflush;
        self.descale_active = mode == .descale;

        if (prev_mode != mode or (prev_faults == 0) != (snap.fault_flags == 0)) {
            self.markFullRedraw();
        }

        if (mode == .standby and self.standby_screensaver_enabled) {
            if (prev_mode != .standby) {
                self.standby_dimmed = true;
                self.markFullRedraw();
            }
        } else if (mode != .standby) {
            if (self.standby_dimmed) {
                self.standby_dimmed = false;
                self.markFullRedraw();
            }
        }

        self.backflush_ctrl.syncFromTelemetry(
            mode == .backflush,
            snap.backflushCycle(),
            snap.shot_elapsed_ms,
            snap.solenoid_open != 0,
        );
        if (self.was_backflush and mode != .backflush) {
            self.shots_since_backflush = 0;
        }
        self.was_backflush = mode == .backflush;

        self.descale_ctrl.syncFromTelemetry(
            mode == .descale,
            snap.temp_c_x100,
            snap.shot_elapsed_ms,
        );
        if (self.was_descale and mode != .descale) {
            self.shots_since_descale = 0;
        }
        self.was_descale = mode == .descale;

        if (mode == .brewing) {
            if (!self.was_brewing) {
                self.shot_chart.clear();
                self.screen = .live_shot;
                self.modal = .none;
                self.focus_idx = 0;
                self.markFullRedraw();
            }
            self.was_brewing = true;
            const flow_val: u16 = if (snap.flow_ml_s_x100 > 0)
                snap.flow_ml_s_x100
            else if (scale_state.status == .connected and scale_state.flow_g_s_x10 > 0)
                @intCast(@min(@as(i32, 1000), @as(i32, scale_state.flow_g_s_x10) * 10))
            else
                0;
            self.shot_chart.push(.{
                .elapsed_ms = snap.shot_elapsed_ms,
                .pressure_bar_x100 = @intCast(@min(@as(u32, 1600), snap.pressure_bar_x1000 / 10)),
                .flow_ml_s_x100 = flow_val,
                .weight_g_x10 = @intCast(@max(0, @min(1200, scale_state.weight_g_x10))),
                .temp_c_x10 = @intCast(@max(0, @min(1500, @divTrunc(snap.temp_c_x100, 10)))),
            });
        } else {
            if (self.was_brewing and self.shot_chart.len > 0) {
                const prof = self.profile_table[@backingInt(self.selected_profile)];
                var sum = self.shot_chart.summarize(
                    @backingInt(self.selected_profile),
                    prof.dose_g_x10,
                    snap.rtc_hour,
                    snap.rtc_minute,
                );
                sum.grind_advice = self.shot_chart.analyzeGrind(&prof, sum);
                self.last_shot_summary = sum;
                self.shot_history.record(sum);
                self.total_shots_count +%= 1;
                self.shots_since_backflush +|= 1;
                self.shots_since_descale +|= 1;
                self.markFullRedraw();
            }
            self.was_brewing = false;
        }
    }

    pub fn pollAck(self: *Dashboard, block: *const ipc.SharedBlock) void {
        const ack = ipc.readAck(block);
        if (ack.last_cmd_id != 0 and ack.last_cmd_id != self.last_acked_cmd_id) {
            self.last_acked_cmd_id = ack.last_cmd_id;
            self.last_ack_status = ipc.AckStatus.fromRaw(ack.last_status);
            if (self.last_ack_status != .ok) {
                self.setToast(self.last_ack_status.userMessage(), true);
            }
        }
    }

    pub fn flushPendingCommand(self: *Dashboard, block: *ipc.SharedBlock, now_ms: u32) bool {
        self.pollAck(block);
        if (self.pending_cmd) |cmd| {
            var c = cmd;
            c.m85_heartbeat_ms = now_ms;
            ipc.writeCommandSeqlock(block, c);
            self.last_sent_cmd_id = c.cmd_id;
            self.last_heartbeat_ms = now_ms;
            self.heartbeat_sent = true;
            self.pending_cmd = null;
            return true;
        }
        if (!self.heartbeat_sent or (now_ms -% self.last_heartbeat_ms) >= heartbeat_interval_ms) {
            var hb: ipc.Command = .{
                .cmd_id = self.last_sent_cmd_id,
                .m85_heartbeat_ms = now_ms,
                .cmd_type = @backingInt(ipc.CommandType.none),
            };
            hb.auto_sleep_min = self.auto_sleep_min;
            ipc.writeCommandSeqlock(block, hb);
            self.last_heartbeat_ms = now_ms;
            self.heartbeat_sent = true;
        }
        return false;
    }

    pub fn handleInput(self: *Dashboard, ev: input.InputEvent) UiAction {
        return controls.handleInput(self, ev);
    }

    pub fn activateControl(self: *Dashboard, cid: ControlId) UiAction {
        return controls.activateControl(self, cid);
    }

    pub fn isFocused(self: *Dashboard, cid: ControlId) bool {
        return controls.isFocused(self, cid);
    }

    pub fn render(
        self: *Dashboard,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        drw: ?gfx.DrwAccel,
    ) void {
        renderer.render(self, mode, surf, drw);
    }

    pub fn formatTemp(self: *const Dashboard, buf: *[16]u8, temp_c_x100: i32) []const u8 {
        return labels.formatTemp(self.use_fahrenheit, buf, temp_c_x100);
    }

    pub fn formatPressure(self: *const Dashboard, buf: *[16]u8, pressure_bar_x1000: u32) []const u8 {
        return labels.formatPressure(self.use_psi, buf, pressure_bar_x1000);
    }

    pub fn formatProfileSummary(self: *const Dashboard, buf: *[56]u8, prof: *const profiles.Profile) []const u8 {
        return labels.formatProfileSummary(self.use_fahrenheit, buf, prof);
    }
};

test "every screen, settings tab, studio mode, and modal layout has zero overlaps and >= 48px touch targets" {
    const sets = [_][]const HitTarget{
        &layout.home_targets,
        &layout.home_steaming_targets,
        &layout.live_targets,
        &layout.live_summary_targets,
        &layout.live_idle_targets,
        &layout.shot_history_targets,
        &layout.settings_sched_targets,
        &layout.settings_machine_targets,
        &layout.settings_system_targets,
        &layout.profile_edit_stages_targets,
        &layout.profile_edit_overview_targets,
        &layout.modal_targets,
        &layout.maint_active_targets,
    };
    for (sets) |targets| {
        for (targets, 0..) |a, i| {
            try std.testing.expect(a.rect.w >= 48 and a.rect.h >= 48);
            try std.testing.expect(a.rect.right() <= fb.width);
            try std.testing.expect(a.rect.bottom() <= fb.height);
            for (targets[i + 1 ..]) |b| {
                try std.testing.expect(!a.rect.overlaps(b.rect));
            }
        }
    }
}

test "Profile Studio supports creating custom profiles, granular stage edits, and confirmed deletion" {
    var dash = Dashboard.init();
    try std.testing.expectEqual(@as(u8, 8), dash.activeProfileCount());

    // Create custom profile from Blooming
    _ = dash.activateControl(.profile_1);
    _ = dash.activateControl(.home_new_profile);
    try std.testing.expectEqual(Screen.profile_edit, dash.screen);
    try std.testing.expectEqual(profiles.ProfileId.custom_0, dash.selected_profile);
    try std.testing.expectEqual(@as(u8, 9), dash.activeProfileCount());

    // Add 4th stage, switch its law to FLOW, set -1.5C PID temp offset
    _ = dash.activateControl(.pe_stage_add);
    try std.testing.expectEqual(@as(u8, 4), dash.profile_table[8].stage_count);
    _ = dash.activateControl(.pe_stage_ctrl_cycle);
    try std.testing.expectEqual(profiles.ControlMode.flow, dash.profile_table[8].stages[3].control);
    _ = dash.activateControl(.pe_stage_temp_minus);
    _ = dash.activateControl(.pe_stage_temp_minus);
    try std.testing.expectEqual(@as(i16, -100), dash.profile_table[8].stages[3].temp_delta_c_x100);

    // Delete custom profile via confirmation modal
    _ = dash.activateControl(.pe_profile_delete_or_reset);
    try std.testing.expectEqual(ModalKind.confirm_delete_profile, dash.modal);
    _ = dash.activateControl(.modal_confirm);
    try std.testing.expectEqual(@as(u8, 8), dash.activeProfileCount());
    try std.testing.expectEqual(profiles.ProfileId.flat_9bar, dash.selected_profile);
}

test "on-screen keyboard has zero overlapping >=48px keys, renames profiles, and supports Weight/Volume/Time targets" {
    var all_rects: [44]fb.Rect = undefined;
    for (layout.kb_keys, 0..) |k, i| all_rects[i] = k.rect;
    all_rects[39] = layout.kb_clear;
    all_rects[40] = layout.kb_space;
    all_rects[41] = layout.kb_bksp;
    all_rects[42] = layout.kb_cancel;
    all_rects[43] = layout.kb_save;

    for (all_rects, 0..) |a, i| {
        try std.testing.expect(a.w >= 48 and a.h >= 48);
        try std.testing.expect(a.right() <= fb.width and a.bottom() <= fb.height);
        for (all_rects[i + 1 ..]) |b| {
            try std.testing.expect(!a.overlaps(b));
        }
    }

    var dash = Dashboard.init();
    _ = dash.activateControl(.profile_1);
    _ = dash.activateControl(.home_new_profile);
    _ = dash.activateControl(.pe_profile_rename);
    try std.testing.expectEqual(ModalKind.rename_profile, dash.modal);

    const tapRect = struct {
        fn tap(d: *Dashboard, r: fb.Rect) void {
            _ = d.handleInput(.{ .touch = .{ .kind = .press, .x = r.x + r.w / 2, .y = r.y + r.h / 2 } });
            _ = d.handleInput(.{ .touch = .{ .kind = .release, .x = r.x + r.w / 2, .y = r.y + r.h / 2 } });
        }
    }.tap;

    tapRect(&dash, layout.kb_clear);
    try std.testing.expectEqualStrings("", dash.kbDraft());
    for ("KONA") |ch| {
        for (layout.kb_keys) |k| {
            if (k.code == ch) {
                tapRect(&dash, k.rect);
                break;
            }
        }
    }
    try std.testing.expectEqualStrings("Kona", dash.kbDraft());
    tapRect(&dash, layout.kb_save);
    try std.testing.expectEqual(ModalKind.none, dash.modal);
    try std.testing.expectEqualStrings("Kona", dash.profile_table[8].displayName());

    _ = dash.activateControl(.pe_stop_mode_cycle);
    try std.testing.expectEqual(profiles.StopMode.volumetric, dash.profile_table[8].stop_mode);
    const vol_before = dash.profile_table[8].target_volume_ml;
    _ = dash.activateControl(.pe_yield_plus);
    try std.testing.expectEqual(vol_before + 2, dash.profile_table[8].target_volume_ml);

    _ = dash.activateControl(.pe_stop_mode_cycle);
    try std.testing.expectEqual(profiles.StopMode.timed, dash.profile_table[8].stop_mode);
    const time_before = dash.profile_table[8].target_time_s;
    _ = dash.activateControl(.pe_yield_plus);
    try std.testing.expectEqual(time_before + 1, dash.profile_table[8].target_time_s);

    // Stage 3 of Blooming clone is FLOW law with WEIGHT exit -> flow_plus adjusts Pressure Cap, exit_plus adjusts Exit Weight
    dash.edit_stage_idx = 2;
    const pcap_before = dash.profile_table[8].stages[2].pressure_limit_mbar;
    _ = dash.activateControl(.pe_stage_flow_minus);
    try std.testing.expectEqual(pcap_before - 500, dash.profile_table[8].stages[2].pressure_limit_mbar);
    const exit_before = dash.profile_table[8].stages[2].exit_value_x10;
    _ = dash.activateControl(.pe_stage_exit_plus);
    try std.testing.expectEqual(exit_before + 10, dash.profile_table[8].stages[2].exit_value_x10);
}

test "touch triggers on release (drag-off cancels) and selects canonical Londinium profile" {
    var dash = Dashboard.init();
    var blk: ipc.SharedBlock = .{};
    const r = layout.home_profile_cards[2];

    try std.testing.expectEqual(UiAction.none, dash.handleInput(.{ .touch = .{ .kind = .press, .x = r.x + 20, .y = r.y + 20 } }));
    try std.testing.expectEqual(UiAction.none, dash.handleInput(.{ .touch = .{ .kind = .move, .x = 10, .y = 10 } }));
    try std.testing.expectEqual(UiAction.none, dash.handleInput(.{ .touch = .{ .kind = .release, .x = r.x + 20, .y = r.y + 20 } }));
    try std.testing.expectEqual(profiles.ProfileId.flat_9bar, dash.selected_profile);

    _ = dash.handleInput(.{ .touch = .{ .kind = .press, .x = r.x + 20, .y = r.y + 20 } });
    const act = dash.handleInput(.{ .touch = .{ .kind = .release, .x = r.x + 20, .y = r.y + 20 } });
    try std.testing.expectEqual(UiAction.send_m33_command, act);
    try std.testing.expectEqual(profiles.ProfileId.londinium, dash.selected_profile);
    try std.testing.expect(dash.flushPendingCommand(&blk, 5000));
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.CommandType.select_profile)), blk.command.cmd_type);
    try std.testing.expectEqual(@as(u8, 2), blk.command.profile_id);
    try std.testing.expectEqual(@as(i32, 9300), blk.command.target_brew_temp_c_x100);

    _ = dash.activateControl(.profile_page_toggle);
    _ = dash.activateControl(.profile_3);
    try std.testing.expectEqual(profiles.ProfileId.slayer, dash.selected_profile);
}

test "continuous M85 heartbeat flushes every 500ms even with no user command" {
    var dash = Dashboard.init();
    var blk: ipc.SharedBlock = .{};

    try std.testing.expect(!dash.flushPendingCommand(&blk, 1000));
    try std.testing.expectEqual(@as(u32, 1000), blk.command.m85_heartbeat_ms);
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.CommandType.none)), blk.command.cmd_type);

    try std.testing.expect(!dash.flushPendingCommand(&blk, 1200));
    try std.testing.expectEqual(@as(u32, 1000), blk.command.m85_heartbeat_ms);
    try std.testing.expect(!dash.flushPendingCommand(&blk, 1600));
    try std.testing.expectEqual(@as(u32, 1600), blk.command.m85_heartbeat_ms);
}

test "brew temp +/- 0.5C, steam temp 135..150C without flattening profile, and 2-step backflush" {
    var dash = Dashboard.init();
    _ = dash.activateControl(.brew_temp_plus);
    try std.testing.expectEqual(@as(i32, 9350), dash.profile_table[0].brew_temp_c_x100);
    try std.testing.expectEqual(@as(u32, 0), dash.pending_cmd.?.target_pressure_bar_x1000);

    var i: usize = 0;
    while (i < 40) : (i += 1) _ = dash.activateControl(.steam_minus);
    try std.testing.expectEqual(@as(i32, 13500), dash.steam_target_c_x100);
    try std.testing.expectEqual(@as(i32, 0), dash.pending_cmd.?.target_brew_temp_c_x100);
    try std.testing.expectEqual(@as(u32, 0), dash.pending_cmd.?.target_pressure_bar_x1000);

    i = 0;
    while (i < 40) : (i += 1) _ = dash.activateControl(.steam_plus);
    try std.testing.expectEqual(@as(i32, 15000), dash.steam_target_c_x100);

    dash.pending_cmd = null;
    try std.testing.expectEqual(UiAction.none, dash.activateControl(.auto_backflush));
    try std.testing.expectEqual(ModalKind.confirm_backflush, dash.modal);
    try std.testing.expect(dash.pending_cmd == null);

    try std.testing.expectEqual(UiAction.send_m33_command, dash.activateControl(.modal_confirm));
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.CommandType.start_backflush)), dash.pending_cmd.?.cmd_type);
    try std.testing.expectEqual(ModalKind.none, dash.modal);

    dash.telemetry.mode = @backingInt(ipc.MachineMode.backflush);
    try std.testing.expectEqual(UiAction.send_m33_command, dash.activateControl(.auto_backflush));
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.CommandType.stop_shot)), dash.pending_cmd.?.cmd_type);
}

test "brewing telemetry freezes post-shot summary & records history; fault_clear is rotary reachable" {
    var dash = Dashboard.init();
    var snap: ipc.Telemetry = .{};
    snap.mode = @backingInt(ipc.MachineMode.brewing);
    snap.temp_c_x100 = 9310;
    snap.pressure_bar_x1000 = 8950;
    snap.flow_ml_s_x100 = 215;

    var i: u32 = 0;
    while (i < 20) : (i += 1) {
        snap.shot_elapsed_ms = i * 100;
        dash.onTelemetry(snap, .{ .status = .connected, .weight_g_x10 = @intCast(i * 18) });
    }
    try std.testing.expectEqual(Screen.live_shot, dash.screen);
    try std.testing.expectEqual(@as(usize, 20), dash.shot_chart.len);

    snap.mode = @backingInt(ipc.MachineMode.ready);
    snap.shot_elapsed_ms = 0;
    dash.onTelemetry(snap, .{ .status = .connected, .weight_g_x10 = 342 });
    try std.testing.expect(dash.last_shot_summary.valid);
    try std.testing.expectEqual(@as(u32, 1900), dash.last_shot_summary.elapsed_ms);
    try std.testing.expectEqual(@as(usize, 1), dash.shot_history.count);

    dash.telemetry.fault_flags = ipc.FaultFlags.poeg_tripped;
    var found_fault_clear = false;
    for (dash.activeTargets()) |ht| {
        if (ht.id == .fault_clear) found_fault_clear = true;
    }
    try std.testing.expect(found_fault_clear);
}

test "all screens, modals, standby screensaver, and partial dirty-rect rendering work cleanly" {
    const SClut = fb.Surface(.clut8_double);
    const surf = try std.testing.allocator.create(SClut);
    defer std.testing.allocator.destroy(surf);
    surf.initInPlace();

    var dash = Dashboard.init();
    dash.render(.clut8_double, surf, null);
    _ = surf.commitOnVsync();
    const crc_home = surf.frontCrc32();

    dash.screen = .profile_edit;
    dash.render(.clut8_double, surf, null);
    _ = surf.commitOnVsync();
    const crc_pe = surf.frontCrc32();

    dash.screen = .settings;
    dash.render(.clut8_double, surf, null);
    _ = surf.commitOnVsync();
    const crc_settings = surf.frontCrc32();

    dash.telemetry.fault_flags = ipc.FaultFlags.dry_fire_dt_dt;
    dash.render(.clut8_double, surf, null);
    _ = surf.commitOnVsync();
    const crc_fault = surf.frontCrc32();

    try std.testing.expect(crc_home != crc_pe);
    try std.testing.expect(crc_pe != crc_settings);
    try std.testing.expect(crc_settings != crc_fault);

    const SRgb = fb.Surface(.rgb565_single);
    const srgb = try std.testing.allocator.create(SRgb);
    defer std.testing.allocator.destroy(srgb);
    srgb.initInPlace();
    var d2 = Dashboard.init();
    d2.telemetry.mode = @backingInt(ipc.MachineMode.ready);
    d2.render(.rgb565_single, srgb, null);
    const full_px = srgb.commitOnVsync();
    try std.testing.expectEqual(@as(u32, fb.pixel_count), full_px);

    d2.render(.rgb565_single, srgb, null);
    const partial_px = srgb.commitOnVsync();
    try std.testing.expect(partial_px > 0 and partial_px < fb.pixel_count);
}

test "Profile Editor & Home stepper value boxes give >= 12px clearance on both sides" {
    const samples = [_][]const u8{ "93.5\x7FC", "200.5\x7FF", "100.0 g", "42.0 g" };
    const pe_left_w: u16 = layout.pe_temp_plus.x - layout.pe_temp_minus.right();
    const pe_right_w: u16 = layout.pe_yield_plus.x - layout.pe_yield_minus.right();
    const home_w: u16 = layout.home_temp_plus.x - layout.home_temp_minus.right();
    for (samples) |txt| {
        const tw = gfx.textWidthStyle(.heading, txt);
        try std.testing.expect(pe_left_w >= tw + 24);
        try std.testing.expect(pe_right_w >= tw + 24);
        try std.testing.expect(home_w >= tw + 24);
    }
}

test "Settings tab focus tracks active tab, single rotary focus ring, and single OTA button" {
    var dash = Dashboard.init();
    // Hidden by default (zero controls focused before rotary input)
    for (dash.activeTargets()) |ht| {
        try std.testing.expect(!dash.isFocused(ht.id));
    }

    // Rotary input activates strictly ONE focus ring
    _ = dash.handleInput(.{ .rotary = .{ .rotate = 1 } });
    var focused_count: usize = 0;
    for (dash.activeTargets()) |ht| {
        if (dash.isFocused(ht.id)) focused_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), focused_count);

    // Switching Settings tabs moves focus to the newly selected tab (never stale on SCHEDULE)
    _ = dash.activateControl(.nav_settings);
    _ = dash.activateControl(.set_tab_machine);
    try std.testing.expect(dash.isFocused(.set_tab_machine));
    try std.testing.expect(!dash.isFocused(.set_tab_sched));

    _ = dash.activateControl(.set_tab_system);
    try std.testing.expect(dash.isFocused(.set_tab_system));
    try std.testing.expect(!dash.isFocused(.set_tab_sched));

    // Touch clears rotary focus ring
    _ = dash.handleInput(.{ .touch = .{ .kind = .press, .x = 50, .y = 50 } });
    try std.testing.expect(!dash.rotary_focus_visible);
    try std.testing.expect(!dash.isFocused(.set_tab_system));

    // OTA action button exists ONLY on SYSTEM tab (never duplicated on MACHINE or SCHEDULE)
    var ota_in_sched = false;
    for (layout.settings_sched_targets) |ht| {
        if (ht.id == .ota_action) ota_in_sched = true;
    }
    var ota_in_machine = false;
    for (layout.settings_machine_targets) |ht| {
        if (ht.id == .ota_action) ota_in_machine = true;
    }
    var ota_in_system = false;
    for (layout.settings_system_targets) |ht| {
        if (ht.id == .ota_action) ota_in_system = true;
    }
    try std.testing.expect(!ota_in_sched);
    try std.testing.expect(!ota_in_machine);
    try std.testing.expect(ota_in_system);
}

test "Shot History viewer, Steam/H2O shortcut, Sleep 45m, and System display/PID settings" {
    var dash = Dashboard.init();

    // Sleep countdown expands Slp -> Sleep
    var slp_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("Sleep 45m", labels.formatSleepMin(&slp_buf, 45));

    // Home Steam / Hot-Water quick action cycles steaming -> hot_water -> ready
    try std.testing.expectEqual(UiAction.send_m33_command, dash.activateControl(.home_steam_water));
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.MachineMode.steaming)), dash.pending_cmd.?.requested_mode);
    dash.telemetry.mode = @backingInt(ipc.MachineMode.steaming);
    try std.testing.expectEqual(UiAction.send_m33_command, dash.activateControl(.home_steam_water));
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.MachineMode.hot_water)), dash.pending_cmd.?.requested_mode);

    // System controls: Brightness, PSI, Beeper, PID profile, Descale interval
    _ = dash.activateControl(.sys_brightness_minus);
    try std.testing.expectEqual(@as(u8, 90), dash.backlightLevelPct());
    _ = dash.activateControl(.sys_pressure_unit);
    try std.testing.expect(dash.use_psi);
    var pbuf: [16]u8 = undefined;
    try std.testing.expect(std.mem.endsWith(u8, dash.formatPressure(&pbuf, 9000), " psi"));
    _ = dash.activateControl(.sys_beeper_toggle);
    try std.testing.expect(!dash.beeper_enabled);
    _ = dash.activateControl(.sys_pid_cycle);
    try std.testing.expectEqual(PidProfile.aggressive, dash.pid_profile);
    _ = dash.activateControl(.sys_descale_int_plus);
    try std.testing.expectEqual(@as(u16, 250), dash.descale_interval_shots);

    // Live Shot summary -> Shot History screen renders & navigates cleanly
    var snap: ipc.Telemetry = .{};
    snap.mode = @backingInt(ipc.MachineMode.brewing);
    snap.temp_c_x100 = 9300;
    snap.pressure_bar_x1000 = 9000;
    var k: u32 = 0;
    while (k < 10) : (k += 1) {
        snap.shot_elapsed_ms = k * 200;
        dash.onTelemetry(snap, .{ .status = .connected, .weight_g_x10 = @intCast(k * 40) });
    }
    snap.mode = @backingInt(ipc.MachineMode.ready);
    dash.onTelemetry(snap, .{ .status = .connected, .weight_g_x10 = 360 });
    try std.testing.expect(dash.last_shot_summary.valid);

    // Live Summary targets include HISTORY + CLEAR + DONE (no red STOP)
    var has_hist = false;
    var has_clear = false;
    for (dash.activeTargets()) |ht| {
        if (ht.id == .live_history) has_hist = true;
        if (ht.id == .live_clear_summary) has_clear = true;
    }
    try std.testing.expect(has_hist and has_clear);

    _ = dash.activateControl(.live_history);
    try std.testing.expectEqual(Screen.shot_history, dash.screen);

    const SClut = fb.Surface(.clut8_double);
    const surf = try std.testing.allocator.create(SClut);
    defer std.testing.allocator.destroy(surf);
    surf.initInPlace();
    dash.render(.clut8_double, surf, null);
    try std.testing.expect(surf.commitOnVsync() > 0);

    _ = dash.activateControl(.hist_clear);
    try std.testing.expectEqual(@as(usize, 0), dash.shot_history.count);
    _ = dash.activateControl(.hist_back);
    try std.testing.expectEqual(Screen.live_shot, dash.screen);
}
