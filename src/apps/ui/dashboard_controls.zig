//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Touch/rotary input routing, on-screen keyboard handling, and control activation
//! for the 1024x600 espresso dashboard.

const std = @import("std");
const ipc = @import("schedule.zig");
const profiles = @import("profiles.zig");
const input = @import("input.zig");
const backflush = @import("backflush.zig");
const labels = @import("dashboard_labels.zig");
const ui_layout = @import("dashboard_layout.zig");
const Dashboard = @import("dashboard.zig").Dashboard;

const layout = ui_layout.layout;
const ControlId = ui_layout.ControlId;
const HitTarget = ui_layout.HitTarget;
const UiAction = ui_layout.UiAction;
const tz_presets = labels.tz_presets;
const autosleep_options = labels.autosleep_options;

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

pub fn hitTestKeyboardAction(x: u16, y: u16) u8 {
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

pub fn applyKeyboardAction(self: *Dashboard, code: u8) void {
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
                            applyKeyboardAction(self, armed);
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
            queueCommand(self, .{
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
            return emitBrewTempOnly(self);
        },
        .brew_temp_plus, .pe_temp_plus => {
            const idx = @backingInt(self.selected_profile);
            self.profile_table[idx].adjustBrewTemp(50);
            self.markFullRedraw();
            return emitBrewTempOnly(self);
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
            queueCommand(self, .{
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
            queueCommand(self, .{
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
                    queueCommand(self, .{
                        .cmd_type = @backingInt(ipc.CommandType.start_backflush),
                    });
                    return .send_m33_command;
                },
                .confirm_descale => {
                    self.descale_ctrl.start();
                    self.descale_active = true;
                    queueCommand(self, .{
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
                    applyKeyboardAction(self, 0x0D);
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
            queueCommand(self, .{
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
            queueCommand(self, .{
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
            return emitScheduleFlags(self);
        },
        .sched_skip_next => {
            self.skip_next_wake = !self.skip_next_wake;
            self.markFullRedraw();
            return emitScheduleFlags(self);
        },
        .sched_save => {
            self.schedule_dirty = false;
            queueCommand(self, .{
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
            queueCommand(self, .{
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
            queueCommand(self, .{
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
            queueCommand(self, .{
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
            queueCommand(self, .{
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
            queueCommand(self, .{
                .cmd_type = @backingInt(ipc.CommandType.clear_faults),
            });
            return .send_m33_command;
        },
    }
}

pub fn emitBrewTempOnly(self: *Dashboard) UiAction {
    const idx = @backingInt(self.selected_profile);
    queueCommand(self, .{
        .cmd_type = @backingInt(ipc.CommandType.set_targets),
        .profile_id = self.selected_profile.m33CompatSlot(),
        .target_brew_temp_c_x100 = self.profile_table[idx].brew_temp_c_x100,
        .target_steam_temp_c_x100 = 0,
        .target_pressure_bar_x1000 = 0,
    });
    return .send_m33_command;
}

pub fn emitScheduleFlags(self: *Dashboard) UiAction {
    const flags: u8 = (if (self.vacation_mode) ipc.ScheduleFlags.vacation else 0) |
        (if (self.skip_next_wake) ipc.ScheduleFlags.skip_next_wake else 0);
    queueCommand(self, .{
        .cmd_type = @backingInt(ipc.CommandType.set_schedule_flags),
        .requested_mode = flags,
    });
    return .send_m33_command;
}

pub fn queueCommand(self: *Dashboard, partial: ipc.Command) void {
    var cmd = partial;
    cmd.cmd_id = self.next_cmd_id;
    self.next_cmd_id +%= 1;
    if (self.next_cmd_id == 0) self.next_cmd_id = 1;
    self.pending_cmd = cmd;
}

pub fn isFocused(self: *Dashboard, cid: ControlId) bool {
    if (!self.rotary_focus_visible) return false;
    const targets = self.activeTargets();
    if (targets.len == 0) return false;
    return targets[self.focus_idx % targets.len].id == cid;
}
