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
const icons = @import("icons.zig");

pub const Screen = enum(u8) {
    home = 0,
    live_shot = 1,
    settings = 2,
    profile_edit = 3,
    shot_history = 4,
};

pub const PidProfile = enum(u8) {
    conservative = 0,
    balanced = 1,
    aggressive = 2,

    pub fn next(self: PidProfile) PidProfile {
        return switch (self) {
            .conservative => .balanced,
            .balanced => .aggressive,
            .aggressive => .conservative,
        };
    }

    pub fn label(self: PidProfile) []const u8 {
        return switch (self) {
            .conservative => "PID: GENTLE",
            .balanced => "PID: BALANCED",
            .aggressive => "PID: FAST",
        };
    }
};

pub const ProfileEditMode = enum(u8) {
    stages = 0,
    overview = 1,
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
    confirm_delete_profile = 4,
    rename_profile = 5,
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
    profile_page_toggle = 65,
    home_new_profile = 66,
    pe_mode_stages = 67,
    pe_mode_overview = 68,
    pe_profile_new = 69,
    pe_profile_delete_or_reset = 70,
    pe_stage_prev = 71,
    pe_stage_next = 72,
    pe_stage_ctrl_cycle = 73,
    pe_stage_exit_cycle = 74,
    pe_stage_add = 75,
    pe_stage_del = 76,
    pe_stage_start_minus = 77,
    pe_stage_start_plus = 78,
    pe_stage_end_minus = 79,
    pe_stage_end_plus = 80,
    pe_stage_dur_minus = 81,
    pe_stage_dur_plus = 82,
    pe_stage_temp_minus = 83,
    pe_stage_temp_plus = 84,
    pe_stage_flow_minus = 85,
    pe_stage_flow_plus = 86,
    pe_dose_minus = 87,
    pe_dose_plus = 88,
    pe_stop_mode_cycle = 89,
    pe_profile_rename = 90,
    pe_stage_exit_minus = 91,
    pe_stage_exit_plus = 92,
    home_steam_water = 93,
    live_history = 94,
    live_clear_summary = 95,
    hist_back = 96,
    hist_clear = 97,
    hist_prev_page = 98,
    hist_next_page = 99,
    hist_row_0 = 100,
    hist_row_1 = 101,
    hist_row_2 = 102,
    hist_row_3 = 103,
    hist_row_4 = 104,
    hist_row_5 = 105,
    sys_pressure_unit = 106,
    sys_beeper_toggle = 107,
    sys_brightness_minus = 108,
    sys_brightness_plus = 109,
    sys_pid_cycle = 110,
    sys_descale_int_minus = 111,
    sys_descale_int_plus = 112,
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

/// Single source of truth for 1024x600 light-mode Swiss hairline grid (all touch targets >= 48px).
pub const layout = struct {
    pub const top_bar: fb.Rect = .{ .x = 0, .y = 0, .w = 1024, .h = 52 };
    pub const fault_clear_btn: fb.Rect = .{ .x = 844, .y = 2, .w = 164, .h = 48 };
    pub const hint_bar: fb.Rect = .{ .x = 0, .y = 576, .w = 1024, .h = 24 };

    pub const nav_home: fb.Rect = .{ .x = 16, .y = 2, .w = 96, .h = 48 };
    pub const nav_live: fb.Rect = .{ .x = 120, .y = 2, .w = 96, .h = 48 };
    pub const nav_settings: fb.Rect = .{ .x = 224, .y = 2, .w = 124, .h = 48 };

    // Screen 0: BREW (y=52..600, vertical rule at x=504)
    pub const home_temp_card: fb.Rect = .{ .x = 0, .y = 52, .w = 503, .h = 428 };
    pub const home_temp_minus: fb.Rect = .{ .x = 236, .y = 310, .w = 56, .h = 52 };
    pub const home_temp_plus: fb.Rect = .{ .x = 424, .y = 310, .w = 56, .h = 52 };
    pub const home_yield_minus: fb.Rect = .{ .x = 236, .y = 406, .w = 56, .h = 52 };
    pub const home_yield_plus: fb.Rect = .{ .x = 424, .y = 406, .w = 56, .h = 52 };

    pub const home_power_btn: fb.Rect = .{ .x = 16, .y = 506, .w = 112, .h = 62 };
    pub const home_steam_water_btn: fb.Rect = .{ .x = 136, .y = 506, .w = 112, .h = 62 };
    pub const home_backflush_btn: fb.Rect = .{ .x = 256, .y = 506, .w = 112, .h = 62 };
    pub const home_ble_tare_btn: fb.Rect = .{ .x = 376, .y = 506, .w = 112, .h = 62 };

    pub const home_new_profile_btn: fb.Rect = .{ .x = 716, .y = 56, .w = 104, .h = 48 };
    pub const home_profile_page_btn: fb.Rect = .{ .x = 828, .y = 56, .w = 176, .h = 48 };
    pub const home_profile_cards = [4]fb.Rect{
        .{ .x = 506, .y = 108, .w = 516, .h = 90 },
        .{ .x = 506, .y = 200, .w = 516, .h = 90 },
        .{ .x = 506, .y = 292, .w = 516, .h = 90 },
        .{ .x = 506, .y = 384, .w = 516, .h = 90 },
    };
    pub const home_edit_profile_btn: fb.Rect = .{ .x = 528, .y = 506, .w = 472, .h = 62 };

    // Screen 1: LIVE Shot & Post-Shot Summary
    pub const live_chart_full: fb.Rect = .{ .x = 0, .y = 52, .w = 735, .h = 528 };
    pub const live_chart_summary: fb.Rect = .{ .x = 0, .y = 52, .w = 735, .h = 442 };
    pub const live_grind_bar: fb.Rect = .{ .x = 0, .y = 496, .w = 735, .h = 96 };
    pub const live_tare_btn: fb.Rect = .{ .x = 756, .y = 442, .w = 244, .h = 54 };
    pub const live_history_btn: fb.Rect = .{ .x = 756, .y = 442, .w = 118, .h = 54 };
    pub const live_clear_btn: fb.Rect = .{ .x = 882, .y = 442, .w = 118, .h = 54 };
    pub const live_stop_btn: fb.Rect = .{ .x = 756, .y = 506, .w = 244, .h = 62 };

    // Screen 4: Touchscreen Shot History browser
    pub const hist_prev_page: fb.Rect = .{ .x = 556, .y = 54, .w = 96, .h = 48 };
    pub const hist_next_page: fb.Rect = .{ .x = 660, .y = 54, .w = 96, .h = 48 };
    pub const hist_clear: fb.Rect = .{ .x = 768, .y = 54, .w = 112, .h = 48 };
    pub const hist_back: fb.Rect = .{ .x = 892, .y = 54, .w = 112, .h = 48 };
    pub const hist_rows = [6]fb.Rect{
        .{ .x = 16, .y = 114, .w = 568, .h = 72 },
        .{ .x = 16, .y = 192, .w = 568, .h = 72 },
        .{ .x = 16, .y = 270, .w = 568, .h = 72 },
        .{ .x = 16, .y = 348, .w = 568, .h = 72 },
        .{ .x = 16, .y = 426, .w = 568, .h = 72 },
        .{ .x = 16, .y = 504, .w = 568, .h = 72 },
    };

    // Screen 2: Settings flat sub-tabs
    pub const set_tab_sched: fb.Rect = .{ .x = 16, .y = 53, .w = 168, .h = 48 };
    pub const set_tab_machine: fb.Rect = .{ .x = 192, .y = 53, .w = 200, .h = 48 };
    pub const set_tab_system: fb.Rect = .{ .x = 400, .y = 53, .w = 152, .h = 48 };

    // Settings Tab 0: Schedule & Clock
    pub const sched_day_prev: fb.Rect = .{ .x = 24, .y = 124, .w = 54, .h = 48 };
    pub const sched_day_next: fb.Rect = .{ .x = 212, .y = 124, .w = 54, .h = 48 };
    pub const sched_enable: fb.Rect = .{ .x = 278, .y = 124, .w = 96, .h = 48 };
    pub const sched_copy_wkday: fb.Rect = .{ .x = 384, .y = 124, .w = 104, .h = 48 };
    pub const sched_hour_minus: fb.Rect = .{ .x = 24, .y = 224, .w = 56, .h = 52 };
    pub const sched_hour_plus: fb.Rect = .{ .x = 88, .y = 224, .w = 56, .h = 52 };
    pub const sched_min_minus: fb.Rect = .{ .x = 368, .y = 224, .w = 56, .h = 52 };
    pub const sched_min_plus: fb.Rect = .{ .x = 432, .y = 224, .w = 56, .h = 52 };
    pub const sched_vacation: fb.Rect = .{ .x = 24, .y = 388, .w = 224, .h = 56 };
    pub const sched_skip_next: fb.Rect = .{ .x = 264, .y = 388, .w = 224, .h = 56 };
    pub const sched_save: fb.Rect = .{ .x = 24, .y = 506, .w = 464, .h = 62 };

    pub const autosleep_cycle: fb.Rect = .{ .x = 536, .y = 158, .w = 464, .h = 56 };
    pub const clock_hour_plus: fb.Rect = .{ .x = 536, .y = 388, .w = 144, .h = 56 };
    pub const clock_min_plus: fb.Rect = .{ .x = 696, .y = 388, .w = 144, .h = 56 };
    pub const clock_tz_cycle: fb.Rect = .{ .x = 856, .y = 388, .w = 144, .h = 56 };
    pub const clock_save: fb.Rect = .{ .x = 536, .y = 506, .w = 464, .h = 62 };

    // Settings Tab 1: Steam, BLE & Maintenance
    pub const steam_minus: fb.Rect = .{ .x = 24, .y = 200, .w = 64, .h = 64 };
    pub const steam_plus: fb.Rect = .{ .x = 424, .y = 200, .w = 64, .h = 64 };
    pub const ble_pair_btn: fb.Rect = .{ .x = 24, .y = 506, .w = 224, .h = 62 };
    pub const ble_autotare_btn: fb.Rect = .{ .x = 264, .y = 506, .w = 224, .h = 62 };
    pub const maint_backflush_btn: fb.Rect = .{ .x = 536, .y = 506, .w = 224, .h = 62 };
    pub const maint_descale_btn: fb.Rect = .{ .x = 776, .y = 506, .w = 224, .h = 62 };

    // Settings Tab 2: System & Wi-Fi (Display, Units, Beeper, PID, Descale interval, OTA)
    pub const sys_unit_btn: fb.Rect = .{ .x = 24, .y = 152, .w = 148, .h = 52 };
    pub const sys_pressure_unit_btn: fb.Rect = .{ .x = 182, .y = 152, .w = 148, .h = 52 };
    pub const sys_clock_fmt_btn: fb.Rect = .{ .x = 340, .y = 152, .w = 148, .h = 52 };
    pub const sys_guest_btn: fb.Rect = .{ .x = 24, .y = 214, .w = 148, .h = 52 };
    pub const sys_lock_btn: fb.Rect = .{ .x = 182, .y = 214, .w = 148, .h = 52 };
    pub const sys_beeper_btn: fb.Rect = .{ .x = 340, .y = 214, .w = 148, .h = 52 };
    pub const sys_dim_btn: fb.Rect = .{ .x = 24, .y = 276, .w = 226, .h = 52 };
    pub const sys_pid_btn: fb.Rect = .{ .x = 262, .y = 276, .w = 226, .h = 52 };
    pub const sys_bright_minus: fb.Rect = .{ .x = 24, .y = 338, .w = 56, .h = 52 };
    pub const sys_bright_plus: fb.Rect = .{ .x = 432, .y = 338, .w = 56, .h = 52 };
    pub const sys_descale_int_minus: fb.Rect = .{ .x = 24, .y = 400, .w = 56, .h = 52 };
    pub const sys_descale_int_plus: fb.Rect = .{ .x = 432, .y = 400, .w = 56, .h = 52 };
    pub const ota_btn: fb.Rect = .{ .x = 536, .y = 506, .w = 464, .h = 62 };

    // Screen 3: Granular Profile Studio (Header + Curve + Stages/Recipe + Footer)
    pub const pe_profile_rename: fb.Rect = .{ .x = 474, .y = 53, .w = 112, .h = 48 };
    pub const pe_mode_stages: fb.Rect = .{ .x = 598, .y = 53, .w = 124, .h = 48 };
    pub const pe_mode_overview: fb.Rect = .{ .x = 734, .y = 53, .w = 124, .h = 48 };
    pub const pe_profile_new: fb.Rect = .{ .x = 870, .y = 53, .w = 130, .h = 48 };

    pub const pe_preview: fb.Rect = .{ .x = 24, .y = 112, .w = 976, .h = 114 };

    // Studio Mode A: STAGES controls (y=234..482)
    pub const pe_stage_prev: fb.Rect = .{ .x = 24, .y = 234, .w = 54, .h = 48 };
    pub const pe_stage_next: fb.Rect = .{ .x = 344, .y = 234, .w = 54, .h = 48 };
    pub const pe_stage_ctrl_cycle: fb.Rect = .{ .x = 412, .y = 234, .w = 186, .h = 48 };
    pub const pe_stage_exit_cycle: fb.Rect = .{ .x = 608, .y = 234, .w = 166, .h = 48 };
    pub const pe_stage_add: fb.Rect = .{ .x = 784, .y = 234, .w = 106, .h = 48 };
    pub const pe_stage_del: fb.Rect = .{ .x = 898, .y = 234, .w = 102, .h = 48 };

    pub const pe_stage_start_minus: fb.Rect = .{ .x = 232, .y = 304, .w = 54, .h = 48 };
    pub const pe_stage_start_plus: fb.Rect = .{ .x = 436, .y = 304, .w = 54, .h = 48 };
    pub const pe_stage_end_minus: fb.Rect = .{ .x = 736, .y = 304, .w = 54, .h = 48 };
    pub const pe_stage_end_plus: fb.Rect = .{ .x = 946, .y = 304, .w = 54, .h = 48 };
    pub const pe_stage_dur_minus: fb.Rect = .{ .x = 232, .y = 366, .w = 54, .h = 48 };
    pub const pe_stage_dur_plus: fb.Rect = .{ .x = 436, .y = 366, .w = 54, .h = 48 };
    pub const pe_stage_temp_minus: fb.Rect = .{ .x = 736, .y = 366, .w = 54, .h = 48 };
    pub const pe_stage_temp_plus: fb.Rect = .{ .x = 946, .y = 366, .w = 54, .h = 48 };
    pub const pe_stage_flow_minus: fb.Rect = .{ .x = 232, .y = 428, .w = 54, .h = 48 };
    pub const pe_stage_flow_plus: fb.Rect = .{ .x = 436, .y = 428, .w = 54, .h = 48 };
    pub const pe_stage_exit_minus: fb.Rect = .{ .x = 736, .y = 428, .w = 54, .h = 48 };
    pub const pe_stage_exit_plus: fb.Rect = .{ .x = 946, .y = 428, .w = 54, .h = 48 };

    // Studio Mode B: RECIPE overview controls (y=252..474)
    pub const pe_temp_minus: fb.Rect = .{ .x = 232, .y = 254, .w = 54, .h = 50 };
    pub const pe_temp_plus: fb.Rect = .{ .x = 436, .y = 254, .w = 54, .h = 50 };
    pub const pe_yield_minus: fb.Rect = .{ .x = 736, .y = 254, .w = 54, .h = 50 };
    pub const pe_yield_plus: fb.Rect = .{ .x = 946, .y = 254, .w = 54, .h = 50 };
    pub const pe_dose_minus: fb.Rect = .{ .x = 232, .y = 332, .w = 54, .h = 50 };
    pub const pe_dose_plus: fb.Rect = .{ .x = 436, .y = 332, .w = 54, .h = 50 };
    pub const pe_stop_mode_cycle: fb.Rect = .{ .x = 736, .y = 332, .w = 264, .h = 50 };
    pub const pe_pi_minus: fb.Rect = .{ .x = 232, .y = 410, .w = 54, .h = 50 };
    pub const pe_pi_plus: fb.Rect = .{ .x = 436, .y = 410, .w = 54, .h = 50 };
    pub const pe_bloom_minus: fb.Rect = .{ .x = 736, .y = 410, .w = 54, .h = 50 };
    pub const pe_bloom_plus: fb.Rect = .{ .x = 946, .y = 410, .w = 54, .h = 50 };

    // Shared Studio footer
    pub const pe_apply: fb.Rect = .{ .x = 24, .y = 508, .w = 360, .h = 60 };
    pub const pe_profile_del_reset: fb.Rect = .{ .x = 400, .y = 508, .w = 240, .h = 60 };
    pub const pe_back: fb.Rect = .{ .x = 656, .y = 508, .w = 344, .h = 60 };

    // Modal, On-Screen Keyboard & Active Maintenance Overlay
    pub const modal_box: fb.Rect = .{ .x = 212, .y = 152, .w = 600, .h = 296 };
    pub const modal_cancel: fb.Rect = .{ .x = 244, .y = 360, .w = 256, .h = 58 };
    pub const modal_confirm: fb.Rect = .{ .x = 524, .y = 360, .w = 256, .h = 58 };
    pub const maint_abort: fb.Rect = .{ .x = 312, .y = 360, .w = 400, .h = 60 };

    pub const kb_box: fb.Rect = .{ .x = 36, .y = 42, .w = 952, .h = 508 };
    pub const kb_input: fb.Rect = .{ .x = 60, .y = 92, .w = 904, .h = 56 };
    pub const kb_clear: fb.Rect = .{ .x = 60, .y = 428, .w = 132, .h = 56 };
    pub const kb_space: fb.Rect = .{ .x = 204, .y = 428, .w = 312, .h = 56 };
    pub const kb_bksp: fb.Rect = .{ .x = 528, .y = 428, .w = 140, .h = 56 };
    pub const kb_cancel: fb.Rect = .{ .x = 680, .y = 428, .w = 136, .h = 56 };
    pub const kb_save: fb.Rect = .{ .x = 828, .y = 428, .w = 136, .h = 56 };

    pub const home_targets = [_]HitTarget{
        .{ .id = .profile_0, .rect = home_profile_cards[0] },
        .{ .id = .profile_1, .rect = home_profile_cards[1] },
        .{ .id = .profile_2, .rect = home_profile_cards[2] },
        .{ .id = .profile_3, .rect = home_profile_cards[3] },
        .{ .id = .home_new_profile, .rect = home_new_profile_btn },
        .{ .id = .profile_page_toggle, .rect = home_profile_page_btn },
        .{ .id = .toggle_power, .rect = home_power_btn },
        .{ .id = .home_steam_water, .rect = home_steam_water_btn },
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
        .{ .id = .home_steam_water, .rect = home_steam_water_btn },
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

    pub const live_summary_targets = [_]HitTarget{
        .{ .id = .manual_stop, .rect = live_stop_btn },
        .{ .id = .live_history, .rect = live_history_btn },
        .{ .id = .live_clear_summary, .rect = live_clear_btn },
        .{ .id = .nav_home, .rect = nav_home },
        .{ .id = .nav_live, .rect = nav_live },
        .{ .id = .nav_settings, .rect = nav_settings },
    };

    pub const live_idle_targets = [_]HitTarget{
        .{ .id = .live_history, .rect = live_stop_btn },
        .{ .id = .live_tare, .rect = live_tare_btn },
        .{ .id = .nav_home, .rect = nav_home },
        .{ .id = .nav_live, .rect = nav_live },
        .{ .id = .nav_settings, .rect = nav_settings },
    };

    pub const shot_history_targets = [_]HitTarget{
        .{ .id = .hist_row_0, .rect = hist_rows[0] },
        .{ .id = .hist_row_1, .rect = hist_rows[1] },
        .{ .id = .hist_row_2, .rect = hist_rows[2] },
        .{ .id = .hist_row_3, .rect = hist_rows[3] },
        .{ .id = .hist_row_4, .rect = hist_rows[4] },
        .{ .id = .hist_row_5, .rect = hist_rows[5] },
        .{ .id = .hist_prev_page, .rect = hist_prev_page },
        .{ .id = .hist_next_page, .rect = hist_next_page },
        .{ .id = .hist_clear, .rect = hist_clear },
        .{ .id = .hist_back, .rect = hist_back },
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
        .{ .id = .nav_home, .rect = nav_home },
        .{ .id = .nav_live, .rect = nav_live },
        .{ .id = .nav_settings, .rect = nav_settings },
    };

    pub const settings_system_targets = [_]HitTarget{
        .{ .id = .set_tab_sched, .rect = set_tab_sched },
        .{ .id = .set_tab_machine, .rect = set_tab_machine },
        .{ .id = .set_tab_system, .rect = set_tab_system },
        .{ .id = .sys_unit_toggle, .rect = sys_unit_btn },
        .{ .id = .sys_pressure_unit, .rect = sys_pressure_unit_btn },
        .{ .id = .sys_clock_fmt, .rect = sys_clock_fmt_btn },
        .{ .id = .sys_guest_mode, .rect = sys_guest_btn },
        .{ .id = .sys_settings_lock, .rect = sys_lock_btn },
        .{ .id = .sys_beeper_toggle, .rect = sys_beeper_btn },
        .{ .id = .sys_dim_standby, .rect = sys_dim_btn },
        .{ .id = .sys_pid_cycle, .rect = sys_pid_btn },
        .{ .id = .sys_brightness_minus, .rect = sys_bright_minus },
        .{ .id = .sys_brightness_plus, .rect = sys_bright_plus },
        .{ .id = .sys_descale_int_minus, .rect = sys_descale_int_minus },
        .{ .id = .sys_descale_int_plus, .rect = sys_descale_int_plus },
        .{ .id = .ota_action, .rect = ota_btn },
        .{ .id = .nav_home, .rect = nav_home },
        .{ .id = .nav_live, .rect = nav_live },
        .{ .id = .nav_settings, .rect = nav_settings },
    };

    pub const profile_edit_stages_targets = [_]HitTarget{
        .{ .id = .pe_profile_rename, .rect = pe_profile_rename },
        .{ .id = .pe_mode_stages, .rect = pe_mode_stages },
        .{ .id = .pe_mode_overview, .rect = pe_mode_overview },
        .{ .id = .pe_profile_new, .rect = pe_profile_new },
        .{ .id = .pe_stage_prev, .rect = pe_stage_prev },
        .{ .id = .pe_stage_next, .rect = pe_stage_next },
        .{ .id = .pe_stage_ctrl_cycle, .rect = pe_stage_ctrl_cycle },
        .{ .id = .pe_stage_exit_cycle, .rect = pe_stage_exit_cycle },
        .{ .id = .pe_stage_add, .rect = pe_stage_add },
        .{ .id = .pe_stage_del, .rect = pe_stage_del },
        .{ .id = .pe_stage_start_minus, .rect = pe_stage_start_minus },
        .{ .id = .pe_stage_start_plus, .rect = pe_stage_start_plus },
        .{ .id = .pe_stage_end_minus, .rect = pe_stage_end_minus },
        .{ .id = .pe_stage_end_plus, .rect = pe_stage_end_plus },
        .{ .id = .pe_stage_dur_minus, .rect = pe_stage_dur_minus },
        .{ .id = .pe_stage_dur_plus, .rect = pe_stage_dur_plus },
        .{ .id = .pe_stage_temp_minus, .rect = pe_stage_temp_minus },
        .{ .id = .pe_stage_temp_plus, .rect = pe_stage_temp_plus },
        .{ .id = .pe_stage_flow_minus, .rect = pe_stage_flow_minus },
        .{ .id = .pe_stage_flow_plus, .rect = pe_stage_flow_plus },
        .{ .id = .pe_stage_exit_minus, .rect = pe_stage_exit_minus },
        .{ .id = .pe_stage_exit_plus, .rect = pe_stage_exit_plus },
        .{ .id = .pe_apply, .rect = pe_apply },
        .{ .id = .pe_profile_delete_or_reset, .rect = pe_profile_del_reset },
        .{ .id = .pe_back, .rect = pe_back },
        .{ .id = .nav_home, .rect = nav_home },
        .{ .id = .nav_live, .rect = nav_live },
        .{ .id = .nav_settings, .rect = nav_settings },
    };

    pub const profile_edit_overview_targets = [_]HitTarget{
        .{ .id = .pe_profile_rename, .rect = pe_profile_rename },
        .{ .id = .pe_mode_stages, .rect = pe_mode_stages },
        .{ .id = .pe_mode_overview, .rect = pe_mode_overview },
        .{ .id = .pe_profile_new, .rect = pe_profile_new },
        .{ .id = .pe_temp_minus, .rect = pe_temp_minus },
        .{ .id = .pe_temp_plus, .rect = pe_temp_plus },
        .{ .id = .pe_yield_minus, .rect = pe_yield_minus },
        .{ .id = .pe_yield_plus, .rect = pe_yield_plus },
        .{ .id = .pe_dose_minus, .rect = pe_dose_minus },
        .{ .id = .pe_dose_plus, .rect = pe_dose_plus },
        .{ .id = .pe_stop_mode_cycle, .rect = pe_stop_mode_cycle },
        .{ .id = .pe_pi_minus, .rect = pe_pi_minus },
        .{ .id = .pe_pi_plus, .rect = pe_pi_plus },
        .{ .id = .pe_bloom_minus, .rect = pe_bloom_minus },
        .{ .id = .pe_bloom_plus, .rect = pe_bloom_plus },
        .{ .id = .pe_apply, .rect = pe_apply },
        .{ .id = .pe_profile_delete_or_reset, .rect = pe_profile_del_reset },
        .{ .id = .pe_back, .rect = pe_back },
        .{ .id = .nav_home, .rect = nav_home },
        .{ .id = .nav_live, .rect = nav_live },
        .{ .id = .nav_settings, .rect = nav_settings },
    };

    pub const modal_targets = [_]HitTarget{
        .{ .id = .modal_confirm, .rect = modal_confirm },
        .{ .id = .modal_cancel, .rect = modal_cancel },
    };

    pub const kb_modal_targets = [_]HitTarget{
        .{ .id = .modal_confirm, .rect = kb_save },
        .{ .id = .modal_cancel, .rect = kb_cancel },
    };

    pub const maint_active_targets = [_]HitTarget{
        .{ .id = .maint_abort, .rect = maint_abort },
    };

    pub const KbKey = struct {
        rect: fb.Rect,
        code: u8, // printable ASCII, or 0x01 = SHIFT
        label: []const u8,
    };

    pub const kb_key_shift: u8 = 0x01;

    pub const kb_keys: [39]KbKey = buildKbKeys();

    fn buildKbKeys() [39]KbKey {
        @setEvalBranchQuota(2000);
        var keys: [39]KbKey = undefined;
        var k: usize = 0;

        // Row 0: 1..0 (10 keys, w=82, h=56, gap=9, x=60..961)
        const r0 = "1234567890";
        const r0_lbls = [10][]const u8{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "0" };
        for (r0, 0..) |ch, i| {
            keys[k] = .{ .rect = .{ .x = @intCast(60 + i * 91), .y = 160, .w = 82, .h = 56 }, .code = ch, .label = r0_lbls[i] };
            k += 1;
        }

        // Row 1: Q..P (10 keys, w=82, h=56, gap=9, x=60..961)
        const r1 = "QWERTYUIOP";
        const r1_lbls = [10][]const u8{ "Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P" };
        for (r1, 0..) |ch, i| {
            keys[k] = .{ .rect = .{ .x = @intCast(60 + i * 91), .y = 226, .w = 82, .h = 56 }, .code = ch, .label = r1_lbls[i] };
            k += 1;
        }

        // Row 2: A..L (9 keys centered, w=86, h=56, gap=9, x=88..934)
        const r2 = "ASDFGHJKL";
        const r2_lbls = [9][]const u8{ "A", "S", "D", "F", "G", "H", "J", "K", "L" };
        for (r2, 0..) |ch, i| {
            keys[k] = .{ .rect = .{ .x = @intCast(88 + i * 95), .y = 292, .w = 86, .h = 56 }, .code = ch, .label = r2_lbls[i] };
            k += 1;
        }

        // Row 3: SHIFT + Z..M + '-' + '/' (10 keys, w=82, h=56, gap=9, x=60..961)
        const r3_codes = [10]u8{ kb_key_shift, 'Z', 'X', 'C', 'V', 'B', 'N', 'M', '-', '/' };
        const r3_lbls = [10][]const u8{ "Aa", "Z", "X", "C", "V", "B", "N", "M", "-", "/" };
        for (r3_codes, 0..) |ch, i| {
            keys[k] = .{ .rect = .{ .x = @intCast(60 + i * 91), .y = 358, .w = 82, .h = 56 }, .code = ch, .label = r3_lbls[i] };
            k += 1;
        }

        return keys;
    }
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
        const cur = self.profile_table[@backingInt(self.selected_profile)].displayName();
        const n = @min(cur.len, self.kb_buf.len);
        @memcpy(self.kb_buf[0..n], cur[0..n]);
        self.kb_len = @intCast(n);
        self.kb_shift = (n == 0 or self.kb_buf[n - 1] == ' ');
        self.kb_armed_action = 0;
        self.modal = .rename_profile;
        self.focus_idx = 0;
        self.markFullRedraw();
    }

    pub fn kbDraft(self: *const Dashboard) []const u8 {
        return self.kb_buf[0..self.kb_len];
    }

    fn hitTestKeyboardAction(x: u16, y: u16) u8 {
        if (layout.kb_clear.contains(x, y)) return 0x02;
        if (layout.kb_space.contains(x, y)) return ' ';
        if (layout.kb_bksp.contains(x, y)) return 0x08;
        if (layout.kb_cancel.contains(x, y)) return 0x1B;
        if (layout.kb_save.contains(x, y)) return 0x0D;
        for (layout.kb_keys) |k| {
            if (k.rect.contains(x, y)) return k.code;
        }
        return 0;
    }

    fn applyKeyboardAction(self: *Dashboard, code: u8) void {
        switch (code) {
            0 => {},
            layout.kb_key_shift => {
                self.kb_shift = !self.kb_shift;
                self.markFullRedraw();
            },
            0x02 => { // CLEAR
                self.kb_len = 0;
                self.kb_shift = true;
                self.markFullRedraw();
            },
            0x08 => { // BKSP
                if (self.kb_len > 0) {
                    self.kb_len -= 1;
                    self.kb_shift = (self.kb_len == 0 or self.kb_buf[self.kb_len - 1] == ' ');
                    self.markFullRedraw();
                }
            },
            0x1B => { // CANCEL
                self.modal = .none;
                self.focus_idx = 0;
                self.markFullRedraw();
            },
            0x0D => { // SAVE
                const trimmed = std.mem.trim(u8, self.kbDraft(), " ");
                if (trimmed.len > 0) {
                    self.profile_table[@backingInt(self.selected_profile)].setName(trimmed);
                    self.setToast("PROFILE RENAMED", false);
                }
                self.modal = .none;
                self.focus_idx = 0;
                self.markFullRedraw();
            },
            else => {
                if (self.kb_len < self.kb_buf.len) {
                    var ch = code;
                    if (ch >= 'A' and ch <= 'Z' and !self.kb_shift) {
                        ch = ch + ('a' - 'A');
                    }
                    self.kb_buf[self.kb_len] = ch;
                    self.kb_len += 1;
                    // Auto-title-case after space or '-'/'/', lowercase otherwise
                    self.kb_shift = (ch == ' ' or ch == '-' or ch == '/');
                    self.markFullRedraw();
                }
            },
        }
    }

    pub fn activeTargets(self: *Dashboard) []const HitTarget {
        const mode = ipc.MachineMode.fromRaw(self.telemetry.mode);
        const base: []const HitTarget = if (self.modal == .rename_profile)
            &layout.kb_modal_targets
        else if (self.modal != .none)
            &layout.modal_targets
        else if (mode == .backflush or mode == .descale)
            &layout.maint_active_targets
        else switch (self.screen) {
            .home => if (mode == .steaming) &layout.home_steaming_targets else &layout.home_targets,
            .live_shot => if (mode == .brewing)
                &layout.live_targets
            else if (self.last_shot_summary.valid)
                &layout.live_summary_targets
            else
                &layout.live_idle_targets,
            .shot_history => &layout.shot_history_targets,
            .profile_edit => switch (self.profile_edit_mode) {
                .stages => &layout.profile_edit_stages_targets,
                .overview => &layout.profile_edit_overview_targets,
            },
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
        if (self.standby_dimmed and ipc.MachineMode.fromRaw(self.telemetry.mode) == .standby) {
            self.standby_dimmed = false;
            self.markFullRedraw();
            return .none;
        }

        switch (ev) {
            .touch => |raw_t| {
                self.rotary_focus_visible = false;
                const t = raw_t.clamped();
                if (self.modal == .rename_profile) {
                    switch (t.kind) {
                        .press => {
                            self.kb_armed_action = hitTestKeyboardAction(t.x, t.y);
                        },
                        .move => {
                            if (self.kb_armed_action != 0 and hitTestKeyboardAction(t.x, t.y) != self.kb_armed_action) {
                                self.kb_armed_action = 0;
                            }
                        },
                        .release => {
                            const armed = self.kb_armed_action;
                            self.kb_armed_action = 0;
                            if (armed != 0 and hitTestKeyboardAction(t.x, t.y) == armed) {
                                self.applyKeyboardAction(armed);
                            }
                        },
                    }
                    return .none;
                }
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
            .rotary => |rot| {
                self.rotary_focus_visible = true;
                self.markFullRedraw();
                return switch (rot) {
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
                };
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
                    self.setToast("SETTINGS LOCKED IN GUEST MODE", true);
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
                self.focus_idx = 1;
                self.markFullRedraw();
                return .none;
            },
            .set_tab_system => {
                self.settings_tab = .system;
                self.focus_idx = 2;
                self.markFullRedraw();
                return .none;
            },
            .open_profile_edit => {
                if (self.guest_mode) {
                    self.setToast("PROFILE EDIT LOCKED IN GUEST MODE", true);
                    return .none;
                }
                const prof = self.profile_table[@backingInt(self.selected_profile)];
                if (self.edit_stage_idx >= prof.stage_count) self.edit_stage_idx = 0;
                self.screen = .profile_edit;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .none;
            },
            .home_new_profile, .pe_profile_new => {
                if (self.guest_mode) {
                    self.setToast("PROFILE CREATE LOCKED IN GUEST MODE", true);
                    return .none;
                }
                _ = self.createNewCustomProfile();
                return .none;
            },
            .pe_mode_stages => {
                self.profile_edit_mode = .stages;
                self.focus_idx = 1;
                self.markFullRedraw();
                return .none;
            },
            .pe_mode_overview => {
                self.profile_edit_mode = .overview;
                self.focus_idx = 2;
                self.markFullRedraw();
                return .none;
            },
            .pe_profile_delete_or_reset => {
                if (self.selected_profile.isCustom()) {
                    self.modal = .confirm_delete_profile;
                    self.focus_idx = 0;
                    self.markFullRedraw();
                    return .none;
                }
                const idx = @backingInt(self.selected_profile);
                self.profile_table[idx] = profiles.getDefault(self.selected_profile);
                self.edit_stage_idx = 0;
                self.setToast("PRESET RESTORED TO DEFAULT", false);
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_prev => {
                const sc = self.profile_table[@backingInt(self.selected_profile)].stage_count;
                if (sc > 0) {
                    self.edit_stage_idx = if (self.edit_stage_idx == 0) sc - 1 else self.edit_stage_idx - 1;
                }
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_next => {
                const sc = self.profile_table[@backingInt(self.selected_profile)].stage_count;
                if (sc > 0) {
                    self.edit_stage_idx = (self.edit_stage_idx + 1) % sc;
                }
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_add => {
                const p = &self.profile_table[@backingInt(self.selected_profile)];
                if (p.addStage()) {
                    self.edit_stage_idx = p.stage_count - 1;
                } else {
                    self.setToast("MAX 6 STAGES REACHED", true);
                }
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_del => {
                const p = &self.profile_table[@backingInt(self.selected_profile)];
                if (p.removeStage(self.edit_stage_idx)) {
                    if (self.edit_stage_idx >= p.stage_count) {
                        self.edit_stage_idx = p.stage_count - 1;
                    }
                } else {
                    self.setToast("MINIMUM 1 STAGE REQUIRED", true);
                }
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_ctrl_cycle => {
                self.profile_table[@backingInt(self.selected_profile)].cycleStageControl(self.edit_stage_idx);
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_exit_cycle => {
                self.profile_table[@backingInt(self.selected_profile)].cycleStageExit(self.edit_stage_idx);
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_start_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustStageStart(self.edit_stage_idx, -1);
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_start_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustStageStart(self.edit_stage_idx, 1);
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_end_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustStageEnd(self.edit_stage_idx, -1);
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_end_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustStageEnd(self.edit_stage_idx, 1);
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_dur_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustStageDuration(self.edit_stage_idx, -1);
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_dur_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustStageDuration(self.edit_stage_idx, 1);
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_temp_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustStageTempOffset(self.edit_stage_idx, -50);
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_temp_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustStageTempOffset(self.edit_stage_idx, 50);
                self.markFullRedraw();
                return .none;
            },
            .pe_profile_rename => {
                self.openRenameKeyboard();
                return .none;
            },
            .pe_stage_flow_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustStageLimitCap(self.edit_stage_idx, -1);
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_flow_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustStageLimitCap(self.edit_stage_idx, 1);
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_exit_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustStageExitValue(self.edit_stage_idx, -1);
                self.markFullRedraw();
                return .none;
            },
            .pe_stage_exit_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustStageExitValue(self.edit_stage_idx, 1);
                self.markFullRedraw();
                return .none;
            },
            .pe_dose_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustDose(-5);
                self.markFullRedraw();
                return .none;
            },
            .pe_dose_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustDose(5);
                self.markFullRedraw();
                return .none;
            },
            .pe_stop_mode_cycle => {
                const p = &self.profile_table[@backingInt(self.selected_profile)];
                p.stop_mode = p.stop_mode.next();
                self.markFullRedraw();
                return .none;
            },
            .profile_page_toggle => {
                const pages = self.profilePageCount();
                self.profile_page = (self.profile_page + 1) % pages;
                self.markFullRedraw();
                return .none;
            },
            .profile_0, .profile_1, .profile_2, .profile_3 => {
                const slot: u8 = @backingInt(cid) - @backingInt(ControlId.profile_0);
                const idx: u8 = self.profile_page * 4 + slot;
                if (idx >= profiles.profile_count and !self.custom_slot_used[idx - profiles.profile_count]) {
                    // Empty custom slot -> tap creates a new custom profile!
                    _ = self.createNewCustomProfile();
                    return .none;
                }
                const pid = profiles.ProfileId.fromIndex(idx);
                self.selected_profile = pid;
                self.pending_profile_upload = true;
                const prof = self.profile_table[idx];
                self.queueCommand(.{
                    .cmd_type = @backingInt(ipc.CommandType.select_profile),
                    .profile_id = pid.m33CompatSlot(),
                    .target_brew_temp_c_x100 = prof.brew_temp_c_x100,
                    .target_pressure_bar_x1000 = prof.peak_pressure_mbar,
                    .target_steam_temp_c_x100 = self.steam_target_c_x100,
                    .auto_sleep_min = self.auto_sleep_min,
                });
                self.markFullRedraw();
                return .send_m33_command;
            },
            .brew_temp_minus, .pe_temp_minus => {
                const idx = @backingInt(self.selected_profile);
                self.profile_table[idx].adjustBrewTemp(-50);
                self.markFullRedraw();
                return self.emitBrewTempOnly();
            },
            .brew_temp_plus, .pe_temp_plus => {
                const idx = @backingInt(self.selected_profile);
                self.profile_table[idx].adjustBrewTemp(50);
                self.markFullRedraw();
                return self.emitBrewTempOnly();
            },
            .yield_minus, .pe_yield_minus => {
                const idx = @backingInt(self.selected_profile);
                self.profile_table[idx].adjustActiveStopTarget(-1);
                self.markFullRedraw();
                return .none;
            },
            .yield_plus, .pe_yield_plus => {
                const idx = @backingInt(self.selected_profile);
                self.profile_table[idx].adjustActiveStopTarget(1);
                self.markFullRedraw();
                return .none;
            },
            .pe_pi_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustPreinfuseS(-1);
                self.markFullRedraw();
                return .none;
            },
            .pe_pi_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustPreinfuseS(1);
                self.markFullRedraw();
                return .none;
            },
            .pe_bloom_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustBloomS(-1);
                self.markFullRedraw();
                return .none;
            },
            .pe_bloom_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustBloomS(1);
                self.markFullRedraw();
                return .none;
            },
            .pe_peak_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustPeakPressure(-500);
                self.markFullRedraw();
                return .none;
            },
            .pe_peak_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustPeakPressure(500);
                self.markFullRedraw();
                return .none;
            },
            .pe_end_minus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustEndPressure(-500);
                self.markFullRedraw();
                return .none;
            },
            .pe_end_plus => {
                self.profile_table[@backingInt(self.selected_profile)].adjustEndPressure(500);
                self.markFullRedraw();
                return .none;
            },
            .pe_apply => {
                const idx = @backingInt(self.selected_profile);
                const prof = self.profile_table[idx];
                self.pending_profile_upload = true;
                self.queueCommand(.{
                    .cmd_type = @backingInt(ipc.CommandType.set_targets),
                    .profile_id = self.selected_profile.m33CompatSlot(),
                    .target_brew_temp_c_x100 = prof.brew_temp_c_x100,
                    .target_steam_temp_c_x100 = 0,
                    .target_pressure_bar_x1000 = prof.peak_pressure_mbar,
                });
                self.setToast("PROFILE APPLIED", false);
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
                    self.setToast("COOL BOILER BEFORE BACKFLUSH", true);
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
                    self.setToast("STOP BREW/STEAM BEFORE DESCALE", true);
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
                    .confirm_delete_profile => {
                        _ = self.deleteActiveCustomProfile();
                        return .none;
                    },
                    .rename_profile => {
                        self.applyKeyboardAction(0x0D);
                        return .none;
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
                self.setToast("MAINTENANCE ABORTED", false);
                self.markFullRedraw();
                return .send_m33_command;
            },
            .ble_tare, .live_tare => {
                self.scale.weight_g_x10 = 0;
                self.markFullRedraw();
                return .ble_tare;
            },
            .manual_stop => {
                const cur = ipc.MachineMode.fromRaw(self.telemetry.mode);
                if (cur != .brewing and self.last_shot_summary.valid) {
                    self.screen = .home;
                    self.focus_idx = 0;
                    self.markFullRedraw();
                    return .none;
                }
                self.queueCommand(.{
                    .cmd_type = @backingInt(ipc.CommandType.stop_shot),
                });
                return .send_m33_command;
            },
            .sched_day_prev => {
                self.edit_day = if (self.edit_day == 0) 6 else self.edit_day - 1;
                self.markFullRedraw();
                return .none;
            },
            .sched_day_next => {
                self.edit_day = (self.edit_day + 1) % 7;
                self.markFullRedraw();
                return .none;
            },
            .sched_enable => {
                self.schedule[self.edit_day].enabled ^= 1;
                self.schedule_dirty = true;
                self.markFullRedraw();
                return .none;
            },
            .sched_copy_wkday => {
                const src = self.schedule[self.edit_day];
                var d: usize = 1;
                while (d <= 5) : (d += 1) {
                    self.schedule[d] = src;
                }
                self.schedule_dirty = true;
                self.setToast("COPIED TO MON-FRI", false);
                self.markFullRedraw();
                return .none;
            },
            .sched_hour_minus => {
                const h = self.schedule[self.edit_day].hour;
                self.schedule[self.edit_day].hour = if (h == 0) 23 else h - 1;
                self.schedule_dirty = true;
                self.markFullRedraw();
                return .none;
            },
            .sched_hour_plus => {
                self.schedule[self.edit_day].hour = (self.schedule[self.edit_day].hour + 1) % 24;
                self.schedule_dirty = true;
                self.markFullRedraw();
                return .none;
            },
            .sched_min_minus => {
                const m = self.schedule[self.edit_day].minute;
                self.schedule[self.edit_day].minute = if (m == 0) 59 else m - 1;
                self.schedule_dirty = true;
                self.markFullRedraw();
                return .none;
            },
            .sched_min_plus => {
                self.schedule[self.edit_day].minute = (self.schedule[self.edit_day].minute + 1) % 60;
                self.schedule_dirty = true;
                self.markFullRedraw();
                return .none;
            },
            .sched_vacation => {
                self.vacation_mode = !self.vacation_mode;
                self.markFullRedraw();
                return self.emitScheduleFlags();
            },
            .sched_skip_next => {
                self.skip_next_wake = !self.skip_next_wake;
                self.markFullRedraw();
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
                self.setToast("SCHEDULE SAVED", false);
                self.markFullRedraw();
                return .send_m33_command;
            },
            .autosleep_cycle => {
                self.autosleep_idx = (self.autosleep_idx + 1) % autosleep_options.len;
                self.auto_sleep_min = autosleep_options[self.autosleep_idx];
                self.schedule_dirty = true;
                self.markFullRedraw();
                return .none;
            },
            .clock_hour_plus => {
                self.edit_clock_hour = (self.edit_clock_hour + 1) % 24;
                self.markFullRedraw();
                return .none;
            },
            .clock_min_plus => {
                self.edit_clock_min = (self.edit_clock_min + 1) % 60;
                self.markFullRedraw();
                return .none;
            },
            .clock_tz_cycle => {
                self.tz_idx = (self.tz_idx + 1) % tz_presets.len;
                self.markFullRedraw();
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
                self.setToast("CLOCK UPDATED", false);
                self.markFullRedraw();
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
                self.markFullRedraw();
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
                self.markFullRedraw();
                return .send_m33_command;
            },
            .ble_pair_toggle => {
                self.scale.status = if (self.scale.status == .disconnected) .scanning else .disconnected;
                self.markFullRedraw();
                return .ble_scan_toggle;
            },
            .ble_autotare_toggle => {
                self.scale.auto_tare = !self.scale.auto_tare;
                self.markFullRedraw();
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
                self.setToast(if (self.guest_mode) "GUEST MODE ON" else "GUEST MODE OFF", false);
                self.markFullRedraw();
                return .none;
            },
            .sys_settings_lock => {
                self.settings_locked = !self.settings_locked;
                self.setToast(if (self.settings_locked) "SETTINGS LOCKED" else "SETTINGS UNLOCKED", false);
                self.markFullRedraw();
                return .none;
            },
            .sys_dim_standby => {
                self.standby_screensaver_enabled = !self.standby_screensaver_enabled;
                self.markFullRedraw();
                return .none;
            },
            .home_steam_water => {
                const cur = ipc.MachineMode.fromRaw(self.telemetry.mode);
                const next_mode: ipc.MachineMode = switch (cur) {
                    .steaming => .hot_water,
                    .hot_water => .ready,
                    else => .steaming,
                };
                self.queueCommand(.{
                    .cmd_type = @backingInt(ipc.CommandType.set_mode),
                    .requested_mode = @backingInt(next_mode),
                    .target_brew_temp_c_x100 = 0,
                    .target_pressure_bar_x1000 = 0,
                    .target_steam_temp_c_x100 = self.steam_target_c_x100,
                    .auto_sleep_min = self.auto_sleep_min,
                });
                self.setToast(switch (next_mode) {
                    .steaming => "STEAM MODE REQUESTED",
                    .hot_water => "HOT WATER MODE REQUESTED",
                    else => "BREW READY MODE REQUESTED",
                }, false);
                self.markFullRedraw();
                return .send_m33_command;
            },
            .live_history => {
                self.screen = .shot_history;
                self.history_page = 0;
                self.history_selected_idx = 0;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .none;
            },
            .live_clear_summary => {
                self.last_shot_summary = .{};
                self.shot_chart.clear();
                self.focus_idx = 0;
                self.setToast("SHOT SUMMARY CLEARED", false);
                self.markFullRedraw();
                return .none;
            },
            .hist_back => {
                self.screen = .live_shot;
                self.focus_idx = 0;
                self.markFullRedraw();
                return .none;
            },
            .hist_clear => {
                self.shot_history.clear();
                self.history_selected_idx = 0;
                self.history_page = 0;
                self.setToast("SHOT HISTORY CLEARED", false);
                self.markFullRedraw();
                return .none;
            },
            .hist_prev_page => {
                if (self.history_page > 0) {
                    self.history_page -= 1;
                    self.history_selected_idx = @as(usize, self.history_page) * 6;
                }
                self.markFullRedraw();
                return .none;
            },
            .hist_next_page => {
                const max_page: u8 = if (self.shot_history.count == 0) 0 else @intCast((self.shot_history.count - 1) / 6);
                if (self.history_page < max_page) {
                    self.history_page += 1;
                    self.history_selected_idx = @as(usize, self.history_page) * 6;
                }
                self.markFullRedraw();
                return .none;
            },
            .hist_row_0, .hist_row_1, .hist_row_2, .hist_row_3, .hist_row_4, .hist_row_5 => {
                const row_off: usize = @backingInt(cid) - @backingInt(ControlId.hist_row_0);
                const idx = @as(usize, self.history_page) * 6 + row_off;
                if (idx < self.shot_history.count) {
                    self.history_selected_idx = idx;
                    self.markFullRedraw();
                }
                return .none;
            },
            .sys_pressure_unit => {
                self.use_psi = !self.use_psi;
                self.markFullRedraw();
                return .none;
            },
            .sys_beeper_toggle => {
                self.beeper_enabled = !self.beeper_enabled;
                self.markFullRedraw();
                return .none;
            },
            .sys_brightness_minus => {
                self.brightness_pct = if (self.brightness_pct > 20) self.brightness_pct - 10 else 20;
                self.markFullRedraw();
                return .none;
            },
            .sys_brightness_plus => {
                self.brightness_pct = if (self.brightness_pct < 100) self.brightness_pct + 10 else 100;
                self.markFullRedraw();
                return .none;
            },
            .sys_pid_cycle => {
                self.pid_profile = self.pid_profile.next();
                self.setToast(self.pid_profile.label(), false);
                self.markFullRedraw();
                return .none;
            },
            .sys_descale_int_minus => {
                self.descale_interval_shots = if (self.descale_interval_shots > 50) self.descale_interval_shots - 50 else 50;
                self.markFullRedraw();
                return .none;
            },
            .sys_descale_int_plus => {
                self.descale_interval_shots = if (self.descale_interval_shots < 500) self.descale_interval_shots + 50 else 500;
                self.markFullRedraw();
                return .none;
            },
            .ota_action => return .ota_check_or_reboot,
            .fault_clear => {
                const rec = ipc.FaultFlags.recoveryKind(self.telemetry.fault_flags);
                if (rec == .power_cycle) {
                    self.setToast("POWER CYCLE REQUIRED", true);
                    return .none;
                }
                if (rec == .flip_switch) {
                    self.setToast("FLIP BREW/STEAM SWITCH OFF", true);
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
            .profile_id = self.selected_profile.m33CompatSlot(),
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
        if (!self.rotary_focus_visible) return false;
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
        // Standby stays deep dark OLED-style so it doesn't glow in a dark kitchen
        if (self.standby_dimmed and ipc.MachineMode.fromRaw(self.telemetry.mode) == .standby) {
            gfx.fillRect(mode, surf, .{ .x = 0, .y = 0, .w = fb.width, .h = fb.height }, .black, drw);
            var clk_buf: [16]u8 = undefined;
            const clk = formatClock(&clk_buf, self.telemetry.rtc_hour, self.telemetry.rtc_minute, self.use_12h_clock);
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

        self.renderTopBar(mode, surf, drw);

        const mach_mode = ipc.MachineMode.fromRaw(self.telemetry.mode);
        if (do_full) {
            switch (self.screen) {
                .home => self.renderHome(mode, surf, drw),
                .live_shot => self.renderLiveShot(mode, surf, drw),
                .settings => self.renderSettings(mode, surf, drw),
                .profile_edit => self.renderProfileEdit(mode, surf, drw),
                .shot_history => self.renderShotHistory(mode, surf, drw),
            }
        } else {
            switch (self.screen) {
                .home => self.renderHomeTempCard(mode, surf, drw),
                .live_shot => self.renderLiveShot(mode, surf, drw),
                .settings, .profile_edit, .shot_history => {},
            }
        }

        if (mach_mode == .backflush or mach_mode == .descale) {
            self.renderMaintenanceOverlay(mode, surf, mach_mode, drw);
        } else if (self.modal != .none) {
            self.renderModal(mode, surf, drw);
        }

        if (self.toast_len > 0 and self.modal == .none) {
            self.renderToast(mode, surf, drw);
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
                gfx.drawTextStyle(mode, surf, 20, 30, .caption, .text_primary, formatPlusMore(&mbuf, n_faults - 1));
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
        const clk = formatClock(&clk_buf, self.telemetry.rtc_hour, self.telemetry.rtc_minute, self.use_12h_clock);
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
            const slp = formatSleepMin(&slp_buf, (self.telemetry.auto_sleep_remaining_s + 59) / 60);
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
        gfx.drawTextStyle(mode, surf, 24, 224, .heading, .weight_gold, formatTenths(&wbuf, self.scale.weight_g_x10, " g"));
        gfx.drawTextStyle(mode, surf, 24, 260, .caption, .dim_text, self.scale.deviceName());

        gfx.drawTextStyle(mode, surf, 190, 202, .caption, .text_muted, "PRESSURE");
        var pbuf: [16]u8 = undefined;
        gfx.drawTextStyle(mode, surf, 190, 224, .heading, chart.col_pressure, self.formatPressure(&pbuf, self.telemetry.pressure_bar_x1000));
        var fbuf: [16]u8 = undefined;
        gfx.drawTextStyle(mode, surf, 190, 260, .caption, chart.col_flow, formatTenths(&fbuf, @intCast(self.telemetry.flow_ml_s_x100 / 10), " mL/s"));

        gfx.drawTextStyle(mode, surf, 358, 202, .caption, .text_muted, "RATIO");
        var rat_buf: [16]u8 = undefined;
        const ratio_x10: u16 = if (prof.dose_g_x10 > 0) @intCast((@as(u32, prof.target_yield_g_x10) * 10) / prof.dose_g_x10) else 20;
        gfx.drawTextStyle(mode, surf, 358, 224, .heading, .text_primary, formatRatio(&rat_buf, ratio_x10));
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
                .gravimetric, .manual => formatTenths(&ybuf, prof.target_yield_g_x10, " g"),
                .volumetric => formatIntSuffix(&ybuf, prof.target_volume_ml, " mL"),
                .timed => formatIntSuffix(&ybuf, prof.target_time_s, " s"),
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
        self.renderHomeTempCard(mode, surf, drw);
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
            self.renderGrindAdvisorBar(mode, surf, &prof, self.last_shot_summary, drw);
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
        gfx.drawTextStyle(mode, surf, 754, 96, .hero, .text_primary, formatShotTimer(&tm_buf, display_elapsed));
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
                .{ .k = "RATIO", .v = formatRatio(&fbuf, s.brewRatioX10()), .col = chart.col_flow },
                .{ .k = "YIELD", .v = formatTenths(&wbuf, s.final_weight_g_x10, " g"), .col = chart.col_weight },
                .{ .k = "AVG TEMP", .v = self.formatTemp(&tbuf, @as(i32, s.avg_temp_c_x10) * 10), .col = chart.col_temp },
            };
        } else .{
            .{ .k = "PRESSURE", .v = self.formatPressure(&pbuf, self.telemetry.pressure_bar_x1000), .col = chart.col_pressure },
            .{ .k = "FLOW", .v = formatTenths(&fbuf, @intCast(self.telemetry.flow_ml_s_x100 / 10), " mL/s"), .col = chart.col_flow },
            .{ .k = "YIELD", .v = formatTenths(&wbuf, self.scale.weight_g_x10, " g"), .col = chart.col_weight },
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
        const p_str = formatTenths(&p_str_buf, adv.peak_bar_x10, " bar");
        const f_str = formatTenths(&f_str_buf, adv.avg_flow_x10, " mL/s");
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
                const clk = formatClock(&clk_buf, shot.rtc_hour, shot.rtc_minute, self.use_12h_clock);
                const shot_num = self.shot_history.count - idx;
                const top_line = std.fmt.bufPrint(&top_buf, "#{d}  {s}  ({s})", .{ shot_num, p_name, clk }) catch p_name;
                gfx.drawTextStyle(mode, surf, r.x + 16, r.y + 12, .label, .text_primary, top_line);

                var tm_b: [16]u8 = undefined;
                var w_b: [16]u8 = undefined;
                var r_b: [16]u8 = undefined;
                var p_b: [16]u8 = undefined;
                var sub_buf: [64]u8 = undefined;
                const sub = std.fmt.bufPrint(&sub_buf, "{s} | {s} | {s} | {s}", .{
                    formatShotTimer(&tm_b, shot.elapsed_ms),
                    formatTenths(&w_b, shot.final_weight_g_x10, "g"),
                    formatRatio(&r_b, shot.brewRatioX10()),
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
                formatTenths(&d_b, sel.dose_g_x10, "g"),
                formatTenths(&y_b, sel.final_weight_g_x10, "g"),
            }) catch "";

            const DetailRow = struct { k: []const u8, v: []const u8, col: fb.ColorId };
            const drows = [_]DetailRow{
                .{ .k = "DURATION", .v = formatShotTimer(&tm_b, sel.elapsed_ms), .col = .text_primary },
                .{ .k = "FIRST DRIP", .v = formatShotTimer(&fd_b, sel.first_drip_ms), .col = .text_muted },
                .{ .k = "DOSE -> YIELD", .v = dy_str, .col = chart.col_weight },
                .{ .k = "BREW RATIO", .v = formatRatio(&rat_b, sel.brewRatioX10()), .col = chart.col_flow },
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
                    formatSignedTenths(&dt_s_buf, dt_ds, "s"),
                    formatSignedTenths(&dw_s_buf, dw_x10, "g"),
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
            self.renderProfileEditStages(mode, surf, &prof, drw);
        } else {
            self.renderProfileEditOverview(mode, surf, &prof, drw);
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
            .pressure => formatTenths(&b0, @intCast(st.pressure_start_mbar / 100), " bar"),
            .flow => formatTenths(&b0, @intCast(st.flow_start_ml_s_x100 / 10), " mL/s"),
            .soak => "0.0 (SOAK)",
        };
        const end_val = switch (st.control) {
            .pressure => formatTenths(&b1, @intCast(st.pressure_end_mbar / 100), " bar"),
            .flow => formatTenths(&b1, @intCast(st.flow_end_ml_s_x100 / 10), " mL/s"),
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
        gfx.drawTextCenteredStyle(mode, surf, .{ .x = 286, .y = 366, .w = 150, .h = 48 }, .label, .text_primary, formatIntSuffix(&b2, st.duration_s, " s"));
        drawFlatBtn(mode, surf, layout.pe_stage_dur_plus, .panel_alt, .border, self.isFocused(.pe_stage_dur_plus), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_dur_plus, .heading, .text_primary, "+");

        gfx.drawTextStyle(mode, surf, 536, 382, .caption, .text_muted, "PID TEMP OFFSET");
        drawFlatBtn(mode, surf, layout.pe_stage_temp_minus, .panel_alt, .border, self.isFocused(.pe_stage_temp_minus), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.pe_stage_temp_minus, .heading, .text_primary, "-");
        const td_x10: i32 = @divTrunc(@as(i32, st.temp_delta_c_x100), 10);
        const td_str = formatSignedTenths(&b3, td_x10, "\x7FC");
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
            .pressure => formatTenths(&b4, @intCast(st.flow_limit_ml_s_x100 / 10), " mL/s"),
            .flow => formatTenths(&b4, @intCast(st.pressure_limit_mbar / 100), " bar"),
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
            .time_s => formatIntSuffix(&b5, st.duration_s, " s"),
            .weight_g => formatTenths(&b5, if (st.exit_value_x10 > 0) st.exit_value_x10 else prof.target_yield_g_x10, " g"),
            .volume_ml => formatIntSuffix(&b5, if (st.exit_value_x10 > 0) st.exit_value_x10 / 10 else prof.target_volume_ml, " mL"),
            .pressure_ge => formatTenths(&b5, if (st.exit_value_x10 > 0) st.exit_value_x10 else 40, " bar"),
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
            .gravimetric, .manual => formatTenths(&b1, prof.target_yield_g_x10, " g"),
            .volumetric => formatIntSuffix(&b1, prof.target_volume_ml, " mL"),
            .timed => formatIntSuffix(&b1, prof.target_time_s, " s"),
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
        gfx.drawTextCenteredStyle(mode, surf, .{ .x = 286, .y = 332, .w = 150, .h = 50 }, .heading, .text_primary, formatTenths(&b2, prof.dose_g_x10, " g"));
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
        gfx.drawTextCenteredStyle(mode, surf, .{ .x = 286, .y = 410, .w = 150, .h = 50 }, .heading, .pressure_cyan, formatIntSuffix(&b3, prof.preinfuse_s, " s"));
        drawFlatBtn(mode, surf, layout.pe_pi_plus, .panel_alt, .border, self.isFocused(.pe_pi_plus), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.pe_pi_plus, .heading, .text_primary, "+");

        gfx.drawTextStyle(mode, surf, 536, 426, .caption, .text_muted, "BLOOM SOAK");
        drawFlatBtn(mode, surf, layout.pe_bloom_minus, .panel_alt, .border, self.isFocused(.pe_bloom_minus), drw);
        gfx.drawTextCenteredStyle(mode, surf, layout.pe_bloom_minus, .heading, .text_primary, "-");
        gfx.drawTextCenteredStyle(mode, surf, .{ .x = 790, .y = 410, .w = 156, .h = 50 }, .heading, .flow_emerald, formatIntSuffix(&b4, prof.bloom_s, " s"));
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
        const wake_str = formatClock(&cbuf, d.hour, d.minute, self.use_12h_clock);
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
        const albl = if (self.auto_sleep_min == 0) "AUTO-SLEEP: OFF" else formatSleepOpt(&abuf, self.auto_sleep_min);
        gfx.drawTextCenteredStyle(mode, surf, layout.autosleep_cycle, .label, .text_primary, albl);

        gfx.drawHLine(mode, surf, 513, 248, 511, .border, drw);

        gfx.drawTextStyle(mode, surf, 536, 272, .caption, .text_muted, "CLOCK & TIMEZONE");
        gfx.drawTextRightStyle(mode, surf, 1000, 272, .caption, .text_primary, tz_presets[self.tz_idx].label);
        var clk_only: [16]u8 = undefined;
        const c_only = formatClock(&clk_only, self.edit_clock_hour, self.edit_clock_min, self.use_12h_clock);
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
            self.renderRenameKeyboardModal(mode, surf, drw);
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
            const cyc_str = formatCycle(&cbuf, self.backflush_ctrl.current_cycle, self.backflush_ctrl.cfg.total_cycles);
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

    fn formatTemp(self: *const Dashboard, buf: *[16]u8, temp_c_x100: i32) []const u8 {
        if (self.use_fahrenheit) {
            const f_x10: i32 = @divTrunc(temp_c_x100 * 9, 50) + 320;
            return formatTenths(buf, f_x10, "\x7FF");
        }
        return formatTenths(buf, @divTrunc(temp_c_x100, 10), "\x7FC");
    }

    fn formatPressure(self: *const Dashboard, buf: *[16]u8, pressure_bar_x1000: u32) []const u8 {
        if (self.use_psi) {
            // 1 bar = 14.5038 psi -> psi_x10 = (mbar * 145) / 10000
            const psi_x10: i32 = @intCast((@as(u64, pressure_bar_x1000) * 145) / 10_000);
            return formatTenths(buf, psi_x10, " psi");
        }
        return formatTenths(buf, @intCast(pressure_bar_x1000 / 100), " bar");
    }

    fn formatProfileSummary(self: *const Dashboard, buf: *[56]u8, prof: *const profiles.Profile) []const u8 {
        var tbuf: [16]u8 = undefined;
        var ybuf: [16]u8 = undefined;
        var p0buf: [16]u8 = undefined;
        var p1buf: [16]u8 = undefined;
        const ts = self.formatTemp(&tbuf, prof.brew_temp_c_x100);
        const ys = formatTenths(&ybuf, prof.target_yield_g_x10, "g");
        const p0 = formatTenths(&p0buf, @intCast(prof.peak_pressure_mbar / 100), "");
        if (prof.id == .slayer) {
            var fbuf: [16]u8 = undefined;
            const fs = formatTenths(&fbuf, @intCast(prof.stages[0].flow_start_ml_s_x100 / 10), "mL/s");
            const p1 = formatTenths(&p1buf, @intCast(prof.end_pressure_mbar / 100), "");
            return std.fmt.bufPrint(buf, "{s} | {s} PI | {s}-{s} bar | {s}", .{ ts, fs, p0, p1, ys }) catch prof.short_desc;
        }
        if (prof.end_pressure_mbar < prof.peak_pressure_mbar) {
            const p1 = formatTenths(&p1buf, @intCast(prof.end_pressure_mbar / 100), "");
            if (prof.bloom_s > 0) {
                return std.fmt.bufPrint(buf, "{s} | {d}s bloom | {s}-{s} bar | {s}", .{ ts, prof.bloom_s, p0, p1, ys }) catch prof.short_desc;
            }
            return std.fmt.bufPrint(buf, "{s} | {s}-{s} bar | {s} / {d}s", .{ ts, p0, p1, ys, prof.target_time_s }) catch prof.short_desc;
        }
        return std.fmt.bufPrint(buf, "{s} | {s} bar | {s} / {d}s", .{ ts, p0, ys, prof.target_time_s }) catch prof.short_desc;
    }
};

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
    return std.fmt.bufPrint(buf, "+{d} MORE ALERTS", .{extra}) catch "+MORE";
}

fn formatSleepMin(buf: *[16]u8, mins: u32) []const u8 {
    return std.fmt.bufPrint(buf, "Sleep {d}m", .{mins}) catch "Sleep";
}

fn formatSleepOpt(buf: *[24]u8, mins: u8) []const u8 {
    return std.fmt.bufPrint(buf, "AUTO-SLEEP: {d} MIN", .{mins}) catch "AUTO-SLEEP";
}

fn formatCycle(buf: *[32]u8, cur: u8, tot: u8) []const u8 {
    return std.fmt.bufPrint(buf, "CYCLE {d} OF {d}", .{ @max(@as(u8, 1), cur), tot }) catch "CYCLE";
}

fn formatIntSuffix(buf: *[16]u8, val: u16, suffix: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d}{s}", .{ val, suffix }) catch suffix;
}

fn formatSignedTenths(buf: *[16]u8, val_x10: i32, suffix: []const u8) []const u8 {
    if (val_x10 >= 0) {
        buf[0] = '+';
        var sub: [16]u8 = undefined;
        const s = formatTenths(&sub, val_x10, suffix);
        const take = @min(s.len, buf.len - 1);
        @memcpy(buf[1 .. 1 + take], s[0..take]);
        return buf[0 .. 1 + take];
    }
    return formatTenths(buf, val_x10, suffix);
}

fn formatTenths(buf: *[16]u8, val_x10: i32, suffix: []const u8) []const u8 {
    var pos: usize = 0;
    const mag: u32 = @abs(val_x10);
    if (val_x10 < 0) {
        buf[pos] = '-';
        pos += 1;
    }
    const whole: u32 = mag / 10;
    const frac: u8 = @intCast(mag % 10);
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
    // 1. Validate every keyboard key + action button has >=48px touch size and zero overlaps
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

    // 2. End-to-end on-screen keyboard rename: clone Blooming -> RENAME -> CLEAR -> type "Kona" -> SAVE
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

    // 3. Whole-shot Weight -> Volume -> Time -> Manual stop trigger & per-stage Exit At / Pressure Cap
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

test "RA8FW-2652: Profile Editor & Home stepper value boxes give >= 12px clearance on both sides" {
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

test "RA8FW-2654 & RA8FW-2658: Settings tab focus tracks active tab, single rotary focus ring, and single OTA button" {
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

test "RA8FW-2655 & RA8FW-2656: Shot History viewer, Steam/H2O shortcut, Sleep 45m, and System display/PID settings" {
    var dash = Dashboard.init();

    // Sleep countdown expands Slp -> Sleep
    var slp_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("Sleep 45m", formatSleepMin(&slp_buf, 45));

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
