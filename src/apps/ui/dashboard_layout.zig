//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! 1024x600 Swiss hairline layout geometry, screen enums, and touch hit-target tables.

const fb = @import("framebuffer.zig");

pub const Screen = enum(u8) {
    home = 0,
    live_shot = 1,
    settings = 2,
    profile_edit = 3,
    shot_history = 4,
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
