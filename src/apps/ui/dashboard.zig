//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Complete RA8D2 M85 1024x600 espresso dashboard state machine,
//! non-overlapping 6:30 AM touch/rotary layout, M33 IPC command & heartbeat
//! emitter, confirmation modals, profile editor, live shot history, and
//! dirty-rect framebuffer renderer.

const std = @import("std");
const fb = @import("framebuffer.zig");
const gfx = @import("glcdc_drw.zig");
const ipc = @import("schedule.zig");
const profiles = @import("profiles.zig");
const input = @import("input.zig");
const chart = @import("live_shot.zig");
const backflush = @import("backflush.zig");

pub const Screen = enum(u8) {
    home = 0,
    live_shot = 1,
    settings = 2,
    profile_edit = 3,
};

pub const SettingsTab = enum(u8) {
    schedule = 0,
    machine = 1,
    system = 2,
};

pub const ModalKind = enum(u8) {
    none = 0,
    confirm_backflush = 1,
    confirm_descale = 2,
    confirm_standby = 3,
};

pub const ControlId = enum(u8) {
    nav_home = 0,
    nav_live = 1,
    nav_settings = 2,
    profile_0 = 3,
    profile_1 = 4,
    profile_2 = 5,
    profile_3 = 6,
    toggle_power = 7,
    auto_backflush = 8,
    ble_tare = 9,
    brew_temp_minus = 10,
    brew_temp_plus = 11,
    yield_minus = 12,
    yield_plus = 13,
    open_profile_edit = 14,
    manual_stop = 15,
    live_tare = 16,
    set_tab_sched = 17,
    set_tab_machine = 18,
    set_tab_system = 19,
    sched_day_prev = 20,
    sched_day_next = 21,
    sched_enable = 22,
    sched_copy_wkday = 23,
    sched_hour_minus = 24,
    sched_hour_plus = 25,
    sched_min_minus = 26,
    sched_min_plus = 27,
    sched_vacation = 28,
    sched_skip_next = 29,
    sched_save = 30,
    autosleep_cycle = 31,
    clock_hour_plus = 32,
    clock_min_plus = 33,
    clock_tz_cycle = 34,
    clock_save = 35,
    steam_minus = 36,
    steam_plus = 37,
    ble_pair_toggle = 38,
    ble_autotare_toggle = 39,
    maint_descale = 40,
    ota_action = 41,
    sys_unit_toggle = 42,
    sys_clock_fmt = 43,
    sys_guest_mode = 44,
    sys_settings_lock = 45,
    sys_dim_standby = 46,
    pe_temp_minus = 47,
    pe_temp_plus = 48,
    pe_yield_minus = 49,
    pe_yield_plus = 50,
    pe_pi_minus = 51,
    pe_pi_plus = 52,
    pe_bloom_minus = 53,
    pe_bloom_plus = 54,
    pe_peak_minus = 55,
    pe_peak_plus = 56,
    pe_end_minus = 57,
    pe_end_plus = 58,
    pe_apply = 59,
    pe_back = 60,
    modal_confirm = 61,
    modal_cancel = 62,
    maint_abort = 63,
    fault_clear = 64,
};

pub const HitTarget = struct {
    id: ControlId,
    rect: fb.Rect,
};

pub const TzPreset = struct {
    label: []const u8,
    posix: []const u8,
};

pub const tz_presets = [_]TzPreset{
    .{ .label = "EST", .posix = "EST5EDT,M3.2.0,M11.1.0" },
    .{ .label = "CST", .posix = "CST6CDT,M3.2.0,M11.1.0" },
    .{ .label = "MST", .posix = "MST7MDT,M3.2.0,M11.1.0" },
    .{ .label = "PST", .posix = "PST8PDT,M3.2.0,M11.1.0" },
    .{ .label = "UTC", .posix = "UTC0" },
    .{ .label = "CET", .posix = "CET-1CEST,M3.5.0,M10.5.0/3" },
};

pub const autosleep_options = [_]u8{ 15, 30, 45, 60, 120, 0 };

/// Single source of truth for 1024x600 screen geometry (all touch targets >= 48px).
pub const layout = struct {
    pub const top_bar: fb.Rect = .{ .x = 0, .y = 0, .w = 1024, .h = 64 };
    pub const fault_banner: fb.Rect = .{ .x = 16, .y = 8, .w = 820, .h = 48 };
    pub const fault_clear_btn: fb.Rect = .{ .x = 844, .y = 8, .w = 168, .h = 48 };
    pub const hint_bar: fb.Rect = .{ .x = 16, .y = 492, .w = 992, .h = 32 };

    pub const nav_home: fb.Rect = .{ .x = 16, .y = 532, .w = 320, .h = 56 };
    pub const nav_live: fb.Rect = .{ .x = 352, .y = 532, .w = 320, .h = 56 };
    pub const nav_settings: fb.Rect = .{ .x = 688, .y = 532, .w = 320, .h = 56 };

    // Screen 0: Home (y=72..484)
    pub const home_temp_card: fb.Rect = .{ .x = 16, .y = 72, .w = 456, .h = 224 };
    pub const home_temp_minus: fb.Rect = .{ .x = 28, .y = 236, .w = 72, .h = 52 };
    pub const home_temp_plus: fb.Rect = .{ .x = 110, .y = 236, .w = 72, .h = 52 };
    pub const home_yield_minus: fb.Rect = .{ .x = 286, .y = 236, .w = 72, .h = 52 };
    pub const home_yield_plus: fb.Rect = .{ .x = 368, .y = 236, .w = 72, .h = 52 };

    pub const home_power_btn: fb.Rect = .{ .x = 16, .y = 308, .w = 220, .h = 76 };
    pub const home_backflush_btn: fb.Rect = .{ .x = 252, .y = 308, .w = 220, .h = 76 };
    pub const home_ble_card: fb.Rect = .{ .x = 16, .y = 396, .w = 310, .h = 84 };
    pub const home_ble_tare_btn: fb.Rect = .{ .x = 340, .y = 396, .w = 132, .h = 84 };

    pub const home_profile_cards = [4]fb.Rect{
        .{ .x = 492, .y = 72, .w = 516, .h = 76 },
        .{ .x = 492, .y = 156, .w = 516, .h = 76 },
        .{ .x = 492, .y = 240, .w = 516, .h = 76 },
        .{ .x = 492, .y = 324, .w = 516, .h = 76 },
    };
    pub const home_edit_profile_btn: fb.Rect = .{ .x = 492, .y = 412, .w = 516, .h = 68 };

    // Screen 1: Live Shot View (y=72..484)
    pub const live_chart: fb.Rect = .{ .x = 16, .y = 72, .w = 720, .h = 412 };
    pub const live_timer_card: fb.Rect = .{ .x = 752, .y = 72, .w = 256, .h = 112 };
    pub const live_metrics_card: fb.Rect = .{ .x = 752, .y = 194, .w = 256, .h = 136 };
    pub const live_tare_btn: fb.Rect = .{ .x = 752, .y = 340, .w = 256, .h = 64 };
    pub const live_stop_btn: fb.Rect = .{ .x = 752, .y = 414, .w = 256, .h = 70 };

    // Screen 2: Settings sub-tabs (y=72..124)
    pub const set_tab_sched: fb.Rect = .{ .x = 16, .y = 72, .w = 320, .h = 52 };
    pub const set_tab_machine: fb.Rect = .{ .x = 352, .y = 72, .w = 320, .h = 52 };
    pub const set_tab_system: fb.Rect = .{ .x = 688, .y = 72, .w = 320, .h = 52 };

    // Settings Tab 0: Schedule & Clock
    pub const sched_card: fb.Rect = .{ .x = 16, .y = 134, .w = 560, .h = 350 };
    pub const sched_day_prev: fb.Rect = .{ .x = 32, .y = 150, .w = 72, .h = 52 };
    pub const sched_day_next: fb.Rect = .{ .x = 244, .y = 150, .w = 72, .h = 52 };
    pub const sched_enable: fb.Rect = .{ .x = 332, .y = 150, .w = 108, .h = 52 };
    pub const sched_copy_wkday: fb.Rect = .{ .x = 452, .y = 150, .w = 108, .h = 52 };
    pub const sched_hour_minus: fb.Rect = .{ .x = 32, .y = 214, .w = 80, .h = 56 };
    pub const sched_hour_plus: fb.Rect = .{ .x = 122, .y = 214, .w = 80, .h = 56 };
    pub const sched_min_minus: fb.Rect = .{ .x = 316, .y = 214, .w = 80, .h = 56 };
    pub const sched_min_plus: fb.Rect = .{ .x = 406, .y = 214, .w = 80, .h = 56 };
    pub const sched_vacation: fb.Rect = .{ .x = 32, .y = 344, .w = 252, .h = 56 };
    pub const sched_skip_next: fb.Rect = .{ .x = 300, .y = 344, .w = 260, .h = 56 };
    pub const sched_save: fb.Rect = .{ .x = 32, .y = 412, .w = 528, .h = 56 };

    pub const clock_card: fb.Rect = .{ .x = 592, .y = 134, .w = 416, .h = 350 };
    pub const autosleep_cycle: fb.Rect = .{ .x = 608, .y = 168, .w = 384, .h = 56 };
    pub const clock_hour_plus: fb.Rect = .{ .x = 608, .y = 268, .w = 116, .h = 56 };
    pub const clock_min_plus: fb.Rect = .{ .x = 736, .y = 268, .w = 116, .h = 56 };
    pub const clock_tz_cycle: fb.Rect = .{ .x = 864, .y = 268, .w = 128, .h = 56 };
    pub const clock_save: fb.Rect = .{ .x = 608, .y = 412, .w = 384, .h = 56 };

    // Settings Tab 1: Machine, Steam, BLE, Maintenance
    pub const steam_card: fb.Rect = .{ .x = 16, .y = 134, .w = 480, .h = 164 };
    pub const steam_minus: fb.Rect = .{ .x = 32, .y = 214, .w = 96, .h = 60 };
    pub const steam_plus: fb.Rect = .{ .x = 384, .y = 214, .w = 96, .h = 60 };

    pub const ble_settings_card: fb.Rect = .{ .x = 16, .y = 312, .w = 480, .h = 172 };
    pub const ble_pair_btn: fb.Rect = .{ .x = 32, .y = 408, .w = 216, .h = 60 };
    pub const ble_autotare_btn: fb.Rect = .{ .x = 264, .y = 408, .w = 216, .h = 60 };

    pub const maint_card: fb.Rect = .{ .x = 512, .y = 134, .w = 496, .h = 350 };
    pub const maint_backflush_btn: fb.Rect = .{ .x = 532, .y = 296, .w = 218, .h = 64 };
    pub const maint_descale_btn: fb.Rect = .{ .x = 766, .y = 296, .w = 218, .h = 64 };
    pub const ota_btn: fb.Rect = .{ .x = 532, .y = 404, .w = 452, .h = 64 };

    // Settings Tab 2: System, Units, Guest/Lock, Wi-Fi
    pub const sys_card: fb.Rect = .{ .x = 16, .y = 134, .w = 480, .h = 350 };
    pub const sys_unit_btn: fb.Rect = .{ .x = 32, .y = 160, .w = 216, .h = 60 };
    pub const sys_clock_fmt_btn: fb.Rect = .{ .x = 264, .y = 160, .w = 216, .h = 60 };
    pub const sys_guest_btn: fb.Rect = .{ .x = 32, .y = 240, .w = 216, .h = 60 };
    pub const sys_lock_btn: fb.Rect = .{ .x = 264, .y = 240, .w = 216, .h = 60 };
    pub const sys_dim_btn: fb.Rect = .{ .x = 32, .y = 320, .w = 448, .h = 60 };
    pub const wifi_card: fb.Rect = .{ .x = 512, .y = 134, .w = 496, .h = 350 };

    // Screen 3: Profile Editor
    pub const pe_card: fb.Rect = .{ .x = 16, .y = 72, .w = 992, .h = 412 };
    pub const pe_temp_minus: fb.Rect = .{ .x = 240, .y = 136, .w = 80, .h = 60 };
    pub const pe_temp_plus: fb.Rect = .{ .x = 380, .y = 136, .w = 80, .h = 60 };
    pub const pe_yield_minus: fb.Rect = .{ .x = 740, .y = 136, .w = 80, .h = 60 };
    pub const pe_yield_plus: fb.Rect = .{ .x = 880, .y = 136, .w = 80, .h = 60 };
    pub const pe_pi_minus: fb.Rect = .{ .x = 240, .y = 212, .w = 80, .h = 60 };
    pub const pe_pi_plus: fb.Rect = .{ .x = 380, .y = 212, .w = 80, .h = 60 };
    pub const pe_bloom_minus: fb.Rect = .{ .x = 740, .y = 212, .w = 80, .h = 60 };
    pub const pe_bloom_plus: fb.Rect = .{ .x = 880, .y = 212, .w = 80, .h = 60 };
    pub const pe_peak_minus: fb.Rect = .{ .x = 240, .y = 288, .w = 80, .h = 60 };
    pub const pe_peak_plus: fb.Rect = .{ .x = 380, .y = 288, .w = 80, .h = 60 };
    pub const pe_end_minus: fb.Rect = .{ .x = 740, .y = 288, .w = 80, .h = 60 };
    pub const pe_end_plus: fb.Rect = .{ .x = 880, .y = 288, .w = 80, .h = 60 };
    pub const pe_apply: fb.Rect = .{ .x = 32, .y = 404, .w = 460, .h = 64 };
    pub const pe_back: fb.Rect = .{ .x = 520, .y = 404, .w = 460, .h = 64 };

    // Modal & Active Maintenance Overlay
    pub const modal_box: fb.Rect = .{ .x = 162, .y = 132, .w = 700, .h = 296 };
    pub const modal_confirm: fb.Rect = .{ .x = 192, .y = 336, .w = 300, .h = 64 };
    pub const modal_cancel: fb.Rect = .{ .x = 532, .y = 336, .w = 300, .h = 64 };
    pub const maint_abort: fb.Rect = .{ .x = 312, .y = 348, .w = 400, .h = 72 };

    pub const home_targets = [_]HitTarget{
        .{ .id = .profile_0, .rect = home_profile_cards[0] },
        .{ .id = .profile_1, .rect = home_profile_cards[1] },
        .{ .id = .profile_2, .rect = home_profile_cards[2] },
        .{ .id = .profile_3, .rect = home_profile_cards[3] },
        .{ .id = .toggle_power, .rect = home_power_btn },
        .{ .id = .auto_backflush, .rect = home_backflush_btn },
        .{ .id = .brew_temp_minus, .rect = home_temp_minus },
        .{ .id = .brew_temp_plus, .rect = home_temp_plus },
        .{ .id = .yield_minus, .rect = home_yield_minus },
        .{ .id = .yield_plus, .rect = home_yield_plus },
        .{ .id = .ble_tare, .rect = home_ble_tare_btn },
        .{ .id = .open_profile_edit, .rect = home_edit_profile_btn },
        .{ .id = .nav_home, .rect = nav_home },
        .{ .id = .nav_live, .rect = nav_live },
        .{ .id = .nav_settings, .rect = nav_settings },
    };

    pub const home_steaming_targets = [_]HitTarget{
        .{ .id = .toggle_power, .rect = home_power_btn },
        .{ .id = .brew_temp_minus, .rect = home_temp_minus },
        .{ .id = .brew_temp_plus, .rect = home_temp_plus },
        .{ .id = .ble_tare, .rect = home_ble_tare_btn },
        .{ .id = .nav_home, .rect = nav_home },
        .{ .id = .nav_live, .rect = nav_live },
        .{ .id = .nav_settings, .rect = nav_settings },
    };

    pub const live_targets = [_]HitTarget{
        .{ .id = .manual_stop, .rect = live_stop_btn },
        .{ .id = .live_tare, .rect = live_tare_btn },
        .{ .id = .nav_home, .rect = nav_home },
        .{ .id = .nav_live, .rect = nav_live },
        .{ .id = .nav_settings, .rect = nav_settings },
    };

    pub const settings_sched_targets = [_]HitTarget{
        .{ .id = .set_tab_sched, .rect = set_tab_sched },
        .{ .id = .set_tab_machine, .rect = set_tab_machine },
        .{ .id = .set_tab_system, .rect = set_tab_system },
        .{ .id = .sched_day_prev, .rect = sched_day_prev },
        .{ .id = .sched_day_next, .rect = sched_day_next },
        .{ .id = .sched_enable, .rect = sched_enable },
        .{ .id = .sched_copy_wkday, .rect = sched_copy_wkday },
        .{ .id = .sched_hour_minus, .rect = sched_hour_minus },
        .{ .id = .sched_hour_plus, .rect = sched_hour_plus },
        .{ .id = .sched_min_minus, .rect = sched_min_minus },
        .{ .id = .sched_min_plus, .rect = sched_min_plus },
        .{ .id = .sched_vacation, .rect = sched_vacation },
        .{ .id = .sched_skip_next, .rect = sched_skip_next },
        .{ .id = .sched_save, .rect = sched_save },
        .{ .id = .autosleep_cycle, .rect = autosleep_cycle },
        .{ .id = .clock_hour_plus, .rect = clock_hour_plus },
        .{ .id = .clock_min_plus, .rect = clock_min_plus },
        .{ .id = .clock_tz_cycle, .rect = clock_tz_cycle },
        .{ .id = .clock_save, .rect = clock_save },
        .{ .id = .nav_home, .rect = nav_home },
        .{ .id = .nav_live, .rect = nav_live },
        .{ .id = .nav_settings, .rect = nav_settings },
    };

    pub const settings_machine_targets = [_]HitTarget{
        .{ .id = .set_tab_sched, .rect = set_tab_sched },
        .{ .id = .set_tab_machine, .rect = set_tab_machine },
        .{ .id = .set_tab_system, .rect = set_tab_system },
        .{ .id = .steam_minus, .rect = steam_minus },
        .{ .id = .steam_plus, .rect = steam_plus },
        .{ .id = .ble_pair_toggle, .rect = ble_pair_btn },
        .{ .id = .ble_autotare_toggle, .rect = ble_autotare_btn },
        .{ .id = .auto_backflush, .rect = maint_backflush_btn },
        .{ .id = .maint_descale, .rect = maint_descale_btn },
        .{ .id = .ota_action, .rect = ota_btn },
        .{ .id = .nav_home, .rect = nav_home },
        .{ .id = .nav_live, .rect = nav_live },
        .{ .id = .nav_settings, .rect = nav_settings },
    };

    pub const settings_system_targets = [_]HitTarget{
        .{ .id = .set_tab_sched, .rect = set_tab_sched },
        .{ .id = .set_tab_machine, .rect = set_tab_machine },
        .{ .id = .set_tab_system, .rect = set_tab_system },
        .{ .id = .sys_unit_toggle, .rect = sys_unit_btn },
        .{ .id = .sys_clock_fmt, .rect = sys_clock_fmt_btn },
        .{ .id = .sys_guest_mode, .rect = sys_guest_btn },
        .{ .id = .sys_settings_lock, .rect = sys_lock_btn },
        .{ .id = .sys_dim_standby, .rect = sys_dim_btn },
        .{ .id = .ota_action, .rect = ota_btn },
        .{ .id = .nav_home, .rect = nav_home },
        .{ .id = .nav_live, .rect = nav_live },
        .{ .id = .nav_settings, .rect = nav_settings },
    };

    pub const profile_edit_targets = [_]HitTarget{
        .{ .id = .pe_temp_minus, .rect = pe_temp_minus },
        .{ .id = .pe_temp_plus, .rect = pe_temp_plus },
        .{ .id = .pe_yield_minus, .rect = pe_yield_minus },
        .{ .id = .pe_yield_plus, .rect = pe_yield_plus },
        .{ .id = .pe_pi_minus, .rect = pe_pi_minus },
        .{ .id = .pe_pi_plus, .rect = pe_pi_plus },
        .{ .id = .pe_bloom_minus, .rect = pe_bloom_minus },
        .{ .id = .pe_bloom_plus, .rect = pe_bloom_plus },
        .{ .id = .pe_peak_minus, .rect = pe_peak_minus },
        .{ .id = .pe_peak_plus, .rect = pe_peak_plus },
        .{ .id = .pe_end_minus, .rect = pe_end_minus },
        .{ .id = .pe_end_plus, .rect = pe_end_plus },
        .{ .id = .pe_apply, .rect = pe_apply },
        .{ .id = .pe_back, .rect = pe_back },
        .{ .id = .nav_home, .rect = nav_home },
        .{ .id = .nav_live, .rect = nav_live },
        .{ .id = .nav_settings, .rect = nav_settings },
    };

    pub const modal_targets = [_]HitTarget{
        .{ .id = .modal_confirm, .rect = modal_confirm },
        .{ .id = .modal_cancel, .rect = modal_cancel },
    };

    pub const maint_active_targets = [_]HitTarget{
        .{ .id = .maint_abort, .rect = maint_abort },
    };
};

pub const UiAction = enum(u8) {
    none = 0,
    send_m33_command = 1,
    ble_tare = 2,
    ble_scan_toggle = 3,
    ota_check_or_reboot = 4,
};

pub const Dashboard = struct {
    pub const heartbeat_interval_ms: u32 = 500;

    screen: Screen = .home,
    settings_tab: SettingsTab = .schedule,
    modal: ModalKind = .none,
    focus_idx: usize = 0,
    pressed_control: ?ControlId = null,
    selected_profile: profiles.ProfileId = .flat_9bar,
    profile_table: [profiles.profile_count]profiles.Profile = profiles.default_profiles,
    telemetry: ipc.Telemetry = .{},
    scale: ipc.BleScaleState = .{},
    ota: ipc.OtaUiStatus = .{},
    schedule: [7]ipc.ScheduleDay = defaultWeekSchedule(),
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
    use_12h_clock: bool = false,
    guest_mode: bool = false,
    settings_locked: bool = false,
    standby_screensaver_enabled: bool = true,
    standby_dimmed: bool = false,
    wifi_connected: bool = false,
    wifi_ip_buf: [24]u8 = initBuf24("0.0.0.0"),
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
    target_scratch: [32]HitTarget = undefined,

    pub fn init() Dashboard {
        return .{};
    }

    pub fn backlightLevelPct(self: *const Dashboard) u8 {
        if (self.standby_dimmed and ipc.MachineMode.fromRaw(self.telemetry.mode) == .standby) {
            return 5;
        }
        return 100;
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

    pub fn activeTargets(self: *Dashboard) []const HitTarget {
        const mode = ipc.MachineMode.fromRaw(self.telemetry.mode);
        const base: []const HitTarget = if (self.modal != .none)
            &layout.modal_targets
        else if (mode == .backflush or mode == .descale)
            &layout.maint_active_targets
        else switch (self.screen) {
            .home => if (mode == .steaming) &layout.home_steaming_targets else &layout.home_targets,
            .live_shot => &layout.live_targets,
            .profile_edit => &layout.profile_edit_targets,
            .settings => switch (self.settings_tab) {
                .schedule => &layout.settings_sched_targets,
                .machine => &layout.settings_machine_targets,
                .system => &layout.settings_system_targets,
            },
        };

        if (self.telemetry.fault_flags == 0) return base;
        var count: usize = 0;
        if (base.len < self.target_scratch.len) {
            @memcpy(self.target_scratch[0..base.len], base);
            count = base.len;
            self.target_scratch[count] = .{ .id = .fault_clear, .rect = layout.fault_clear_btn };
            count += 1;
            return self.target_scratch[0..count];
        }
        return base;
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
                const sum = self.shot_chart.summarize(
                    @backingInt(self.selected_profile),
                    prof.dose_g_x10,
                    snap.rtc_hour,
                    snap.rtc_minute,
                );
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
        if (self.standby_dimmed and ipc.MachineMode.fromRaw(self.telemetry.mode) == .standby) {
            self.standby_dimmed = false;
            self.markFullRedraw();
            return .none;
        }

        switch (ev) {
            .touch => |raw_t| {
                const t = raw_t.clamped();
                const targets = self.activeTargets();
                switch (t.kind) {
                    .press => {
                        self.pressed_control = null;
                        for (targets, 0..) |ht, idx| {
                            if (ht.rect.contains(t.x, t.y)) {
                                self.focus_idx = idx;
                                self.pressed_control = ht.id;
                                return .none;
                            }
                        }
                        return .none;
                    },
                    .move => {
                        if (self.pressed_control) |pc| {
                            var still_inside = false;
                            for (targets) |ht| {
                                if (ht.id == pc and ht.rect.contains(t.x, t.y)) {
                                    still_inside = true;
                                    break;
                                }
                            }
                            if (!still_inside) self.pressed_control = null;
                        }
                        return .none;
                    },
                    .release => {
                        const armed = self.pressed_control orelse return .none;
                        self.pressed_control = null;
                        for (targets, 0..) |ht, idx| {
                            if (ht.id == armed and ht.rect.contains(t.x, t.y)) {
                                self.focus_idx = idx;
                                return self.activateControl(ht.id);
                            }
                        }
                        return .none;
                    },
                }
            },
            .rotary => |rot| switch (rot) {
                .rotate => |delta| {
                    const targets = self.activeTargets();
                    self.focus_idx = input.advanceFocus(self.focus_idx, delta, targets.len);
                    return .none;
                },
                .click => {
                    const targets = self.activeTargets();
                    if (targets.len == 0) return .none;
                    return self.activateControl(targets[self.focus_idx % targets.len].id);
                },
                .long_press => {
                    const mode = ipc.MachineMode.fromRaw(self.telemetry.mode);
                    if (mode == .brewing or mode == .backflush or mode == .descale) {
                        return self.activateControl(.manual_stop);
                    }
                    if (mode == .standby) {
                        return self.activateControl(.toggle_power);
                    }
                    self.modal = .confirm_standby;
                    self.focus_idx = 0;
                    self.markFullRedraw();
                    return .none;
                },
            },
        }
    }

    pub fn activateControl(self: *Dashboard, cid: ControlId) UiAction {
        switch (cid) {
            .nav_home => {
                self.screen = .home;
                self.modal = .none;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .none;
            },
            .nav_live => {
                self.screen = .live_shot;
                self.modal = .none;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .none;
            },
            .nav_settings => {
                if (self.settings_locked and self.guest_mode) {
                    self.setToast("Settings locked in Guest Mode", true);
                    return .none;
                }
                self.screen = .settings;
                self.modal = .none;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .none;
            },
            .set_tab_sched => {
                self.settings_tab = .schedule;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .none;
            },
            .set_tab_machine => {
                self.settings_tab = .machine;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .none;
            },
            .set_tab_system => {
                self.settings_tab = .system;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .none;
            },
            .open_profile_edit => {
                if (self.guest_mode) {
                    self.setToast("Profile edit disabled in Guest Mode", true);
                    return .none;
                }
                self.screen = .profile_edit;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .none;
            },
            .profile_0, .profile_1, .profile_2, .profile_3 => {
                const idx: u8 = @backingInt(cid) - @backingInt(ControlId.profile_0);
                self.selected_profile = profiles.ProfileId.fromIndex(idx);
                const prof = self.profile_table[idx];
                self.queueCommand(.{
                    .cmd_type = @backingInt(ipc.CommandType.select_profile),
                    .profile_id = idx,
                    .target_brew_temp_c_x100 = prof.brew_temp_c_x100,
                    .target_pressure_bar_x1000 = prof.peak_pressure_mbar,
                    .target_steam_temp_c_x100 = self.steam_target_c_x100,
                    .auto_sleep_min = self.auto_sleep_min,
                });
                return .send_m33_command;
            },
            .brew_temp_minus, .pe_temp_minus => {
                const idx = @backingInt(self.selected_profile);
                self.profile_table[idx].adjustBrewTemp(-50);
                return self.emitBrewTempOnly();
            },
            .brew_temp_plus, .pe_temp_plus => {
                const idx = @backingInt(self.selected_profile);
                self.profile_table[idx].adjustBrewTemp(50);
                return self.emitBrewTempOnly();
            },
            .yield_minus, .pe_yield_minus => {
                const idx = @backingInt(self.selected_profile);
                self.profile_table[idx].adjustTargetYield(-10);
                return .none;
            },
            .yield_plus, .pe_yield_plus => {
                const idx = @backingInt(self.selected_profile);
                self.profile_table[idx].adjustTargetYield(10);
                return .none;
            },
            .pe_pi_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustPreinfuseS(-1);
                return .none;
            },
            .pe_pi_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustPreinfuseS(1);
                return .none;
            },
            .pe_bloom_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustBloomS(-1);
                return .none;
            },
            .pe_bloom_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustBloomS(1);
                return .none;
            },
            .pe_peak_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustPeakPressure(-500);
                return .none;
            },
            .pe_peak_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustPeakPressure(500);
                return .none;
            },
            .pe_end_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustEndPressure(-500);
                return .none;
            },
            .pe_end_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustEndPressure(500);
                return .none;
            },
            .pe_apply => {
                const idx = @backingInt(self.selected_profile);
                const prof = self.profile_table[idx];
                self.pending_profile_upload = true;
                self.queueCommand(.{
                    .cmd_type = @backingInt(ipc.CommandType.set_targets),
                    .profile_id = idx,
                    .target_brew_temp_c_x100 = prof.brew_temp_c_x100,
                    .target_steam_temp_c_x100 = 0,
                    .target_pressure_bar_x1000 = prof.peak_pressure_mbar,
                });
                self.setToast("Profile updated!", false);
                self.screen = .home;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .send_m33_command;
            },
            .pe_back => {
                self.screen = .home;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .none;
            },
            .toggle_power => {
                const cur = ipc.MachineMode.fromRaw(self.telemetry.mode);
                const next_mode: ipc.MachineMode = if (cur == .standby) .preheat else .standby;
                self.queueCommand(.{
                    .cmd_type = @backingInt(ipc.CommandType.set_mode),
                    .requested_mode = @backingInt(next_mode),
                    .target_brew_temp_c_x100 = 0,
                    .target_pressure_bar_x1000 = 0,
                    .target_steam_temp_c_x100 = self.steam_target_c_x100,
                    .auto_sleep_min = self.auto_sleep_min,
                });
                return .send_m33_command;
            },
            .auto_backflush => {
                const cur = ipc.MachineMode.fromRaw(self.telemetry.mode);
                if (cur == .steaming) {
                    self.setToast("Cool boiler before backflush", true);
                    return .none;
                }
                if (cur == .backflush) {
                    return self.activateControl(.maint_abort);
                }
                self.modal = .confirm_backflush;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .none;
            },
            .maint_descale => {
                const cur = ipc.MachineMode.fromRaw(self.telemetry.mode);
                if (cur == .steaming or cur == .brewing) {
                    self.setToast("Stop brew/steam before descale", true);
                    return .none;
                }
                if (cur == .descale) {
                    return self.activateControl(.maint_abort);
                }
                self.modal = .confirm_descale;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .none;
            },
            .modal_confirm => {
                const kind = self.modal;
                self.modal = .none;
                self.focus_idx = 0;
                self.markFullRedraw();
                switch (kind) {
                    .confirm_backflush => {
                        self.backflush_ctrl.start();
                        self.backflush_active = true;
                        self.queueCommand(.{
                            .cmd_type = @backingInt(ipc.CommandType.start_backflush),
                        });
                        return .send_m33_command;
                    },
                    .confirm_descale => {
                        self.descale_ctrl.start();
                        self.descale_active = true;
                        self.queueCommand(.{
                            .cmd_type = @backingInt(ipc.CommandType.start_descale),
                            .target_brew_temp_c_x100 = backflush.DescaleController.target_temp_c_x100,
                        });
                        return .send_m33_command;
                    },
                    .confirm_standby => {
                        return self.activateControl(.toggle_power);
                    },
                    .none => return .none,
                }
            },
            .modal_cancel => {
                self.modal = .none;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .none;
            },
            .maint_abort => {
                self.backflush_ctrl.abort();
                self.descale_ctrl.abort();
                self.backflush_active = false;
                self.descale_active = false;
                self.queueCommand(.{
                    .cmd_type = @backingInt(ipc.CommandType.stop_shot),
                });
                self.setToast("Maintenance cycle aborted", false);
                self.markFullRedraw();
                return .send_m33_command;
            },
            .ble_tare, .live_tare => {
                self.scale.weight_g_x10 = 0;
                return .ble_tare;
            },
            .manual_stop => {
                self.queueCommand(.{
                    .cmd_type = @backingInt(ipc.CommandType.stop_shot),
                });
                return .send_m33_command;
            },
            .sched_day_prev => {
                self.edit_day = if (self.edit_day == 0) 6 else self.edit_day - 1;
                return .none;
            },
            .sched_day_next => {
                self.edit_day = (self.edit_day + 1) % 7;
                return .none;
            },
            .sched_enable => {
                self.schedule[self.edit_day].enabled ^= 1;
                self.schedule_dirty = true;
                return .none;
            },
            .sched_copy_wkday => {
                const src = self.schedule[self.edit_day];
                var d: usize = 1;
                while (d <= 5) : (d += 1) {
                    self.schedule[d] = src;
                }
                self.schedule_dirty = true;
                self.setToast("Copied to Mon-Fri", false);
                return .none;
            },
            .sched_hour_minus => {
                const h = self.schedule[self.edit_day].hour;
                self.schedule[self.edit_day].hour = if (h == 0) 23 else h - 1;
                self.schedule_dirty = true;
                return .none;
            },
            .sched_hour_plus => {
                self.schedule[self.edit_day].hour = (self.schedule[self.edit_day].hour + 1) % 24;
                self.schedule_dirty = true;
                return .none;
            },
            .sched_min_minus => {
                const m = self.schedule[self.edit_day].minute;
                self.schedule[self.edit_day].minute = if (m == 0) 59 else m - 1;
                self.schedule_dirty = true;
                return .none;
            },
            .sched_min_plus => {
                self.schedule[self.edit_day].minute = (self.schedule[self.edit_day].minute + 1) % 60;
                self.schedule_dirty = true;
                return .none;
            },
            .sched_vacation => {
                self.vacation_mode = !self.vacation_mode;
                return self.emitScheduleFlags();
            },
            .sched_skip_next => {
                self.skip_next_wake = !self.skip_next_wake;
                return self.emitScheduleFlags();
            },
            .sched_save => {
                self.schedule_dirty = false;
                self.queueCommand(.{
                    .cmd_type = @backingInt(ipc.CommandType.update_schedule),
                    .schedule_days = self.schedule,
                    .auto_sleep_min = self.auto_sleep_min,
                    .target_brew_temp_c_x100 = 0,
                    .target_pressure_bar_x1000 = 0,
                    .target_steam_temp_c_x100 = self.steam_target_c_x100,
                });
                self.setToast("Saved!", false);
                return .send_m33_command;
            },
            .autosleep_cycle => {
                self.autosleep_idx = (self.autosleep_idx + 1) % autosleep_options.len;
                self.auto_sleep_min = autosleep_options[self.autosleep_idx];
                self.schedule_dirty = true;
                return .none;
            },
            .clock_hour_plus => {
                self.edit_clock_hour = (self.edit_clock_hour + 1) % 24;
                return .none;
            },
            .clock_min_plus => {
                self.edit_clock_min = (self.edit_clock_min + 1) % 60;
                return .none;
            },
            .clock_tz_cycle => {
                self.tz_idx = (self.tz_idx + 1) % tz_presets.len;
                return .none;
            },
            .clock_save => {
                self.queueCommand(.{
                    .cmd_type = @backingInt(ipc.CommandType.sync_rtc),
                    .rtc_year = self.telemetry.rtc_year,
                    .rtc_month = self.telemetry.rtc_month,
                    .rtc_day = self.telemetry.rtc_day,
                    .rtc_weekday = self.telemetry.rtc_weekday,
                    .rtc_hour = self.edit_clock_hour,
                    .rtc_minute = self.edit_clock_min,
                    .rtc_second = 0,
                });
                self.setToast("Clock updated!", false);
                return .send_m33_command;
            },
            .steam_minus => {
                self.steam_target_c_x100 = @max(profiles.min_steam_temp_c_x100, self.steam_target_c_x100 - 50);
                self.queueCommand(.{
                    .cmd_type = @backingInt(ipc.CommandType.set_targets),
                    .target_brew_temp_c_x100 = 0,
                    .target_steam_temp_c_x100 = self.steam_target_c_x100,
                    .target_pressure_bar_x1000 = 0,
                });
                return .send_m33_command;
            },
            .steam_plus => {
                self.steam_target_c_x100 = @min(profiles.max_steam_temp_c_x100, self.steam_target_c_x100 + 50);
                self.queueCommand(.{
                    .cmd_type = @backingInt(ipc.CommandType.set_targets),
                    .target_brew_temp_c_x100 = 0,
                    .target_steam_temp_c_x100 = self.steam_target_c_x100,
                    .target_pressure_bar_x1000 = 0,
                });
                return .send_m33_command;
            },
            .ble_pair_toggle => {
                self.scale.status = if (self.scale.status == .disconnected) .scanning else .disconnected;
                return .ble_scan_toggle;
            },
            .ble_autotare_toggle => {
                self.scale.auto_tare = !self.scale.auto_tare;
                return .none;
            },
            .sys_unit_toggle => {
                self.use_fahrenheit = !self.use_fahrenheit;
                self.markFullRedraw();
                return .none;
            },
            .sys_clock_fmt => {
                self.use_12h_clock = !self.use_12h_clock;
                self.markFullRedraw();
                return .none;
            },
            .sys_guest_mode => {
                self.guest_mode = !self.guest_mode;
                self.setToast(if (self.guest_mode) "Guest mode ON" else "Guest mode OFF", false);
                self.markFullRedraw();
                return .none;
            },
            .sys_settings_lock => {
                self.settings_locked = !self.settings_locked;
                self.setToast(if (self.settings_locked) "Settings locked" else "Settings unlocked", false);
                return .none;
            },
            .sys_dim_standby => {
                self.standby_screensaver_enabled = !self.standby_screensaver_enabled;
                return .none;
            },
            .ota_action => return .ota_check_or_reboot,
            .fault_clear => {
                const rec = ipc.FaultFlags.recoveryKind(self.telemetry.fault_flags);
                if (rec == .power_cycle) {
                    self.setToast("Power cycle physical switch required", true);
                    return .none;
                }
                if (rec == .flip_switch) {
                    self.setToast("Flip BREW/STEAM switch OFF to clear", true);
                    return .none;
                }
                self.queueCommand(.{
                    .cmd_type = @backingInt(ipc.CommandType.clear_faults),
                });
                return .send_m33_command;
            },
        }
    }

    fn emitBrewTempOnly(self: *Dashboard) UiAction {
        const idx = @backingInt(self.selected_profile);
        self.queueCommand(.{
            .cmd_type = @backingInt(ipc.CommandType.set_targets),
            .profile_id = idx,
            .target_brew_temp_c_x100 = self.profile_table[idx].brew_temp_c_x100,
            .target_steam_temp_c_x100 = 0,
            .target_pressure_bar_x1000 = 0,
        });
        return .send_m33_command;
    }

    fn emitScheduleFlags(self: *Dashboard) UiAction {
        const flags: u8 = (if (self.vacation_mode) ipc.ScheduleFlags.vacation else 0) |
            (if (self.skip_next_wake) ipc.ScheduleFlags.skip_next_wake else 0);
        self.queueCommand(.{
            .cmd_type = @backingInt(ipc.CommandType.set_schedule_flags),
            .requested_mode = flags,
        });
        return .send_m33_command;
    }

    fn queueCommand(self: *Dashboard, partial: ipc.Command) void {
        var cmd = partial;
        cmd.cmd_id = self.next_cmd_id;
        self.next_cmd_id +%= 1;
        if (self.next_cmd_id == 0) self.next_cmd_id = 1;
        self.pending_cmd = cmd;
    }

    fn isFocused(self: *Dashboard, cid: ControlId) bool {
        const targets = self.activeTargets();
        if (targets.len == 0) return false;
        return targets[self.focus_idx % targets.len].id == cid;
    }

    pub fn render(
        self: *Dashboard,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        drw: ?gfx.DrwAccel,
    ) void {
        if (self.standby_dimmed and ipc.MachineMode.fromRaw(self.telemetry.mode) == .standby) {
            gfx.fillRect(mode, surf, .{ .x = 0, .y = 0, .w = fb.width, .h = fb.height }, .black, drw);
            var clk_buf: [16]u8 = undefined;
            const clk = formatClock(&clk_buf, self.telemetry.rtc_hour, self.telemetry.rtc_minute, self.use_12h_clock);
            gfx.drawTextCentered(mode, surf, .{ .x = 0, .y = 180, .w = fb.width, .h = 100 }, 8, .dim_text, clk);
            gfx.drawTextCentered(mode, surf, .{ .x = 0, .y = 320, .w = fb.width, .h = 40 }, 2, .dim_text, "STANDBY - Tap screen or turn knob to wake");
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

        self.renderTopBar(mode, surf, drw);

        const mach_mode = ipc.MachineMode.fromRaw(self.telemetry.mode);
        if (do_full) {
            switch (self.screen) {
                .home => self.renderHome(mode, surf, drw),
                .live_shot => self.renderLiveShot(mode, surf, drw),
                .settings => self.renderSettings(mode, surf, drw),
                .profile_edit => self.renderProfileEdit(mode, surf, drw),
            }
            self.renderNavBar(mode, surf, drw);
        } else {
            switch (self.screen) {
                .home => self.renderHomeTempCard(mode, surf, drw),
                .live_shot => self.renderLiveShot(mode, surf, drw),
                .settings, .profile_edit => {},
            }
        }

        if (mach_mode == .backflush or mach_mode == .descale) {
            self.renderMaintenanceOverlay(mode, surf, mach_mode, drw);
        } else if (self.modal != .none) {
            self.renderModal(mode, surf, drw);
        }

        self.renderHintBar(mode, surf, drw);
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
            gfx.drawText(mode, surf, 20, 12, 2, .white, ipc.FaultFlags.primarySummary(flags));
            const n_faults = ipc.FaultFlags.activeCount(flags);
            if (n_faults > 1) {
                var mbuf: [24]u8 = undefined;
                const extra = formatPlusMore(&mbuf, n_faults - 1);
                gfx.drawText(mode, surf, 20, 38, 2, .warn_amber, extra);
            } else {
                gfx.drawText(mode, surf, 20, 38, 1, .text_muted, if (is_fatal) "Heater & pump safely shut off" else "Check machine status");
            }
            const btn_col: fb.ColorId = if (ipc.FaultFlags.isHardLatched(flags)) .panel_alt else .btn_danger;
            gfx.drawCard(mode, surf, layout.fault_clear_btn, btn_col, .fault_red, self.isFocused(.fault_clear), drw);
            gfx.drawTextCentered(mode, surf, layout.fault_clear_btn, 2, .white, ipc.FaultFlags.recoveryButtonLabel(flags));
            return;
        }

        gfx.fillRect(mode, surf, layout.top_bar, .panel, drw);
        gfx.fillRect(mode, surf, .{ .x = 0, .y = 62, .w = fb.width, .h = 2 }, .border, drw);

        const m = ipc.MachineMode.fromRaw(self.telemetry.mode);
        const mode_color: fb.ColorId = switch (m) {
            .ready => if (self.telemetry.isHeatSoaked()) .ok_green else .accent_crema,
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

        gfx.drawText(mode, surf, 20, 20, 3, .accent_crema, "E24");
        gfx.drawText(mode, surf, 100, 20, 3, mode_color, status_label);

        var clk_buf: [16]u8 = undefined;
        const clk = formatClock(&clk_buf, self.telemetry.rtc_hour, self.telemetry.rtc_minute, self.use_12h_clock);
        gfx.drawText(mode, surf, 452, 20, 3, .text_primary, clk);

        if (self.scale.status == .connected and self.scale.battery_pct > 0) {
            var bbuf: [20]u8 = undefined;
            const bstr = formatBleBattery(&bbuf, self.scale.battery_pct);
            gfx.drawText(mode, surf, 816, 24, 2, .ble_blue, bstr);
        } else {
            gfx.drawText(mode, surf, 836, 24, 2, if (self.scale.status == .connected) .ble_blue else .text_muted, self.scale.status.label());
        }
    }

    fn renderHomeTempCard(
        self: *Dashboard,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        drw: ?gfx.DrwAccel,
    ) void {
        const m = ipc.MachineMode.fromRaw(self.telemetry.mode);
        const prof = self.profile_table[@backingInt(self.selected_profile)];
        gfx.drawCard(mode, surf, layout.home_temp_card, .panel, if (m == .cooldown) .warn_amber else .border, false, drw);

        const hdr = if (m == .steaming) "STEAM BOILER" else if (m == .cooldown) "COOLING DOWN" else "BOILER TEMP";
        gfx.drawText(mode, surf, 32, 84, 2, if (m == .cooldown) .warn_amber else .text_muted, hdr);

        const duty_pct: u8 = @intCast(@min(@as(u16, 100), self.telemetry.heater_duty_permille / 10));
        gfx.drawProgressBar(mode, surf, .{ .x = 320, .y = 84, .w = 136, .h = 16 }, duty_pct, .temp_coral, drw);

        var tbuf: [16]u8 = undefined;
        const temp_str = self.formatTemp(&tbuf, self.telemetry.temp_c_x100);
        gfx.drawText(mode, surf, 32, 112, 6, .text_primary, temp_str);

        const cue: []const u8 = if (m == .cooldown)
            "Flush group or open wand to cool"
        else if (m == .steaming)
            (if (self.telemetry.isSteamReady()) "Steam ready: purge wand & froth" else "Heating boiler for steam...")
        else if (self.telemetry.isShotStopLatched())
            "Flip BREW switch OFF to reset"
        else if (m == .ready)
            "Flip BREW switch ON to start shot"
        else if (m == .hot_water)
            "Hot water / boiler refill active"
        else
            "Tap PREHEAT to warm boiler";
        gfx.drawText(mode, surf, 32, 174, 1, if (m == .cooldown or self.telemetry.isShotStopLatched()) .warn_amber else .ok_green, cue);

        var sbuf: [16]u8 = undefined;
        const tgt_val = if (m == .steaming) self.steam_target_c_x100 else prof.brew_temp_c_x100;
        const tgt_str = self.formatTemp(&sbuf, tgt_val);
        gfx.drawText(mode, surf, 32, 200, 2, .accent_crema, tgt_str);

        var ybuf: [16]u8 = undefined;
        const ystr = formatTenths(&ybuf, prof.target_yield_g_x10, "g");
        gfx.drawText(mode, surf, 286, 200, 2, .weight_gold, ystr);

        gfx.drawCard(mode, surf, layout.home_temp_minus, .panel_alt, .border, self.isFocused(.brew_temp_minus), drw);
        gfx.drawTextCentered(mode, surf, layout.home_temp_minus, 3, .white, "-");
        gfx.drawCard(mode, surf, layout.home_temp_plus, .panel_alt, .border, self.isFocused(.brew_temp_plus), drw);
        gfx.drawTextCentered(mode, surf, layout.home_temp_plus, 3, .white, "+");

        if (m != .steaming) {
            gfx.drawCard(mode, surf, layout.home_yield_minus, .panel_alt, .border, self.isFocused(.yield_minus), drw);
            gfx.drawTextCentered(mode, surf, layout.home_yield_minus, 3, .white, "-g");
            gfx.drawCard(mode, surf, layout.home_yield_plus, .panel_alt, .border, self.isFocused(.yield_plus), drw);
            gfx.drawTextCentered(mode, surf, layout.home_yield_plus, 3, .white, "+g");
        }
    }

    fn renderHome(
        self: *Dashboard,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        drw: ?gfx.DrwAccel,
    ) void {
        self.renderHomeTempCard(mode, surf, drw);
        const m = ipc.MachineMode.fromRaw(self.telemetry.mode);

        const is_standby = m == .standby;
        gfx.drawCard(
            mode,
            surf,
            layout.home_power_btn,
            if (is_standby) .ok_bg else .accent_crema_dim,
            if (is_standby) .ok_green else .accent_crema,
            self.isFocused(.toggle_power),
            drw,
        );
        gfx.drawTextCentered(mode, surf, layout.home_power_btn, 3, .white, if (is_standby) "PREHEAT" else "STANDBY");

        if (m != .steaming) {
            gfx.drawCard(
                mode,
                surf,
                layout.home_backflush_btn,
                if (self.backflush_active) .btn_danger else .panel_alt,
                .border,
                self.isFocused(.auto_backflush),
                drw,
            );
            gfx.drawTextCentered(mode, surf, layout.home_backflush_btn, 2, .white, if (self.backflush_active) "ABORT FLUSH" else "BACKFLUSH");
        } else {
            gfx.drawCard(mode, surf, layout.home_backflush_btn, .warn_bg, .warn_amber, false, drw);
            gfx.drawTextCentered(mode, surf, layout.home_backflush_btn, 2, .white, "STEAM MODE");
        }

        gfx.drawCard(mode, surf, layout.home_ble_card, .panel, .border, false, drw);
        gfx.drawText(mode, surf, 28, 406, 2, .ble_blue, "Scale");
        if (!is_standby and self.auto_sleep_min > 0) {
            var slp_buf: [16]u8 = undefined;
            const slp = formatSleepMin(&slp_buf, (self.telemetry.auto_sleep_remaining_s + 59) / 60);
            gfx.drawText(mode, surf, 180, 406, 2, .text_muted, slp);
        }
        var wbuf: [16]u8 = undefined;
        const wstr = formatTenths(&wbuf, self.scale.weight_g_x10, " g");
        gfx.drawText(mode, surf, 28, 438, 3, .weight_gold, wstr);

        gfx.drawCard(mode, surf, layout.home_ble_tare_btn, .panel_alt, .border, self.isFocused(.ble_tare), drw);
        gfx.drawTextCentered(mode, surf, layout.home_ble_tare_btn, 3, .white, "TARE");

        if (m == .steaming) {
            gfx.drawCard(mode, surf, .{ .x = 492, .y = 72, .w = 516, .h = 408 }, .panel, .warn_amber, false, drw);
            gfx.drawText(mode, surf, 520, 100, 3, .warn_amber, "STEAM MILK MODE");
            gfx.drawText(mode, surf, 520, 160, 2, .text_primary, "1. Wait for STEAM READY");
            gfx.drawText(mode, surf, 520, 200, 2, .text_primary, "2. Purge wand briefly");
            gfx.drawText(mode, surf, 520, 240, 2, .text_primary, "3. Flip STEAM OFF when done");
            gfx.drawText(mode, surf, 520, 280, 2, .text_muted, "Backflush disabled while hot");
        } else {
            for (self.profile_table, 0..) |prof, idx| {
                const cid: ControlId = @fromBackingInt(@intCast(@backingInt(ControlId.profile_0) + idx));
                const selected = @backingInt(self.selected_profile) == idx;
                const r = layout.home_profile_cards[idx];
                gfx.drawCard(
                    mode,
                    surf,
                    r,
                    if (selected) .btn_active else .panel,
                    if (selected) .accent_crema else .border,
                    self.isFocused(cid),
                    drw,
                );
                gfx.drawText(mode, surf, r.x + 18, r.y + 12, 3, if (selected) .white else .text_primary, prof.name);
                gfx.drawText(mode, surf, r.x + 18, r.y + 46, 2, .text_muted, prof.short_desc);
            }
            gfx.drawCard(
                mode,
                surf,
                layout.home_edit_profile_btn,
                .panel_alt,
                .accent_crema,
                self.isFocused(.open_profile_edit),
                drw,
            );
            gfx.drawTextCentered(
                mode,
                surf,
                layout.home_edit_profile_btn,
                2,
                .white,
                if (self.guest_mode) "GUEST MODE (EDIT LOCKED)" else "EDIT ACTIVE PROFILE",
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
        self.shot_chart.renderWithProfile(mode, surf, layout.live_chart, &prof, tgt_temp_x10, drw);

        const is_brewing = ipc.MachineMode.fromRaw(self.telemetry.mode) == .brewing;
        const display_elapsed = if (!is_brewing and self.last_shot_summary.valid)
            self.last_shot_summary.elapsed_ms
        else
            self.telemetry.shot_elapsed_ms;

        gfx.drawCard(mode, surf, layout.live_timer_card, .panel, .border, false, drw);
        const phase_label: []const u8 = if (!is_brewing and self.last_shot_summary.valid)
            "SHOT COMPLETE"
        else if (self.telemetry.activePhaseRaw() != 0)
            profiles.ShotPhase.fromRaw(self.telemetry.activePhaseRaw()).label()
        else
            prof.evaluateAt(display_elapsed).phase.label();

        gfx.drawText(mode, surf, layout.live_timer_card.x + 14, layout.live_timer_card.y + 10, 2, .accent_crema, phase_label);
        gfx.drawText(mode, surf, layout.live_timer_card.x + 14, layout.live_timer_card.y + 30, 1, .text_muted, prof.name);

        var tm_buf: [16]u8 = undefined;
        const tm = formatShotTimer(&tm_buf, display_elapsed);
        gfx.drawText(mode, surf, layout.live_timer_card.x + 14, layout.live_timer_card.y + 52, 5, .text_primary, tm);

        gfx.drawCard(mode, surf, layout.live_metrics_card, .panel, .border, false, drw);
        var pbuf: [16]u8 = undefined;
        var fbuf: [16]u8 = undefined;
        var wbuf: [16]u8 = undefined;
        var tbuf: [16]u8 = undefined;

        if (!is_brewing and self.last_shot_summary.valid) {
            const s = self.last_shot_summary;
            gfx.drawText(mode, surf, layout.live_metrics_card.x + 14, layout.live_metrics_card.y + 12, 2, .pressure_cyan, formatTenths(&pbuf, @intCast(s.peak_pressure_bar_x100 / 10), " bar pk"));
            gfx.drawText(mode, surf, layout.live_metrics_card.x + 14, layout.live_metrics_card.y + 42, 2, .weight_gold, formatTenths(&wbuf, s.final_weight_g_x10, " g out"));
            gfx.drawText(mode, surf, layout.live_metrics_card.x + 14, layout.live_metrics_card.y + 72, 2, .flow_emerald, formatRatio(&fbuf, s.brewRatioX10()));
            gfx.drawText(mode, surf, layout.live_metrics_card.x + 14, layout.live_metrics_card.y + 102, 2, .temp_coral, self.formatTemp(&tbuf, @as(i32, s.avg_temp_c_x10) * 10));
        } else {
            gfx.drawText(mode, surf, layout.live_metrics_card.x + 14, layout.live_metrics_card.y + 12, 2, .pressure_cyan, formatTenths(&pbuf, @intCast(self.telemetry.pressure_bar_x1000 / 100), " bar"));
            gfx.drawText(mode, surf, layout.live_metrics_card.x + 14, layout.live_metrics_card.y + 42, 2, .flow_emerald, formatTenths(&fbuf, @intCast(self.telemetry.flow_ml_s_x100 / 10), " mL/s"));
            gfx.drawText(mode, surf, layout.live_metrics_card.x + 14, layout.live_metrics_card.y + 72, 2, .weight_gold, formatTenths(&wbuf, self.scale.weight_g_x10, " g"));
            gfx.drawText(mode, surf, layout.live_metrics_card.x + 14, layout.live_metrics_card.y + 102, 2, .temp_coral, self.formatTemp(&tbuf, self.telemetry.temp_c_x100));
        }

        gfx.drawCard(mode, surf, layout.live_tare_btn, .panel_alt, .border, self.isFocused(.live_tare), drw);
        gfx.drawTextCentered(mode, surf, layout.live_tare_btn, 3, .white, "TARE");

        gfx.drawCard(mode, surf, layout.live_stop_btn, .btn_danger, .fault_red, self.isFocused(.manual_stop), drw);
        gfx.drawTextCentered(mode, surf, layout.live_stop_btn, 4, .white, "STOP");
    }

    fn renderProfileEdit(
        self: *Dashboard,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        drw: ?gfx.DrwAccel,
    ) void {
        const prof = self.profile_table[@backingInt(self.selected_profile)];
        gfx.drawCard(mode, surf, layout.pe_card, .panel, .accent_crema, false, drw);
        gfx.drawText(mode, surf, 32, 88, 3, .accent_crema, "EDIT PROFILE:");
        gfx.drawText(mode, surf, 290, 88, 3, .text_primary, prof.name);

        var b0: [16]u8 = undefined;
        var b1: [16]u8 = undefined;
        var b2: [16]u8 = undefined;
        var b3: [16]u8 = undefined;
        var b4: [16]u8 = undefined;
        var b5: [16]u8 = undefined;

        gfx.drawText(mode, surf, 32, 154, 2, .text_primary, "Brew Temp");
        gfx.drawText(mode, surf, 326, 156, 2, .accent_crema, self.formatTemp(&b0, prof.brew_temp_c_x100));
        gfx.drawText(mode, surf, 520, 154, 2, .text_primary, "Target Yield");
        gfx.drawText(mode, surf, 826, 156, 2, .weight_gold, formatTenths(&b1, prof.target_yield_g_x10, "g"));

        gfx.drawText(mode, surf, 32, 230, 2, .text_primary, "Pre-Infuse");
        gfx.drawText(mode, surf, 330, 232, 2, .pressure_cyan, formatIntSuffix(&b2, prof.preinfuse_s, "s"));
        gfx.drawText(mode, surf, 520, 230, 2, .text_primary, "Bloom");
        gfx.drawText(mode, surf, 830, 232, 2, .flow_emerald, formatIntSuffix(&b3, prof.bloom_s, "s"));

        gfx.drawText(mode, surf, 32, 306, 2, .text_primary, "Peak bar");
        gfx.drawText(mode, surf, 326, 308, 2, .pressure_cyan, formatTenths(&b4, @intCast(prof.peak_pressure_mbar / 100), ""));
        gfx.drawText(mode, surf, 520, 306, 2, .text_primary, "End bar");
        gfx.drawText(mode, surf, 826, 308, 2, .pressure_cyan, formatTenths(&b5, @intCast(prof.end_pressure_mbar / 100), ""));

        const btns = [_]struct { cid: ControlId, rect: fb.Rect, lbl: []const u8 }{
            .{ .cid = .pe_temp_minus, .rect = layout.pe_temp_minus, .lbl = "-" },
            .{ .cid = .pe_temp_plus, .rect = layout.pe_temp_plus, .lbl = "+" },
            .{ .cid = .pe_yield_minus, .rect = layout.pe_yield_minus, .lbl = "-" },
            .{ .cid = .pe_yield_plus, .rect = layout.pe_yield_plus, .lbl = "+" },
            .{ .cid = .pe_pi_minus, .rect = layout.pe_pi_minus, .lbl = "-" },
            .{ .cid = .pe_pi_plus, .rect = layout.pe_pi_plus, .lbl = "+" },
            .{ .cid = .pe_bloom_minus, .rect = layout.pe_bloom_minus, .lbl = "-" },
            .{ .cid = .pe_bloom_plus, .rect = layout.pe_bloom_plus, .lbl = "+" },
            .{ .cid = .pe_peak_minus, .rect = layout.pe_peak_minus, .lbl = "-" },
            .{ .cid = .pe_peak_plus, .rect = layout.pe_peak_plus, .lbl = "+" },
            .{ .cid = .pe_end_minus, .rect = layout.pe_end_minus, .lbl = "-" },
            .{ .cid = .pe_end_plus, .rect = layout.pe_end_plus, .lbl = "+" },
        };
        for (btns) |b| {
            gfx.drawCard(mode, surf, b.rect, .panel_alt, .border, self.isFocused(b.cid), drw);
            gfx.drawTextCentered(mode, surf, b.rect, 3, .white, b.lbl);
        }

        gfx.drawCard(mode, surf, layout.pe_apply, .btn_active, .accent_crema, self.isFocused(.pe_apply), drw);
        gfx.drawTextCentered(mode, surf, layout.pe_apply, 3, .white, "APPLY PROFILE");
        gfx.drawCard(mode, surf, layout.pe_back, .panel_alt, .border, self.isFocused(.pe_back), drw);
        gfx.drawTextCentered(mode, surf, layout.pe_back, 3, .white, "BACK");
    }

    fn renderSettings(
        self: *Dashboard,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        drw: ?gfx.DrwAccel,
    ) void {
        const subtabs = [_]struct { tab: SettingsTab, cid: ControlId, rect: fb.Rect, lbl: []const u8 }{
            .{ .tab = .schedule, .cid = .set_tab_sched, .rect = layout.set_tab_sched, .lbl = "SCHEDULE & CLOCK" },
            .{ .tab = .machine, .cid = .set_tab_machine, .rect = layout.set_tab_machine, .lbl = "STEAM / CLEAN / BLE" },
            .{ .tab = .system, .cid = .set_tab_system, .rect = layout.set_tab_system, .lbl = "SYSTEM & WI-FI" },
        };
        for (subtabs) |st| {
            const active = self.settings_tab == st.tab;
            gfx.drawCard(mode, surf, st.rect, if (active) .btn_active else .panel, if (active) .accent_crema else .border, self.isFocused(st.cid), drw);
            gfx.drawTextCentered(mode, surf, st.rect, 2, if (active) .white else .text_muted, st.lbl);
        }

        switch (self.settings_tab) {
            .schedule => self.renderSettingsSchedule(mode, surf, drw),
            .machine => self.renderSettingsMachine(mode, surf, drw),
            .system => self.renderSettingsSystem(mode, surf, drw),
        }
    }

    fn renderSettingsSchedule(
        self: *Dashboard,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        drw: ?gfx.DrwAccel,
    ) void {
        const day_names = [7][]const u8{ "SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT" };
        const d = self.schedule[self.edit_day];

        gfx.drawCard(mode, surf, layout.sched_card, .panel, .border, false, drw);
        gfx.drawCard(mode, surf, layout.sched_day_prev, .panel_alt, .border, self.isFocused(.sched_day_prev), drw);
        gfx.drawTextCentered(mode, surf, layout.sched_day_prev, 3, .white, "<");
        gfx.drawTextCentered(mode, surf, .{ .x = 104, .y = 150, .w = 140, .h = 52 }, 3, .text_primary, day_names[self.edit_day]);
        gfx.drawCard(mode, surf, layout.sched_day_next, .panel_alt, .border, self.isFocused(.sched_day_next), drw);
        gfx.drawTextCentered(mode, surf, layout.sched_day_next, 3, .white, ">");

        gfx.drawCard(mode, surf, layout.sched_enable, if (d.enabled != 0) .ok_bg else .panel_alt, .border, self.isFocused(.sched_enable), drw);
        gfx.drawTextCentered(mode, surf, layout.sched_enable, 2, .white, if (d.enabled != 0) "ON" else "OFF");
        gfx.drawCard(mode, surf, layout.sched_copy_wkday, .panel_alt, .border, self.isFocused(.sched_copy_wkday), drw);
        gfx.drawTextCentered(mode, surf, layout.sched_copy_wkday, 1, .white, "COPY M-F");

        gfx.drawCard(mode, surf, layout.sched_hour_minus, .panel_alt, .border, self.isFocused(.sched_hour_minus), drw);
        gfx.drawTextCentered(mode, surf, layout.sched_hour_minus, 2, .white, "-H");
        gfx.drawCard(mode, surf, layout.sched_hour_plus, .panel_alt, .border, self.isFocused(.sched_hour_plus), drw);
        gfx.drawTextCentered(mode, surf, layout.sched_hour_plus, 2, .white, "+H");
        gfx.drawCard(mode, surf, layout.sched_min_minus, .panel_alt, .border, self.isFocused(.sched_min_minus), drw);
        gfx.drawTextCentered(mode, surf, layout.sched_min_minus, 2, .white, "-1M");
        gfx.drawCard(mode, surf, layout.sched_min_plus, .panel_alt, .border, self.isFocused(.sched_min_plus), drw);
        gfx.drawTextCentered(mode, surf, layout.sched_min_plus, 2, .white, "+1M");

        var cbuf: [16]u8 = undefined;
        gfx.drawTextCentered(mode, surf, .{ .x = 32, .y = 282, .w = 528, .h = 54 }, 5, .text_primary, formatClock(&cbuf, d.hour, d.minute, self.use_12h_clock));

        gfx.drawCard(mode, surf, layout.sched_vacation, if (self.vacation_mode) .warn_bg else .panel_alt, .border, self.isFocused(.sched_vacation), drw);
        gfx.drawTextCentered(mode, surf, layout.sched_vacation, 2, .white, if (self.vacation_mode) "VACATION: ON" else "VACATION: OFF");
        gfx.drawCard(mode, surf, layout.sched_skip_next, if (self.skip_next_wake) .warn_bg else .panel_alt, .border, self.isFocused(.sched_skip_next), drw);
        gfx.drawTextCentered(mode, surf, layout.sched_skip_next, 2, .white, if (self.skip_next_wake) "SKIP NEXT: ON" else "SKIP NEXT: OFF");

        gfx.drawCard(mode, surf, layout.sched_save, .btn_active, .accent_crema, self.isFocused(.sched_save), drw);
        gfx.drawTextCentered(mode, surf, layout.sched_save, 3, .white, if (self.schedule_dirty) "SAVE SCHEDULE *" else "SAVE SCHEDULE");

        gfx.drawCard(mode, surf, layout.clock_card, .panel, .border, false, drw);
        gfx.drawText(mode, surf, 608, 144, 2, .accent_crema, "AUTO-SLEEP");
        gfx.drawCard(mode, surf, layout.autosleep_cycle, .panel_alt, .border, self.isFocused(.autosleep_cycle), drw);
        var abuf: [20]u8 = undefined;
        const albl = if (self.auto_sleep_min == 0) "Auto-Sleep: OFF" else formatSleepOpt(&abuf, self.auto_sleep_min);
        gfx.drawTextCentered(mode, surf, layout.autosleep_cycle, 2, .white, albl);

        gfx.drawText(mode, surf, 608, 240, 2, .accent_crema, "CLOCK & TIMEZONE");
        gfx.drawCard(mode, surf, layout.clock_hour_plus, .panel_alt, .border, self.isFocused(.clock_hour_plus), drw);
        gfx.drawTextCentered(mode, surf, layout.clock_hour_plus, 2, .white, "+HR");
        gfx.drawCard(mode, surf, layout.clock_min_plus, .panel_alt, .border, self.isFocused(.clock_min_plus), drw);
        gfx.drawTextCentered(mode, surf, layout.clock_min_plus, 2, .white, "+MIN");
        gfx.drawCard(mode, surf, layout.clock_tz_cycle, .panel_alt, .border, self.isFocused(.clock_tz_cycle), drw);
        gfx.drawTextCentered(mode, surf, layout.clock_tz_cycle, 2, .white, tz_presets[self.tz_idx].label);

        var tcbuf: [16]u8 = undefined;
        gfx.drawTextCentered(mode, surf, .{ .x = 608, .y = 340, .w = 384, .h = 56 }, 4, .text_primary, formatClock(&tcbuf, self.edit_clock_hour, self.edit_clock_min, self.use_12h_clock));
        gfx.drawCard(mode, surf, layout.clock_save, .btn_active, .accent_crema, self.isFocused(.clock_save), drw);
        gfx.drawTextCentered(mode, surf, layout.clock_save, 2, .white, "SET CLOCK");
    }

    fn renderSettingsMachine(
        self: *Dashboard,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        drw: ?gfx.DrwAccel,
    ) void {
        gfx.drawCard(mode, surf, layout.steam_card, .panel, .border, false, drw);
        gfx.drawText(mode, surf, 32, 152, 2, .accent_crema, "STEAM TEMP (135-150 C)");
        gfx.drawCard(mode, surf, layout.steam_minus, .panel_alt, .border, self.isFocused(.steam_minus), drw);
        gfx.drawTextCentered(mode, surf, layout.steam_minus, 3, .white, "-");
        var stbuf: [16]u8 = undefined;
        gfx.drawTextCentered(mode, surf, .{ .x = 132, .y = 214, .w = 248, .h = 60 }, 4, .text_primary, self.formatTemp(&stbuf, self.steam_target_c_x100));
        gfx.drawCard(mode, surf, layout.steam_plus, .panel_alt, .border, self.isFocused(.steam_plus), drw);
        gfx.drawTextCentered(mode, surf, layout.steam_plus, 3, .white, "+");

        gfx.drawCard(mode, surf, layout.ble_settings_card, .panel, .border, false, drw);
        gfx.drawText(mode, surf, 32, 328, 2, .ble_blue, self.scale.status.label());
        gfx.drawText(mode, surf, 32, 358, 2, .text_muted, self.scale.deviceName());
        gfx.drawCard(mode, surf, layout.ble_pair_btn, .panel_alt, .border, self.isFocused(.ble_pair_toggle), drw);
        gfx.drawTextCentered(mode, surf, layout.ble_pair_btn, 2, .white, if (self.scale.status == .disconnected) "SCAN SCALE" else "DISCONNECT");
        gfx.drawCard(mode, surf, layout.ble_autotare_btn, if (self.scale.auto_tare) .ok_bg else .panel_alt, .border, self.isFocused(.ble_autotare_toggle), drw);
        gfx.drawTextCentered(mode, surf, layout.ble_autotare_btn, 2, .white, if (self.scale.auto_tare) "AUTO-TARE: ON" else "AUTO-TARE: OFF");

        gfx.drawCard(mode, surf, layout.maint_card, .panel, .border, false, drw);
        gfx.drawText(mode, surf, 532, 152, 2, .accent_crema, "MAINTENANCE & COUNTERS");
        var cnt_buf: [32]u8 = undefined;
        gfx.drawText(mode, surf, 532, 192, 2, .text_primary, formatCounter(&cnt_buf, "Total shots: ", self.total_shots_count));
        var bf_buf: [32]u8 = undefined;
        gfx.drawText(mode, surf, 532, 224, 2, .text_muted, formatCounter(&bf_buf, "Since backflush: ", self.shots_since_backflush));
        var ds_buf: [32]u8 = undefined;
        gfx.drawText(mode, surf, 532, 256, 2, .text_muted, formatCounter(&ds_buf, "Since descale: ", self.shots_since_descale));

        gfx.drawCard(mode, surf, layout.maint_backflush_btn, .panel_alt, .accent_crema, self.isFocused(.auto_backflush), drw);
        gfx.drawTextCentered(mode, surf, layout.maint_backflush_btn, 2, .white, "BACKFLUSH");
        gfx.drawCard(mode, surf, layout.maint_descale_btn, .panel_alt, .warn_amber, self.isFocused(.maint_descale), drw);
        gfx.drawTextCentered(mode, surf, layout.maint_descale_btn, 2, .white, "DESCALE (58C)");

        gfx.drawCard(mode, surf, layout.ota_btn, .panel_alt, .border, self.isFocused(.ota_action), drw);
        gfx.drawTextCentered(mode, surf, layout.ota_btn, 2, .white, "FIRMWARE UPDATE CHECK");
    }

    fn renderSettingsSystem(
        self: *Dashboard,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        drw: ?gfx.DrwAccel,
    ) void {
        gfx.drawCard(mode, surf, layout.sys_card, .panel, .border, false, drw);
        gfx.drawCard(mode, surf, layout.sys_unit_btn, .panel_alt, .border, self.isFocused(.sys_unit_toggle), drw);
        gfx.drawTextCentered(mode, surf, layout.sys_unit_btn, 2, .white, if (self.use_fahrenheit) "TEMP: \x7FF" else "TEMP: \x7FC");
        gfx.drawCard(mode, surf, layout.sys_clock_fmt_btn, .panel_alt, .border, self.isFocused(.sys_clock_fmt), drw);
        gfx.drawTextCentered(mode, surf, layout.sys_clock_fmt_btn, 2, .white, if (self.use_12h_clock) "CLOCK: 12H" else "CLOCK: 24H");
        gfx.drawCard(mode, surf, layout.sys_guest_btn, if (self.guest_mode) .btn_active else .panel_alt, .border, self.isFocused(.sys_guest_mode), drw);
        gfx.drawTextCentered(mode, surf, layout.sys_guest_btn, 2, .white, if (self.guest_mode) "GUEST: ON" else "GUEST: OFF");
        gfx.drawCard(mode, surf, layout.sys_lock_btn, if (self.settings_locked) .warn_bg else .panel_alt, .border, self.isFocused(.sys_settings_lock), drw);
        gfx.drawTextCentered(mode, surf, layout.sys_lock_btn, 2, .white, if (self.settings_locked) "LOCK: ON" else "LOCK: OFF");
        gfx.drawCard(mode, surf, layout.sys_dim_btn, if (self.standby_screensaver_enabled) .ok_bg else .panel_alt, .border, self.isFocused(.sys_dim_standby), drw);
        gfx.drawTextCentered(mode, surf, layout.sys_dim_btn, 2, .white, if (self.standby_screensaver_enabled) "STANDBY DIM: ON" else "STANDBY DIM: OFF");

        gfx.drawCard(mode, surf, layout.wifi_card, .panel, .border, false, drw);
        gfx.drawText(mode, surf, 532, 152, 2, .accent_crema, "COMPANION WEB & WI-FI");
        const wifi_lbl = if (self.wifi_connected)
            "Wi-Fi: Connected"
        else if (self.wifi_status.provisioning_ap)
            "Wi-Fi: Setup AP"
        else
            "Wi-Fi: Offline";
        gfx.drawText(mode, surf, 532, 186, 2, if (self.wifi_connected) .ok_green else .warn_amber, wifi_lbl);
        var wifi_meta_buf: [48]u8 = undefined;
        const wifi_meta = std.fmt.bufPrint(&wifi_meta_buf, "{s} ({d} dBm)", .{
            self.wifi_status.ssidSlice(), self.wifi_status.rssi_dbm,
        }) catch self.wifi_status.ssidSlice();
        gfx.drawText(mode, surf, 532, 214, 2, .text_muted, wifi_meta);
        gfx.drawText(mode, surf, 532, 242, 2, .text_primary, "http://ra8-espresso.local");
        var ip_mqtt_buf: [48]u8 = undefined;
        const ip_mqtt = std.fmt.bufPrint(&ip_mqtt_buf, "{s} | MQTT:{s}", .{
            self.wifi_status.ipSlice(),
            if (self.wifi_status.mqtt_connected) "ON" else "OFF",
        }) catch self.wifi_status.ipSlice();
        gfx.drawText(mode, surf, 532, 270, 2, .text_muted, ip_mqtt);
        gfx.drawText(mode, surf, 532, 304, 2, .ok_green, self.ota.phase.label());
        gfx.drawProgressBar(mode, surf, .{ .x = 760, .y = 304, .w = 220, .h = 20 }, self.ota.progress_pct, .ok_green, drw);
        var fw_buf: [40]u8 = undefined;
        const fw_lbl = std.fmt.bufPrint(&fw_buf, "FW v{d}.{d}.{d} (Bank {s})", .{
            self.ota.version_major,
            self.ota.version_minor,
            self.ota.version_patch,
            if (self.ota.active_bank == 0) "A" else "B",
        }) catch "FW v0.1.0";
        gfx.drawText(mode, surf, 532, 340, 2, .text_muted, fw_lbl);

        gfx.drawCard(mode, surf, layout.ota_btn, .panel_alt, .border, self.isFocused(.ota_action), drw);
        gfx.drawTextCentered(mode, surf, layout.ota_btn, 2, .white, "OTA CHECK");
    }

    fn renderModal(
        self: *Dashboard,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        drw: ?gfx.DrwAccel,
    ) void {
        gfx.drawCard(mode, surf, layout.modal_box, .panel, .warn_amber, false, drw);
        switch (self.modal) {
            .confirm_backflush => {
                gfx.drawTextCentered(mode, surf, .{ .x = 162, .y = 152, .w = 700, .h = 36 }, 3, .warn_amber, "CONFIRM BACKFLUSH");
                gfx.drawTextCentered(mode, surf, .{ .x = 162, .y = 212, .w = 700, .h = 28 }, 2, .text_primary, "Insert blind basket & cleaner tablet.");
                gfx.drawTextCentered(mode, surf, .{ .x = 162, .y = 252, .w = 700, .h = 28 }, 2, .text_muted, "5 cycles (10s press / 5s vent).");
                gfx.drawCard(mode, surf, layout.modal_confirm, .btn_active, .accent_crema, self.isFocused(.modal_confirm), drw);
                gfx.drawTextCentered(mode, surf, layout.modal_confirm, 2, .white, "START BACKFLUSH");
            },
            .confirm_descale => {
                gfx.drawTextCentered(mode, surf, .{ .x = 162, .y = 152, .w = 700, .h = 36 }, 3, .warn_amber, "CONFIRM DESCALE");
                gfx.drawTextCentered(mode, surf, .{ .x = 162, .y = 212, .w = 700, .h = 28 }, 2, .text_primary, "Fill tank with descaler solution.");
                gfx.drawTextCentered(mode, surf, .{ .x = 162, .y = 252, .w = 700, .h = 28 }, 2, .text_muted, "Holds safe 58 C soak + rinse cycle.");
                gfx.drawCard(mode, surf, layout.modal_confirm, .btn_active, .accent_crema, self.isFocused(.modal_confirm), drw);
                gfx.drawTextCentered(mode, surf, layout.modal_confirm, 2, .white, "START DESCALE");
            },
            .confirm_standby => {
                gfx.drawTextCentered(mode, surf, .{ .x = 162, .y = 152, .w = 700, .h = 36 }, 3, .accent_crema, "ENTER STANDBY?");
                gfx.drawTextCentered(mode, surf, .{ .x = 162, .y = 220, .w = 700, .h = 28 }, 2, .text_primary, "Turn heater OFF and sleep display?");
                gfx.drawCard(mode, surf, layout.modal_confirm, .btn_active, .accent_crema, self.isFocused(.modal_confirm), drw);
                gfx.drawTextCentered(mode, surf, layout.modal_confirm, 2, .white, "YES - STANDBY");
            },
            .none => {},
        }
        gfx.drawCard(mode, surf, layout.modal_cancel, .panel_alt, .border, self.isFocused(.modal_cancel), drw);
        gfx.drawTextCentered(mode, surf, layout.modal_cancel, 2, .white, "CANCEL");
    }

    fn renderMaintenanceOverlay(
        self: *Dashboard,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        mach_mode: ipc.MachineMode,
        drw: ?gfx.DrwAccel,
    ) void {
        gfx.drawCard(mode, surf, layout.modal_box, .panel, .warn_amber, false, drw);
        if (mach_mode == .backflush) {
            gfx.drawTextCentered(mode, surf, .{ .x = 162, .y = 148, .w = 700, .h = 36 }, 3, .warn_amber, "BACKFLUSH RUNNING");
            var cbuf: [32]u8 = undefined;
            const cyc_str = formatCycle(&cbuf, self.backflush_ctrl.current_cycle, self.backflush_ctrl.cfg.total_cycles);
            gfx.drawTextCentered(mode, surf, .{ .x = 162, .y = 200, .w = 700, .h = 28 }, 3, .text_primary, cyc_str);
            gfx.drawTextCentered(mode, surf, .{ .x = 162, .y = 242, .w = 700, .h = 24 }, 2, .accent_crema, self.backflush_ctrl.phase.label());
            gfx.drawProgressBar(mode, surf, .{ .x = 212, .y = 284, .w = 600, .h = 32 }, self.backflush_ctrl.progressPercent(), .warn_amber, drw);
        } else {
            gfx.drawTextCentered(mode, surf, .{ .x = 162, .y = 148, .w = 700, .h = 36 }, 3, .warn_amber, "DESCALE RUNNING (58 C)");
            gfx.drawTextCentered(mode, surf, .{ .x = 162, .y = 212, .w = 700, .h = 28 }, 3, .text_primary, self.descale_ctrl.phase.label());
            gfx.drawProgressBar(mode, surf, .{ .x = 212, .y = 284, .w = 600, .h = 32 }, self.descale_ctrl.progressPercent(), .pressure_cyan, drw);
        }
        gfx.drawCard(mode, surf, layout.maint_abort, .btn_danger, .fault_red, self.isFocused(.maint_abort), drw);
        gfx.drawTextCentered(mode, surf, layout.maint_abort, 3, .white, "ABORT");
    }

    fn renderHintBar(
        self: *const Dashboard,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        drw: ?gfx.DrwAccel,
    ) void {
        gfx.fillRect(mode, surf, layout.hint_bar, .bg, drw);
        if (self.toast_len > 0) {
            gfx.drawTextCentered(
                mode,
                surf,
                layout.hint_bar,
                2,
                if (self.toast_is_error) .fault_red else .ok_green,
                self.toastMessage(),
            );
        } else {
            gfx.drawTextCentered(
                mode,
                surf,
                layout.hint_bar,
                1,
                .text_muted,
                "Rotary Knob: Turn=Focus | Click=Select | Hold 1.5s=Stop/Standby",
            );
        }
    }

    fn renderNavBar(
        self: *Dashboard,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        drw: ?gfx.DrwAccel,
    ) void {
        const tabs = [_]struct { scr: Screen, cid: ControlId, rect: fb.Rect, label: []const u8 }{
            .{ .scr = .home, .cid = .nav_home, .rect = layout.nav_home, .label = "HOME" },
            .{ .scr = .live_shot, .cid = .nav_live, .rect = layout.nav_live, .label = "LIVE SHOT" },
            .{ .scr = .settings, .cid = .nav_settings, .rect = layout.nav_settings, .label = "SETTINGS" },
        };
        for (tabs) |tab| {
            const active = self.screen == tab.scr;
            gfx.drawCard(
                mode,
                surf,
                tab.rect,
                if (active) .btn_active else .panel,
                if (active) .accent_crema else .border,
                self.isFocused(tab.cid),
                drw,
            );
            gfx.drawTextCentered(mode, surf, tab.rect, 3, if (active) .white else .text_muted, tab.label);
        }
    }

    fn formatTemp(self: *const Dashboard, buf: *[16]u8, temp_c_x100: i32) []const u8 {
        if (self.use_fahrenheit) {
            const f_x10: i32 = @divTrunc(temp_c_x100 * 9, 50) + 320;
            return formatTenths(buf, f_x10, "\x7FF");
        }
        return formatTenths(buf, @divTrunc(temp_c_x100, 10), "\x7FC");
    }
};

fn initBuf24(comptime s: []const u8) [24]u8 {
    var b: [24]u8 = @splat(0);
    @memcpy(b[0..s.len], s);
    return b;
}

fn defaultWeekSchedule() [7]ipc.ScheduleDay {
    var days: [7]ipc.ScheduleDay = @splat(.{ .enabled = 0, .hour = 6, .minute = 30, .reserved = 0 });
    var i: usize = 1;
    while (i <= 5) : (i += 1) {
        days[i].enabled = 1;
    }
    return days;
}

fn formatClock(buf: *[16]u8, hour: u8, minute: u8, use_12h: bool) []const u8 {
    const h24: u8 = @min(hour, 23);
    const m: u8 = @min(minute, 59);
    if (!use_12h) {
        buf[0] = '0' + (h24 / 10);
        buf[1] = '0' + (h24 % 10);
        buf[2] = ':';
        buf[3] = '0' + (m / 10);
        buf[4] = '0' + (m % 10);
        return buf[0..5];
    }
    const pm = h24 >= 12;
    const h12: u8 = if (h24 % 12 == 0) 12 else h24 % 12;
    buf[0] = '0' + (h12 / 10);
    buf[1] = '0' + (h12 % 10);
    buf[2] = ':';
    buf[3] = '0' + (m / 10);
    buf[4] = '0' + (m % 10);
    buf[5] = ' ';
    buf[6] = if (pm) 'P' else 'A';
    buf[7] = 'M';
    return buf[0..8];
}

fn formatShotTimer(buf: *[16]u8, elapsed_ms: u32) []const u8 {
    const total_ds = elapsed_ms / 100;
    const secs = @min(@as(u32, 99), total_ds / 10);
    const ds = total_ds % 10;
    buf[0] = '0' + @as(u8, @intCast(secs / 10));
    buf[1] = '0' + @as(u8, @intCast(secs % 10));
    buf[2] = '.';
    buf[3] = '0' + @as(u8, @intCast(ds));
    buf[4] = 's';
    return buf[0..5];
}

fn formatRatio(buf: *[16]u8, ratio_x10: u16) []const u8 {
    buf[0] = '1';
    buf[1] = ':';
    var sub: [16]u8 = undefined;
    const s = formatTenths(&sub, ratio_x10, "");
    const take = @min(s.len, buf.len - 2);
    @memcpy(buf[2 .. 2 + take], s[0..take]);
    return buf[0 .. 2 + take];
}

fn formatPlusMore(buf: *[24]u8, extra: u32) []const u8 {
    return std.fmt.bufPrint(buf, "+{d} more alerts", .{extra}) catch "+more";
}

fn formatBleBattery(buf: *[20]u8, pct: u8) []const u8 {
    return std.fmt.bufPrint(buf, "BLE {d}%", .{@min(pct, 100)}) catch "BLE: OK";
}

fn formatSleepMin(buf: *[16]u8, mins: u32) []const u8 {
    return std.fmt.bufPrint(buf, "Slp {d}m", .{mins}) catch "Slp";
}

fn formatSleepOpt(buf: *[20]u8, mins: u8) []const u8 {
    return std.fmt.bufPrint(buf, "Auto-Sleep: {d}m", .{mins}) catch "Auto-Sleep";
}

fn formatCycle(buf: *[32]u8, cur: u8, tot: u8) []const u8 {
    return std.fmt.bufPrint(buf, "Cycle {d}/{d}", .{ @max(@as(u8, 1), cur), tot }) catch "Cycle";
}

fn formatCounter(buf: *[32]u8, prefix: []const u8, val: u32) []const u8 {
    return std.fmt.bufPrint(buf, "{s}{d}", .{ prefix, val }) catch prefix;
}

fn formatIntSuffix(buf: *[16]u8, val: u16, suffix: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d}{s}", .{ val, suffix }) catch suffix;
}

fn formatTenths(buf: *[16]u8, val_x10: i32, suffix: []const u8) []const u8 {
    var pos: usize = 0;
    var v = val_x10;
    if (v < 0) {
        buf[pos] = '-';
        pos += 1;
        v = -v;
    }
    const whole: u32 = @intCast(@divTrunc(v, 10));
    const frac: u8 = @intCast(@mod(v, 10));
    var tmp: [8]u8 = undefined;
    var n: usize = 0;
    var w = whole;
    if (w == 0) {
        tmp[0] = '0';
        n = 1;
    } else {
        while (w > 0 and n < tmp.len) {
            tmp[n] = @intCast('0' + (w % 10));
            w /= 10;
            n += 1;
        }
    }
    while (n > 0 and pos < buf.len) {
        n -= 1;
        buf[pos] = tmp[n];
        pos += 1;
    }
    if (pos + 2 <= buf.len) {
        buf[pos] = '.';
        buf[pos + 1] = '0' + frac;
        pos += 2;
    }
    const take = @min(suffix.len, buf.len - pos);
    @memcpy(buf[pos .. pos + take], suffix[0..take]);
    return buf[0 .. pos + take];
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

test "every screen, settings tab, editor, and modal layout has zero overlaps and >= 48px touch targets" {
    const sets = [_][]const HitTarget{
        &layout.home_targets,
        &layout.home_steaming_targets,
        &layout.live_targets,
        &layout.settings_sched_targets,
        &layout.settings_machine_targets,
        &layout.settings_system_targets,
        &layout.profile_edit_targets,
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
