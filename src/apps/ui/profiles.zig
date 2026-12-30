//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Complete Traditional + Modern + Custom espresso extraction profile engine
//! (8 built-in presets + up to 4 user-created custom profiles, up to 6 editable
//! stages per profile with per-stage Pressure / Flow / Soak control, linear
//! ramps, per-stage PID temp offset, exit triggers, and gravimetric/volumetric
//! stop modes).

const std = @import("std");
const schedule = @import("schedule.zig");

pub const profile_count: usize = 8; // built-in presets
pub const max_profiles: usize = 12; // 8 built-in + 4 custom slots
pub const max_stages: usize = 6;

pub const min_brew_temp_c_x100: i32 = 8500;
pub const max_brew_temp_c_x100: i32 = 9800;
pub const min_steam_temp_c_x100: i32 = 13500;
pub const max_steam_temp_c_x100: i32 = 15000;
pub const max_pressure_bar_x1000: u32 = 12000;
pub const min_yield_g_x10: u16 = 100;
pub const max_yield_g_x10: u16 = 1200;
pub const min_volume_ml: u16 = 15;
pub const max_volume_ml: u16 = 150;
pub const min_target_time_s: u16 = 10;
pub const max_target_time_s: u16 = 90;
pub const min_dose_g_x10: u16 = 70;
pub const max_dose_g_x10: u16 = 240;
pub const max_name_len: usize = 20;

pub const ProfileId = enum(u8) {
    flat_9bar = 0,
    blooming = 1,
    londinium = 2,
    turbo = 3,
    solo = 4,
    ristretto = 5,
    lungo = 6,
    slayer = 7,
    custom_0 = 8,
    custom_1 = 9,
    custom_2 = 10,
    custom_3 = 11,

    pub fn fromIndex(idx: u8) ProfileId {
        return switch (idx) {
            0 => .flat_9bar,
            1 => .blooming,
            2 => .londinium,
            3 => .turbo,
            4 => .solo,
            5 => .ristretto,
            6 => .lungo,
            7 => .slayer,
            8 => .custom_0,
            9 => .custom_1,
            10 => .custom_2,
            else => .custom_3,
        };
    }

    pub fn isCustom(self: ProfileId) bool {
        return @backingInt(self) >= profile_count;
    }

    /// Maps extended UI profiles onto M33 v1 IPC base slots (0..3) while
    /// explicit brew temp & peak pressure targets travel alongside in Command.
    pub fn m33CompatSlot(self: ProfileId) u8 {
        return switch (self) {
            .flat_9bar, .solo, .ristretto => 0,
            .blooming => 1,
            .londinium, .lungo, .slayer, .custom_0, .custom_1, .custom_2, .custom_3 => 2,
            .turbo => 3,
        };
    }
};

pub const ProfileCategory = enum(u8) {
    traditional = 0,
    modern = 1,
    custom = 2,

    pub fn label(self: ProfileCategory) []const u8 {
        return switch (self) {
            .traditional => "TRADITIONAL",
            .modern => "MODERN",
            .custom => "CUSTOM",
        };
    }
};

pub const ControlMode = enum(u8) {
    pressure = 0,
    flow = 1,
    soak = 2,

    pub fn label(self: ControlMode) []const u8 {
        return switch (self) {
            .pressure => "PRESSURE",
            .flow => "FLOW",
            .soak => "SOAK",
        };
    }

    pub fn next(self: ControlMode) ControlMode {
        return switch (self) {
            .pressure => .flow,
            .flow => .soak,
            .soak => .pressure,
        };
    }
};

pub const ExitCondition = enum(u8) {
    time_s = 0,
    pressure_ge = 1,
    volume_ml = 2,
    weight_g = 3,

    pub fn label(self: ExitCondition) []const u8 {
        return switch (self) {
            .time_s => "TIME",
            .pressure_ge => "PRESS >=",
            .volume_ml => "VOL mL",
            .weight_g => "WEIGHT g",
        };
    }

    pub fn next(self: ExitCondition) ExitCondition {
        return switch (self) {
            .time_s => .pressure_ge,
            .pressure_ge => .volume_ml,
            .volume_ml => .weight_g,
            .weight_g => .time_s,
        };
    }
};

pub const StopMode = enum(u8) {
    gravimetric = 0,
    volumetric = 1,
    timed = 2,
    manual = 3,

    pub fn label(self: StopMode) []const u8 {
        return switch (self) {
            .gravimetric => "WEIGHT",
            .volumetric => "VOLUME",
            .timed => "TIME",
            .manual => "MANUAL",
        };
    }

    pub fn next(self: StopMode) StopMode {
        return switch (self) {
            .gravimetric => .volumetric,
            .volumetric => .timed,
            .timed => .manual,
            .manual => .gravimetric,
        };
    }
};

pub const ShotPhase = enum(u8) {
    idle = 0,
    preinfuse = 1,
    bloom = 2,
    extract = 3,
    decline = 4,
    done = 5,

    pub fn fromRaw(raw: u8) ShotPhase {
        return switch (raw) {
            0 => .idle,
            1 => .preinfuse,
            2 => .bloom,
            3 => .extract,
            4 => .decline,
            else => .done,
        };
    }

    pub fn label(self: ShotPhase) []const u8 {
        return switch (self) {
            .idle => "IDLE",
            .preinfuse => "PRE-INFUSE",
            .bloom => "BLOOM",
            .extract => "EXTRACT",
            .decline => "DECLINE",
            .done => "COMPLETE",
        };
    }

    pub fn shortLabel(self: ShotPhase) []const u8 {
        return switch (self) {
            .idle => "IDLE",
            .preinfuse => "PRE",
            .bloom => "BLOOM",
            .extract => "EXTR",
            .decline => "DECL",
            .done => "DONE",
        };
    }
};

pub const Stage = struct {
    phase: ShotPhase = .idle,
    control: ControlMode = .pressure,
    exit_cond: ExitCondition = .time_s,
    duration_s: u16 = 0,
    exit_value_x10: u16 = 0,
    pressure_start_mbar: u32 = 0,
    pressure_end_mbar: u32 = 0,
    pressure_limit_mbar: u32 = 9000,
    flow_start_ml_s_x100: u16 = 200,
    flow_end_ml_s_x100: u16 = 200,
    flow_limit_ml_s_x100: u16 = 350,
    temp_delta_c_x100: i16 = 0,
};

pub const Profile = struct {
    id: ProfileId,
    category: ProfileCategory = .traditional,
    stop_mode: StopMode = .gravimetric,
    is_builtin: bool = true,
    name: []const u8,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    short_desc: []const u8,
    brew_temp_c_x100: i32,
    peak_pressure_mbar: u32,
    end_pressure_mbar: u32,
    preinfuse_s: u16,
    preinfuse_pressure_mbar: u32,
    bloom_s: u16,
    dose_g_x10: u16,
    target_yield_g_x10: u16,
    target_volume_ml: u16 = 45,
    target_time_s: u16,
    target_time_min_s: u16 = 25,
    target_time_max_s: u16 = 35,
    stage_count: u8,
    stages: [max_stages]Stage,

    pub fn displayName(self: *const Profile) []const u8 {
        if (self.name_len > 0) return self.name_buf[0..self.name_len];
        return self.name;
    }

    pub fn setName(self: *Profile, raw: []const u8) void {
        const trimmed = std.mem.trim(u8, raw, " ");
        if (trimmed.len == 0) return;
        const n = @min(trimmed.len, max_name_len);
        @memcpy(self.name_buf[0..n], trimmed[0..n]);
        self.name_len = @intCast(n);
    }

    pub fn stageSlice(self: *const Profile) []const Stage {
        return self.stages[0..self.stage_count];
    }

    pub fn totalDurationS(self: *const Profile) u16 {
        var tot: u16 = 0;
        for (self.stageSlice()) |st| tot +|= st.duration_s;
        return @max(@as(u16, 1), tot);
    }

    pub fn syncSummaryFromStages(self: *Profile) void {
        var tot_s: u16 = 0;
        var peak_p: u32 = 0;
        var last_p: u32 = 0;
        for (self.stageSlice()) |st| {
            tot_s +|= st.duration_s;
            if (st.control != .soak) {
                peak_p = @max(peak_p, @max(st.pressure_start_mbar, st.pressure_end_mbar));
                last_p = st.pressure_end_mbar;
            }
        }
        self.target_time_s = @max(@as(u16, 10), tot_s);
        self.target_time_min_s = if (self.target_time_s > 5) self.target_time_s - 5 else 5;
        self.target_time_max_s = self.target_time_s + 5;
        if (peak_p > 0) {
            self.peak_pressure_mbar = peak_p;
            self.end_pressure_mbar = @min(peak_p, @max(@as(u32, 1000), last_p));
        }
    }

    pub fn addStage(self: *Profile) bool {
        if (self.stage_count >= max_stages) return false;
        const prev = self.stages[self.stage_count - 1];
        const end_p = @max(@as(u32, 2000), prev.pressure_end_mbar);
        self.stages[self.stage_count] = .{
            .phase = .decline,
            .control = .pressure,
            .exit_cond = .time_s,
            .duration_s = 8,
            .pressure_start_mbar = end_p,
            .pressure_end_mbar = @max(@as(u32, 2000), end_p -| 2000),
            .flow_start_ml_s_x100 = 200,
            .flow_end_ml_s_x100 = 180,
            .flow_limit_ml_s_x100 = 300,
            .temp_delta_c_x100 = 0,
        };
        self.stage_count += 1;
        self.syncSummaryFromStages();
        return true;
    }

    pub fn removeStage(self: *Profile, idx: usize) bool {
        if (self.stage_count <= 1 or idx >= self.stage_count) return false;
        var i: usize = idx;
        while (i + 1 < self.stage_count) : (i += 1) {
            self.stages[i] = self.stages[i + 1];
        }
        self.stage_count -= 1;
        self.stages[self.stage_count] = .{};
        self.syncSummaryFromStages();
        return true;
    }

    pub fn cycleStageControl(self: *Profile, idx: usize) void {
        if (idx >= self.stage_count) return;
        const st = &self.stages[idx];
        st.control = st.control.next();
        switch (st.control) {
            .soak => {
                st.phase = .bloom;
                st.pressure_start_mbar = 0;
                st.pressure_end_mbar = 0;
                st.flow_limit_ml_s_x100 = 0;
            },
            .flow => {
                st.phase = if (idx == 0) .preinfuse else .extract;
                if (st.flow_start_ml_s_x100 == 0) st.flow_start_ml_s_x100 = 150;
                if (st.flow_end_ml_s_x100 == 0) st.flow_end_ml_s_x100 = 150;
                if (st.pressure_start_mbar == 0) st.pressure_start_mbar = 2000;
                if (st.pressure_end_mbar == 0) st.pressure_end_mbar = 2500;
                st.flow_limit_ml_s_x100 = @max(st.flow_start_ml_s_x100, st.flow_end_ml_s_x100);
            },
            .pressure => {
                st.phase = if (idx == 0) .preinfuse else if (st.pressure_end_mbar < st.pressure_start_mbar) .decline else .extract;
                if (st.pressure_start_mbar == 0) st.pressure_start_mbar = 8000;
                if (st.pressure_end_mbar == 0) st.pressure_end_mbar = 6000;
                if (st.flow_limit_ml_s_x100 == 0) st.flow_limit_ml_s_x100 = 350;
            },
        }
        self.syncSummaryFromStages();
    }

    pub fn cycleStageExit(self: *Profile, idx: usize) void {
        if (idx >= self.stage_count) return;
        const st = &self.stages[idx];
        st.exit_cond = st.exit_cond.next();
        switch (st.exit_cond) {
            .time_s => {},
            .pressure_ge => {
                if (st.exit_value_x10 < 10 or st.exit_value_x10 > 120) st.exit_value_x10 = 40;
            },
            .volume_ml => {
                if (st.exit_value_x10 < 50 or st.exit_value_x10 > 1500) st.exit_value_x10 = @as(u16, self.target_volume_ml) * 10;
            },
            .weight_g => {
                if (st.exit_value_x10 < 10 or st.exit_value_x10 > 1200) st.exit_value_x10 = self.target_yield_g_x10;
            },
        }
    }

    pub fn adjustStageExitValue(self: *Profile, idx: usize, delta_step: i32) void {
        if (idx >= self.stage_count) return;
        const st = &self.stages[idx];
        switch (st.exit_cond) {
            .time_s => self.adjustStageDuration(idx, delta_step),
            .pressure_ge => {
                const base: i32 = if (st.exit_value_x10 == 0) 40 else st.exit_value_x10;
                st.exit_value_x10 = @intCast(std.math.clamp(base + delta_step * 5, 10, 120));
            },
            .volume_ml => {
                const base: i32 = if (st.exit_value_x10 == 0) @as(i32, self.target_volume_ml) * 10 else st.exit_value_x10;
                st.exit_value_x10 = @intCast(std.math.clamp(base + delta_step * 20, 50, 1500));
            },
            .weight_g => {
                const base: i32 = if (st.exit_value_x10 == 0) @as(i32, self.target_yield_g_x10) else st.exit_value_x10;
                st.exit_value_x10 = @intCast(std.math.clamp(base + delta_step * 10, 10, 1200));
            },
        }
    }

    pub fn adjustStageLimitCap(self: *Profile, idx: usize, delta_step: i32) void {
        if (idx >= self.stage_count) return;
        const st = &self.stages[idx];
        switch (st.control) {
            .pressure => self.adjustStageFlowLimit(idx, delta_step * 20),
            .flow => {
                const next: i32 = @as(i32, @intCast(st.pressure_limit_mbar)) + delta_step * 500;
                st.pressure_limit_mbar = @intCast(std.math.clamp(next, 2000, @as(i32, max_pressure_bar_x1000)));
            },
            .soak => {},
        }
    }

    pub fn adjustStageDuration(self: *Profile, idx: usize, delta_s: i32) void {
        if (idx >= self.stage_count) return;
        const next: i32 = @as(i32, self.stages[idx].duration_s) + delta_s;
        self.stages[idx].duration_s = @intCast(std.math.clamp(next, 1, 60));
        self.syncSummaryFromStages();
    }

    pub fn adjustStageStart(self: *Profile, idx: usize, delta_step: i32) void {
        if (idx >= self.stage_count) return;
        const st = &self.stages[idx];
        switch (st.control) {
            .pressure => {
                const next = @as(i32, @intCast(st.pressure_start_mbar)) + delta_step * 500;
                st.pressure_start_mbar = @intCast(std.math.clamp(next, 500, @as(i32, max_pressure_bar_x1000)));
                st.phase = if (idx == 0 and st.pressure_start_mbar <= 3500) .preinfuse else if (st.pressure_end_mbar < st.pressure_start_mbar) .decline else .extract;
            },
            .flow => {
                const next = @as(i32, st.flow_start_ml_s_x100) + delta_step * 20;
                st.flow_start_ml_s_x100 = @intCast(std.math.clamp(next, 40, 600));
                st.flow_limit_ml_s_x100 = @max(st.flow_start_ml_s_x100, st.flow_end_ml_s_x100);
            },
            .soak => {},
        }
        self.syncSummaryFromStages();
    }

    pub fn adjustStageEnd(self: *Profile, idx: usize, delta_step: i32) void {
        if (idx >= self.stage_count) return;
        const st = &self.stages[idx];
        switch (st.control) {
            .pressure => {
                const next = @as(i32, @intCast(st.pressure_end_mbar)) + delta_step * 500;
                st.pressure_end_mbar = @intCast(std.math.clamp(next, 500, @as(i32, max_pressure_bar_x1000)));
                st.phase = if (idx == 0 and st.pressure_start_mbar <= 3500) .preinfuse else if (st.pressure_end_mbar < st.pressure_start_mbar) .decline else .extract;
            },
            .flow => {
                const next = @as(i32, st.flow_end_ml_s_x100) + delta_step * 20;
                st.flow_end_ml_s_x100 = @intCast(std.math.clamp(next, 40, 600));
                st.flow_limit_ml_s_x100 = @max(st.flow_start_ml_s_x100, st.flow_end_ml_s_x100);
            },
            .soak => {},
        }
        self.syncSummaryFromStages();
    }

    pub fn adjustStageTempOffset(self: *Profile, idx: usize, delta_c_x100: i32) void {
        if (idx >= self.stage_count) return;
        const next: i32 = @as(i32, self.stages[idx].temp_delta_c_x100) + delta_c_x100;
        self.stages[idx].temp_delta_c_x100 = @intCast(std.math.clamp(next, -500, 300));
    }

    pub fn adjustStageFlowLimit(self: *Profile, idx: usize, delta_x100: i32) void {
        if (idx >= self.stage_count) return;
        const next: i32 = @as(i32, self.stages[idx].flow_limit_ml_s_x100) + delta_x100;
        self.stages[idx].flow_limit_ml_s_x100 = @intCast(std.math.clamp(next, 40, 600));
    }

    pub fn rebuildStages(self: *Profile) void {
        var idx: u8 = 0;
        var used_s: u16 = 0;
        if (self.preinfuse_s > 0) {
            self.stages[idx] = .{
                .phase = .preinfuse,
                .control = if (self.id == .slayer) .flow else .pressure,
                .exit_cond = .time_s,
                .duration_s = self.preinfuse_s,
                .pressure_start_mbar = self.preinfuse_pressure_mbar,
                .pressure_end_mbar = self.preinfuse_pressure_mbar,
                .flow_start_ml_s_x100 = if (self.id == .slayer) 120 else 300,
                .flow_end_ml_s_x100 = if (self.id == .slayer) 120 else 300,
                .flow_limit_ml_s_x100 = if (self.id == .slayer) 120 else 350,
            };
            idx += 1;
            used_s += self.preinfuse_s;
        }
        if (self.bloom_s > 0) {
            self.stages[idx] = .{
                .phase = .bloom,
                .control = .soak,
                .exit_cond = .time_s,
                .duration_s = self.bloom_s,
                .pressure_start_mbar = 0,
                .pressure_end_mbar = 0,
                .flow_start_ml_s_x100 = 0,
                .flow_end_ml_s_x100 = 0,
                .flow_limit_ml_s_x100 = 0,
            };
            idx += 1;
            used_s += self.bloom_s;
        }
        const rem_s: u16 = if (self.target_time_s > used_s) self.target_time_s - used_s else 10;
        const main_phase: ShotPhase = if (self.end_pressure_mbar < self.peak_pressure_mbar) .decline else .extract;
        self.stages[idx] = .{
            .phase = main_phase,
            .control = .pressure,
            .exit_cond = .time_s,
            .duration_s = rem_s,
            .pressure_start_mbar = self.peak_pressure_mbar,
            .pressure_end_mbar = self.end_pressure_mbar,
            .flow_start_ml_s_x100 = 250,
            .flow_end_ml_s_x100 = 300,
            .flow_limit_ml_s_x100 = 400,
        };
        idx += 1;
        while (idx < max_stages) : (idx += 1) {
            self.stages[idx] = .{};
        }
        self.stage_count = if (self.preinfuse_s > 0 and self.bloom_s > 0) 3 else if (self.preinfuse_s > 0 or self.bloom_s > 0) 2 else 1;
    }

    pub fn adjustBrewTemp(self: *Profile, delta_c_x100: i32) void {
        self.brew_temp_c_x100 = std.math.clamp(
            self.brew_temp_c_x100 + delta_c_x100,
            min_brew_temp_c_x100,
            max_brew_temp_c_x100,
        );
    }

    pub fn adjustDose(self: *Profile, delta_g_x10: i32) void {
        const next: i32 = @as(i32, self.dose_g_x10) + delta_g_x10;
        self.dose_g_x10 = @intCast(std.math.clamp(next, @as(i32, min_dose_g_x10), @as(i32, max_dose_g_x10)));
    }

    pub fn adjustTargetYield(self: *Profile, delta_g_x10: i32) void {
        const next: i32 = @as(i32, self.target_yield_g_x10) + delta_g_x10;
        self.target_yield_g_x10 = @intCast(std.math.clamp(next, @as(i32, min_yield_g_x10), @as(i32, max_yield_g_x10)));
    }

    pub fn adjustTargetVolume(self: *Profile, delta_ml: i32) void {
        const next: i32 = @as(i32, self.target_volume_ml) + delta_ml;
        self.target_volume_ml = @intCast(std.math.clamp(next, @as(i32, min_volume_ml), @as(i32, max_volume_ml)));
    }

    pub fn adjustTargetTimeS(self: *Profile, delta_s: i32) void {
        const next: i32 = @as(i32, self.target_time_s) + delta_s;
        self.target_time_s = @intCast(std.math.clamp(next, @as(i32, min_target_time_s), @as(i32, max_target_time_s)));
        self.target_time_min_s = if (self.target_time_s > 5) self.target_time_s - 5 else 5;
        self.target_time_max_s = self.target_time_s + 5;
    }

    /// Adjusts the profile's primary stop target matching Weight / Volume / Time stop mode.
    pub fn adjustActiveStopTarget(self: *Profile, delta_step: i32) void {
        switch (self.stop_mode) {
            .gravimetric, .manual => self.adjustTargetYield(delta_step * 10),
            .volumetric => self.adjustTargetVolume(delta_step * 2),
            .timed => self.adjustTargetTimeS(delta_step),
        }
    }

    pub fn adjustPreinfuseS(self: *Profile, delta_s: i32) void {
        const next: i32 = @as(i32, self.preinfuse_s) + delta_s;
        self.preinfuse_s = @intCast(std.math.clamp(next, 0, 30));
        self.rebuildStages();
    }

    pub fn adjustBloomS(self: *Profile, delta_s: i32) void {
        const next: i32 = @as(i32, self.bloom_s) + delta_s;
        self.bloom_s = @intCast(std.math.clamp(next, 0, 35));
        self.rebuildStages();
    }

    pub fn adjustPeakPressure(self: *Profile, delta_mbar: i32) void {
        const next: i32 = @as(i32, @intCast(self.peak_pressure_mbar)) + delta_mbar;
        self.peak_pressure_mbar = @intCast(std.math.clamp(next, 2000, @as(i32, max_pressure_bar_x1000)));
        if (self.end_pressure_mbar > self.peak_pressure_mbar) {
            self.end_pressure_mbar = self.peak_pressure_mbar;
        }
        self.rebuildStages();
    }

    pub fn adjustEndPressure(self: *Profile, delta_mbar: i32) void {
        const next: i32 = @as(i32, @intCast(self.end_pressure_mbar)) + delta_mbar;
        self.end_pressure_mbar = @intCast(std.math.clamp(next, 1000, @as(i32, @intCast(self.peak_pressure_mbar))));
        self.rebuildStages();
    }

    pub fn evaluateAt(self: *const Profile, elapsed_ms: u32) struct {
        phase: ShotPhase,
        target_mbar: u32,
        target_flow_x100: u16,
        target_temp_c_x100: i32,
        stage_idx: u8,
    } {
        var cursor_ms: u32 = 0;
        var cum_temp_offset: i32 = 0;
        for (self.stageSlice(), 0..) |st, s_idx| {
            const dur_ms: u32 = @as(u32, st.duration_s) * 1000;
            if (dur_ms == 0) continue;
            if (elapsed_ms < cursor_ms + dur_ms) {
                const local_ms = elapsed_ms - cursor_ms;
                const p0: i64 = st.pressure_start_mbar;
                const p1: i64 = st.pressure_end_mbar;
                const p_interp = p0 + @divTrunc((p1 - p0) * @as(i64, local_ms), @as(i64, dur_ms));

                const f0: i64 = st.flow_start_ml_s_x100;
                const f1: i64 = st.flow_end_ml_s_x100;
                const f_interp = f0 + @divTrunc((f1 - f0) * @as(i64, local_ms), @as(i64, dur_ms));

                const t_interp: i32 = self.brew_temp_c_x100 + cum_temp_offset +
                    @as(i32, @intCast(@divTrunc(@as(i64, st.temp_delta_c_x100) * @as(i64, local_ms), @as(i64, dur_ms))));
                return .{
                    .phase = st.phase,
                    .target_mbar = @intCast(@max(0, p_interp)),
                    .target_flow_x100 = @intCast(@max(0, f_interp)),
                    .target_temp_c_x100 = t_interp,
                    .stage_idx = @intCast(s_idx),
                };
            }
            cursor_ms += dur_ms;
            cum_temp_offset += st.temp_delta_c_x100;
        }
        return .{
            .phase = .done,
            .target_mbar = 0,
            .target_flow_x100 = 0,
            .target_temp_c_x100 = self.brew_temp_c_x100 + cum_temp_offset,
            .stage_idx = self.stage_count,
        };
    }

    pub const ExpectedPoint = struct {
        phase: ShotPhase,
        control: ControlMode,
        pressure_bar_x100: u16,
        flow_ml_s_x100: u16,
        temp_c_x100: i32,
        stage_idx: u8,
    };

    /// Physically coupled hydraulic expectation model (Darcy puck saturation,
    /// headspace fill lag, exponential sealed-headspace bloom decay, gradual
    /// low-flow Slayer saturation ramp, puck-erosion flow/pressure coupling,
    /// and smooth actuator ramps) for sparklines, Studio previews, and target overlays.
    pub fn simulateExpectedAt(self: *const Profile, elapsed_ms: u32) ExpectedPoint {
        var cursor_ms: u32 = 0;
        var prev_p: f32 = 0.0;
        var prev_f: f32 = 0.0;
        var cum_temp_offset: f32 = 0.0;

        for (self.stageSlice(), 0..) |st, s_idx| {
            const dur_ms: u32 = @as(u32, st.duration_s) * 1000;
            if (dur_ms == 0) continue;
            const dur_s: f32 = @floatFromInt(st.duration_s);
            const p0: f32 = @as(f32, @floatFromInt(st.pressure_start_mbar)) / 1000.0;
            const p1: f32 = @as(f32, @floatFromInt(st.pressure_end_mbar)) / 1000.0;
            const f0: f32 = @as(f32, @floatFromInt(st.flow_start_ml_s_x100)) / 100.0;
            const f1: f32 = @as(f32, @floatFromInt(st.flow_end_ml_s_x100)) / 100.0;
            const f_lim: f32 = @as(f32, @floatFromInt(st.flow_limit_ml_s_x100)) / 100.0;
            const td: f32 = @floatFromInt(st.temp_delta_c_x100);

            const inside = elapsed_ms < cursor_ms + dur_ms;
            const local_ms: u32 = if (inside) (elapsed_ms - cursor_ms) else dur_ms;
            const t_s: f32 = @as(f32, @floatFromInt(local_ms)) / 1000.0;
            const u: f32 = std.math.clamp(t_s / @max(0.1, dur_s), 0.0, 1.0);

            var cur_p: f32 = prev_p;
            var cur_f: f32 = prev_f;

            switch (st.control) {
                .soak => {
                    // Sealed headspace during zero-flow bloom: flow drops to 0,
                    // pressure decays exponentially instead of dropping to 0 bar.
                    const f_decay = @exp(-t_s * 5.0);
                    cur_f = prev_f * f_decay;
                    const p_floor = @min(prev_p, 1.15);
                    cur_p = p_floor + (prev_p - p_floor) * @exp(-t_s / 12.0);
                },
                .flow => {
                    // Flow-controlled stage: rapid flow lock, pressure responds to puck resistance.
                    const f_ramp = 1.0 - @exp(-t_s / 0.55);
                    const f_tgt = f0 + (f1 - f0) * u;
                    cur_f = prev_f + (f_tgt - prev_f) * f_ramp;

                    if (st.phase == .preinfuse) {
                        if (f0 < 2.2) {
                            // Low-flow Slayer needle-valve pre-brew: slow S-curve puck saturation
                            const u_lag = std.math.clamp((u - 0.14) / 0.86, 0.0, 1.0);
                            const s_curve = u_lag * u_lag * (3.0 - 2.0 * u_lag);
                            cur_p = 0.20 + (@max(p1, 0.20) - 0.20) * s_curve;
                        } else {
                            // Fast fill: brief headspace lag then convex compression to target bar
                            const u_lag = std.math.clamp((u - 0.30) / 0.70, 0.0, 1.0);
                            const rise = u_lag * u_lag;
                            cur_p = 0.25 + (@max(p1, 0.25) - 0.25) * rise;
                        }
                    } else {
                        // Constant-flow extraction (e.g., Blooming 2.2 mL/s): smooth climb to
                        // rounded peak (~7.8 bar) followed by natural puck-erosion pressure decline.
                        const p_ramp = 1.0 - @exp(-t_s / 0.85);
                        const u_erode = std.math.clamp((t_s - 2.0) / @max(1.0, dur_s - 2.0), 0.0, 1.0);
                        const erosion_u = std.math.pow(f32, u_erode, 0.90);
                        const p_curve = p0 + (p1 - p0) * erosion_u;
                        cur_p = prev_p + (p_curve - prev_p) * p_ramp;
                    }
                },
                .pressure => {
                    if (st.phase == .preinfuse) {
                        // Pressurized line/lever pre-infusion shelf (e.g., Londinium 3 bar):
                        // headspace fill lag -> crisp plateau; flow spikes then saturates low.
                        const p_ramp = 1.0 - @exp(-t_s / 1.15);
                        const p_tgt = p0 + (p1 - p0) * u;
                        cur_p = prev_p + (p_tgt - prev_p) * p_ramp;
                        const fill_spike = @max(f_lim, f0) * (1.0 - @exp(-t_s / 0.35)) * @exp(-t_s / 2.2);
                        const sat_flow = @max(0.35, f1);
                        cur_f = @max(sat_flow, fill_spike);
                    } else {
                        // Pressure-controlled extraction or spring-lever decline
                        const p_ramp = 1.0 - @exp(-t_s / 0.85);
                        const p_curve = if (p1 < p0)
                            // Concave-up monotonic spring decay
                            p1 + (p0 - p1) * std.math.pow(f32, 1.0 - u, 1.32)
                        else
                            p0 + (p1 - p0) * u;
                        cur_p = prev_p + (p_curve - prev_p) * p_ramp;

                        // Coupled Darcy flow: settles after compression, then tracks puck erosion
                        const f_ramp = 1.0 - @exp(-t_s / 1.10);
                        const f_start_eff = if (f0 > 0.05) f0 else @min(f_lim * 0.45, 1.6);
                        const f_end_eff = if (f1 > 0.05) f1 else @min(f_lim * 0.65, 2.2);
                        const f_curve = f_start_eff + (f_end_eff - f_start_eff) * std.math.pow(f32, u, 1.15);
                        cur_f = prev_f + (f_curve - prev_f) * f_ramp;
                    }
                },
            }

            if (inside) {
                const eff_temp: i32 = self.brew_temp_c_x100 + @as(i32, @intFromFloat(cum_temp_offset + td * u));
                return .{
                    .phase = st.phase,
                    .control = st.control,
                    .pressure_bar_x100 = @intFromFloat(std.math.clamp(cur_p * 100.0, 0.0, 1200.0)),
                    .flow_ml_s_x100 = @intFromFloat(std.math.clamp(cur_f * 100.0, 0.0, 600.0)),
                    .temp_c_x100 = eff_temp,
                    .stage_idx = @intCast(s_idx),
                };
            }

            prev_p = cur_p;
            prev_f = cur_f;
            cursor_ms += dur_ms;
            cum_temp_offset += td;
        }

        return .{
            .phase = .done,
            .control = .pressure,
            .pressure_bar_x100 = @intFromFloat(std.math.clamp(prev_p * 100.0, 0.0, 1200.0)),
            .flow_ml_s_x100 = @intFromFloat(std.math.clamp(prev_f * 100.0, 0.0, 600.0)),
            .temp_c_x100 = self.brew_temp_c_x100 + @as(i32, @intFromFloat(cum_temp_offset)),
            .stage_idx = self.stage_count,
        };
    }

    pub fn isValid(self: *const Profile) bool {
        if (self.brew_temp_c_x100 < min_brew_temp_c_x100 or
            self.brew_temp_c_x100 > max_brew_temp_c_x100) return false;
        if (self.peak_pressure_mbar > max_pressure_bar_x1000) return false;
        if (self.end_pressure_mbar > self.peak_pressure_mbar) return false;
        if (self.stage_count == 0 or self.stage_count > max_stages) return false;
        for (self.stageSlice()) |st| {
            if (st.pressure_start_mbar > max_pressure_bar_x1000 or
                st.pressure_end_mbar > max_pressure_bar_x1000) return false;
        }
        return true;
    }

    /// Compile this multi-stage UI profile into an M33 `ProfileProgramWire`
    /// with active Pressure/Flow/Soak laws, cross-loop caps, per-stage PID temp,
    /// and Weight/Volume/Pressure/Time exit triggers.
    pub fn toWireProgram(self: *const Profile) schedule.ProfileProgramWire {
        var prog = schedule.ProfileProgramWire{
            .stage_count = 0,
            .profile_id = @backingInt(self.id),
            .default_temp_c_x100 = self.brew_temp_c_x100,
            .target_yield_g_x10 = self.target_yield_g_x10,
            .max_shot_s = @max(self.target_time_s, @as(u16, 45)),
        };
        var n: u8 = 0;
        var cum_temp: i32 = 0;
        for (self.stageSlice()) |st| {
            if (st.duration_s == 0 or n >= 12) continue;
            cum_temp += st.temp_delta_c_x100;
            const stage_temp = std.math.clamp(self.brew_temp_c_x100 + cum_temp, min_brew_temp_c_x100, max_brew_temp_c_x100);
            const is_flow_or_soak = (st.control == .flow or st.control == .soak);
            const t_start: u32 = switch (st.control) {
                .pressure => st.pressure_start_mbar,
                .flow => @as(u32, st.flow_start_ml_s_x100) * 10,
                .soak => 0,
            };
            const t_end: u32 = switch (st.control) {
                .pressure => st.pressure_end_mbar,
                .flow => @as(u32, st.flow_end_ml_s_x100) * 10,
                .soak => 0,
            };
            const limit_x1000: u32 = switch (st.control) {
                .pressure => @as(u32, st.flow_limit_ml_s_x100) * 10,
                .flow => st.pressure_limit_mbar,
                .soak => 0,
            };
            const exit_code: u8 = switch (st.exit_cond) {
                .time_s => 0,
                .pressure_ge => 1,
                .weight_g => 5,
                .volume_ml => 6,
            };
            const exit_thresh: u32 = switch (st.exit_cond) {
                .time_s => 0,
                .pressure_ge => @as(u32, if (st.exit_value_x10 > 0) st.exit_value_x10 else 40) * 100,
                .weight_g => @as(u32, if (st.exit_value_x10 > 0) st.exit_value_x10 else self.target_yield_g_x10) * 100,
                .volume_ml => @as(u32, if (st.exit_value_x10 > 0) st.exit_value_x10 else @as(u16, self.target_volume_ml) * 10) * 100,
            };
            prog.stages[n] = .{
                .duration_ms = @as(u32, st.duration_s) * 1000,
                .target_start_x1000 = t_start,
                .target_end_x1000 = t_end,
                .limit_x1000 = limit_x1000,
                .exit_threshold_x1000 = exit_thresh,
                .temp_c_x100 = stage_temp,
                .mode = if (is_flow_or_soak) 1 else 0,
                .curve = if (t_start == t_end) 3 else 0,
                .exit_cond = exit_code,
                .solenoid_open = 1,
                .phase_hint = @backingInt(st.phase),
            };
            n += 1;
        }
        prog.stage_count = n;
        return prog;
    }
};

pub const custom_slot_names = [4][]const u8{ "Custom 1", "Custom 2", "Custom 3", "Custom 4" };

pub const default_profiles: [profile_count]Profile = .{
    // 1. Standard 9-Bar Doppio (Traditional): 4 mL/s fill to 4 bar -> flat 9.0 bar hold
    .{
        .id = .flat_9bar,
        .category = .traditional,
        .name = "9-Bar Doppio",
        .short_desc = "93.0C | 9.0 bar | 36g / 29s",
        .brew_temp_c_x100 = 9300,
        .peak_pressure_mbar = 9000,
        .end_pressure_mbar = 9000,
        .preinfuse_s = 5,
        .preinfuse_pressure_mbar = 4000,
        .bloom_s = 0,
        .dose_g_x10 = 180,
        .target_yield_g_x10 = 360,
        .target_time_s = 29,
        .target_time_min_s = 25,
        .target_time_max_s = 32,
        .stage_count = 2,
        .stages = .{
            .{ .phase = .preinfuse, .control = .flow, .exit_cond = .pressure_ge, .duration_s = 5, .exit_value_x10 = 40, .pressure_start_mbar = 200, .pressure_end_mbar = 4000, .pressure_limit_mbar = 4000, .flow_start_ml_s_x100 = 400, .flow_end_ml_s_x100 = 400, .flow_limit_ml_s_x100 = 400 },
            .{ .phase = .extract, .control = .pressure, .exit_cond = .weight_g, .duration_s = 24, .exit_value_x10 = 360, .pressure_start_mbar = 9000, .pressure_end_mbar = 9000, .flow_start_ml_s_x100 = 110, .flow_end_ml_s_x100 = 210, .flow_limit_ml_s_x100 = 350 },
            .{},
            .{},
            .{},
            .{},
        },
    },
    // 2. Blooming Espresso (Scott Rao / DE1): Fast fill 4 mL/s -> 20s zero-flow soak (exp P decay) -> flat 2.2 mL/s flow
    .{
        .id = .blooming,
        .category = .modern,
        .name = "Blooming",
        .short_desc = "93.5C | 20s bloom | 2.2mL/s | 42g",
        .brew_temp_c_x100 = 9350,
        .peak_pressure_mbar = 7800,
        .end_pressure_mbar = 4500,
        .preinfuse_s = 5,
        .preinfuse_pressure_mbar = 4000,
        .bloom_s = 20,
        .dose_g_x10 = 180,
        .target_yield_g_x10 = 420,
        .target_volume_ml = 50,
        .target_time_s = 45,
        .target_time_min_s = 38,
        .target_time_max_s = 52,
        .stage_count = 3,
        .stages = .{
            .{ .phase = .preinfuse, .control = .flow, .exit_cond = .pressure_ge, .duration_s = 5, .exit_value_x10 = 40, .pressure_start_mbar = 200, .pressure_end_mbar = 4000, .pressure_limit_mbar = 4000, .flow_start_ml_s_x100 = 400, .flow_end_ml_s_x100 = 400, .flow_limit_ml_s_x100 = 400 },
            .{ .phase = .bloom, .control = .soak, .exit_cond = .time_s, .duration_s = 20, .pressure_start_mbar = 0, .pressure_end_mbar = 0, .flow_start_ml_s_x100 = 0, .flow_end_ml_s_x100 = 0, .flow_limit_ml_s_x100 = 0 },
            .{ .phase = .extract, .control = .flow, .exit_cond = .weight_g, .duration_s = 20, .exit_value_x10 = 420, .pressure_start_mbar = 7800, .pressure_end_mbar = 4500, .pressure_limit_mbar = 9000, .flow_start_ml_s_x100 = 220, .flow_end_ml_s_x100 = 220, .flow_limit_ml_s_x100 = 220 },
            .{},
            .{},
            .{},
        },
    },
    // 3. Lever / Londinium (LRv2): 8s 3-bar PI shelf -> 9-bar spring release -> monotonic 9->5 bar spring decay (-1.5C)
    .{
        .id = .londinium,
        .category = .modern,
        .name = "Lever / Londinium",
        .short_desc = "93.0C | 3bar PI | 9->5 bar | 38g",
        .brew_temp_c_x100 = 9300,
        .peak_pressure_mbar = 9000,
        .end_pressure_mbar = 5000,
        .preinfuse_s = 8,
        .preinfuse_pressure_mbar = 3000,
        .bloom_s = 0,
        .dose_g_x10 = 180,
        .target_yield_g_x10 = 380,
        .target_volume_ml = 45,
        .target_time_s = 35,
        .target_time_min_s = 30,
        .target_time_max_s = 42,
        .stage_count = 3,
        .stages = .{
            .{ .phase = .preinfuse, .control = .pressure, .exit_cond = .time_s, .duration_s = 8, .pressure_start_mbar = 3000, .pressure_end_mbar = 3000, .flow_start_ml_s_x100 = 550, .flow_end_ml_s_x100 = 45, .flow_limit_ml_s_x100 = 550 },
            .{ .phase = .extract, .control = .pressure, .exit_cond = .time_s, .duration_s = 4, .pressure_start_mbar = 9000, .pressure_end_mbar = 9000, .flow_start_ml_s_x100 = 150, .flow_end_ml_s_x100 = 170, .flow_limit_ml_s_x100 = 350 },
            .{ .phase = .decline, .control = .pressure, .exit_cond = .weight_g, .duration_s = 23, .exit_value_x10 = 380, .pressure_start_mbar = 9000, .pressure_end_mbar = 5000, .flow_start_ml_s_x100 = 170, .flow_end_ml_s_x100 = 140, .flow_limit_ml_s_x100 = 300, .temp_delta_c_x100 = -150 },
            .{},
            .{},
            .{},
        },
    },
    // 4. Turbo Shot (Hendon Matter 2020): Quick fill -> low 6->4.5 bar ceiling -> high 3.4-4.2 mL/s flow (18s)
    .{
        .id = .turbo,
        .category = .modern,
        .name = "Turbo",
        .short_desc = "91.5C | 6->4.5 bar | 48g / 18s",
        .brew_temp_c_x100 = 9150,
        .peak_pressure_mbar = 6000,
        .end_pressure_mbar = 4500,
        .preinfuse_s = 3,
        .preinfuse_pressure_mbar = 2000,
        .bloom_s = 0,
        .dose_g_x10 = 180,
        .target_yield_g_x10 = 480,
        .target_volume_ml = 56,
        .target_time_s = 18,
        .target_time_min_s = 14,
        .target_time_max_s = 22,
        .stage_count = 3,
        .stages = .{
            .{ .phase = .preinfuse, .control = .flow, .exit_cond = .pressure_ge, .duration_s = 3, .exit_value_x10 = 20, .pressure_start_mbar = 200, .pressure_end_mbar = 2000, .pressure_limit_mbar = 3000, .flow_start_ml_s_x100 = 500, .flow_end_ml_s_x100 = 500, .flow_limit_ml_s_x100 = 500 },
            .{ .phase = .extract, .control = .pressure, .exit_cond = .time_s, .duration_s = 7, .pressure_start_mbar = 6000, .pressure_end_mbar = 6000, .flow_start_ml_s_x100 = 340, .flow_end_ml_s_x100 = 390, .flow_limit_ml_s_x100 = 550 },
            .{ .phase = .decline, .control = .pressure, .exit_cond = .weight_g, .duration_s = 8, .exit_value_x10 = 480, .pressure_start_mbar = 6000, .pressure_end_mbar = 4500, .flow_start_ml_s_x100 = 390, .flow_end_ml_s_x100 = 420, .flow_limit_ml_s_x100 = 550 },
            .{},
            .{},
            .{},
        },
    },
    // 5. Solo / Single (Traditional): 9g -> 20g, gentle single-basket 9->7 bar tail
    .{
        .id = .solo,
        .category = .traditional,
        .name = "Solo (Single)",
        .short_desc = "93.0C | 9g -> 20g | 9->7 bar | 25s",
        .brew_temp_c_x100 = 9300,
        .peak_pressure_mbar = 9000,
        .end_pressure_mbar = 7000,
        .preinfuse_s = 4,
        .preinfuse_pressure_mbar = 3500,
        .bloom_s = 0,
        .dose_g_x10 = 90,
        .target_yield_g_x10 = 200,
        .target_volume_ml = 26,
        .target_time_s = 25,
        .target_time_min_s = 22,
        .target_time_max_s = 28,
        .stage_count = 3,
        .stages = .{
            .{ .phase = .preinfuse, .control = .flow, .exit_cond = .pressure_ge, .duration_s = 4, .exit_value_x10 = 35, .pressure_start_mbar = 200, .pressure_end_mbar = 3500, .pressure_limit_mbar = 4000, .flow_start_ml_s_x100 = 320, .flow_end_ml_s_x100 = 320, .flow_limit_ml_s_x100 = 320 },
            .{ .phase = .extract, .control = .pressure, .exit_cond = .time_s, .duration_s = 16, .pressure_start_mbar = 9000, .pressure_end_mbar = 9000, .flow_start_ml_s_x100 = 95, .flow_end_ml_s_x100 = 130, .flow_limit_ml_s_x100 = 250 },
            .{ .phase = .decline, .control = .pressure, .exit_cond = .weight_g, .duration_s = 5, .exit_value_x10 = 200, .pressure_start_mbar = 9000, .pressure_end_mbar = 7000, .flow_start_ml_s_x100 = 130, .flow_end_ml_s_x100 = 140, .flow_limit_ml_s_x100 = 250 },
            .{},
            .{},
            .{},
        },
    },
    // 6. Ristretto (Traditional): 18g -> 24g, finer grind, slower saturation, viscous 0.9-1.2 mL/s flow
    .{
        .id = .ristretto,
        .category = .traditional,
        .name = "Ristretto",
        .short_desc = "92.0C | 18g -> 24g | 9 bar | 27s",
        .brew_temp_c_x100 = 9200,
        .peak_pressure_mbar = 9000,
        .end_pressure_mbar = 9000,
        .preinfuse_s = 6,
        .preinfuse_pressure_mbar = 4000,
        .bloom_s = 0,
        .dose_g_x10 = 180,
        .target_yield_g_x10 = 240,
        .target_volume_ml = 30,
        .target_time_s = 27,
        .target_time_min_s = 22,
        .target_time_max_s = 30,
        .stage_count = 2,
        .stages = .{
            .{ .phase = .preinfuse, .control = .flow, .exit_cond = .pressure_ge, .duration_s = 6, .exit_value_x10 = 40, .pressure_start_mbar = 200, .pressure_end_mbar = 4000, .pressure_limit_mbar = 4500, .flow_start_ml_s_x100 = 350, .flow_end_ml_s_x100 = 350, .flow_limit_ml_s_x100 = 350 },
            .{ .phase = .extract, .control = .pressure, .exit_cond = .weight_g, .duration_s = 21, .exit_value_x10 = 240, .pressure_start_mbar = 9000, .pressure_end_mbar = 9000, .flow_start_ml_s_x100 = 90, .flow_end_ml_s_x100 = 120, .flow_limit_ml_s_x100 = 220 },
            .{},
            .{},
            .{},
            .{},
        },
    },
    // 7. Lungo (Traditional): 18g -> 54g (1:3), 8.5->6 bar tail + -1.5C thermal taper to curb bitterness
    .{
        .id = .lungo,
        .category = .traditional,
        .name = "Lungo",
        .short_desc = "91.5->90C | 54g | 8.5->6 bar",
        .brew_temp_c_x100 = 9150,
        .peak_pressure_mbar = 8500,
        .end_pressure_mbar = 6000,
        .preinfuse_s = 4,
        .preinfuse_pressure_mbar = 3500,
        .bloom_s = 0,
        .dose_g_x10 = 180,
        .target_yield_g_x10 = 540,
        .target_volume_ml = 62,
        .target_time_s = 36,
        .target_time_min_s = 30,
        .target_time_max_s = 42,
        .stage_count = 3,
        .stages = .{
            .{ .phase = .preinfuse, .control = .flow, .exit_cond = .pressure_ge, .duration_s = 4, .exit_value_x10 = 35, .pressure_start_mbar = 200, .pressure_end_mbar = 3500, .pressure_limit_mbar = 4000, .flow_start_ml_s_x100 = 400, .flow_end_ml_s_x100 = 400, .flow_limit_ml_s_x100 = 400 },
            .{ .phase = .extract, .control = .pressure, .exit_cond = .time_s, .duration_s = 18, .pressure_start_mbar = 8500, .pressure_end_mbar = 8500, .flow_start_ml_s_x100 = 190, .flow_end_ml_s_x100 = 230, .flow_limit_ml_s_x100 = 380 },
            .{ .phase = .decline, .control = .pressure, .exit_cond = .weight_g, .duration_s = 14, .exit_value_x10 = 540, .pressure_start_mbar = 8500, .pressure_end_mbar = 6000, .flow_start_ml_s_x100 = 230, .flow_end_ml_s_x100 = 260, .flow_limit_ml_s_x100 = 380, .temp_delta_c_x100 = -150 },
            .{},
            .{},
            .{},
        },
    },
    // 8. Slayer Style (Needle Valve): 18s dead-flat 1.5 mL/s pre-brew (gradual P rise to 2.6 bar) -> 9 bar -> 5.5 bar
    .{
        .id = .slayer,
        .category = .modern,
        .name = "Slayer Style",
        .short_desc = "93.0C | 18s 1.5mL/s | 9->5.5 bar",
        .brew_temp_c_x100 = 9300,
        .peak_pressure_mbar = 9000,
        .end_pressure_mbar = 5500,
        .preinfuse_s = 18,
        .preinfuse_pressure_mbar = 2600,
        .bloom_s = 0,
        .dose_g_x10 = 180,
        .target_yield_g_x10 = 400,
        .target_volume_ml = 48,
        .target_time_s = 44,
        .target_time_min_s = 36,
        .target_time_max_s = 52,
        .stage_count = 3,
        .stages = .{
            .{ .phase = .preinfuse, .control = .flow, .exit_cond = .pressure_ge, .duration_s = 18, .exit_value_x10 = 26, .pressure_start_mbar = 200, .pressure_end_mbar = 2600, .pressure_limit_mbar = 3500, .flow_start_ml_s_x100 = 150, .flow_end_ml_s_x100 = 150, .flow_limit_ml_s_x100 = 150 },
            .{ .phase = .extract, .control = .pressure, .exit_cond = .time_s, .duration_s = 16, .pressure_start_mbar = 9000, .pressure_end_mbar = 9000, .flow_start_ml_s_x100 = 150, .flow_end_ml_s_x100 = 210, .flow_limit_ml_s_x100 = 320 },
            .{ .phase = .decline, .control = .pressure, .exit_cond = .weight_g, .duration_s = 10, .exit_value_x10 = 400, .pressure_start_mbar = 9000, .pressure_end_mbar = 5500, .flow_start_ml_s_x100 = 210, .flow_end_ml_s_x100 = 170, .flow_limit_ml_s_x100 = 260 },
            .{},
            .{},
            .{},
        },
    },
};

pub fn initProfileTable() [max_profiles]Profile {
    var table: [max_profiles]Profile = undefined;
    for (default_profiles, 0..) |p, i| {
        table[i] = p;
    }
    var c: usize = 0;
    while (c < 4) : (c += 1) {
        var cp = default_profiles[1]; // seed custom slot from Blooming template
        cp.id = ProfileId.fromIndex(@intCast(profile_count + c));
        cp.category = .custom;
        cp.is_builtin = false;
        cp.name = custom_slot_names[c];
        table[profile_count + c] = cp;
    }
    return table;
}

pub fn getDefault(id: ProfileId) Profile {
    const idx = @backingInt(id);
    if (idx < profile_count) return default_profiles[idx];
    return default_profiles[1];
}

test "all 8 Traditional + Modern profiles and stage mutations are valid" {
    for (default_profiles, 0..) |p, idx| {
        try std.testing.expect(p.isValid());
        try std.testing.expectEqual(@as(u8, @intCast(idx)), @backingInt(p.id));
    }
    try std.testing.expectEqual(@as(i32, 9300), default_profiles[0].brew_temp_c_x100);
    try std.testing.expectEqual(@as(u16, 360), default_profiles[0].target_yield_g_x10);
    try std.testing.expectEqual(@as(i32, 9350), default_profiles[1].brew_temp_c_x100);
    try std.testing.expectEqual(@as(u16, 20), default_profiles[1].bloom_s);
    try std.testing.expectEqual(@as(u16, 420), default_profiles[1].target_yield_g_x10);
    try std.testing.expectEqual(@as(i32, 9300), default_profiles[2].brew_temp_c_x100);
    try std.testing.expectEqual(@as(u32, 5000), default_profiles[2].end_pressure_mbar);
    try std.testing.expectEqual(@as(i32, 9150), default_profiles[3].brew_temp_c_x100);
    try std.testing.expectEqual(@as(u16, 480), default_profiles[3].target_yield_g_x10);
    try std.testing.expectEqual(ControlMode.flow, default_profiles[7].stages[0].control);

    // Verify Blooming exponential pressure decay during soak (never drops instantly to 0 bar)
    const bloom_mid = default_profiles[1].simulateExpectedAt(15_000);
    try std.testing.expect(bloom_mid.pressure_bar_x100 > 180 and bloom_mid.pressure_bar_x100 < 360);
    try std.testing.expect(bloom_mid.flow_ml_s_x100 < 10);

    // Verify Slayer gradual low-flow pressure saturation climb during pre-brew
    const slayer_early = default_profiles[7].simulateExpectedAt(4_000);
    const slayer_late = default_profiles[7].simulateExpectedAt(16_000);
    try std.testing.expect(slayer_late.pressure_bar_x100 > slayer_early.pressure_bar_x100 + 100);
    try std.testing.expect(slayer_late.flow_ml_s_x100 >= 140 and slayer_late.flow_ml_s_x100 <= 160);

    var custom = getDefault(.blooming);
    try std.testing.expect(custom.addStage());
    try std.testing.expectEqual(@as(u8, 4), custom.stage_count);
    custom.cycleStageControl(3);
    try std.testing.expectEqual(ControlMode.flow, custom.stages[3].control);
    custom.adjustStageTempOffset(3, -150);
    try std.testing.expectEqual(@as(i16, -150), custom.stages[3].temp_delta_c_x100);
    try std.testing.expect(custom.removeStage(3));
    try std.testing.expectEqual(@as(u8, 3), custom.stage_count);
}

test "Londinium lever profile ramps down smoothly across 9->5 bar decline stage" {
    const lon = getDefault(.londinium);
    const p_pre = lon.evaluateAt(2_000);
    try std.testing.expectEqual(ShotPhase.preinfuse, p_pre.phase);
    try std.testing.expectEqual(@as(u32, 3000), p_pre.target_mbar);

    const p_peak = lon.evaluateAt(10_000);
    try std.testing.expectEqual(ShotPhase.extract, p_peak.phase);
    try std.testing.expectEqual(@as(u32, 9000), p_peak.target_mbar);

    // Midpoint of 23s decline stage (starts at 12s -> midpoint at 23.5s)
    const p_mid = lon.evaluateAt(23_500);
    try std.testing.expectEqual(ShotPhase.decline, p_mid.phase);
    try std.testing.expectEqual(@as(u32, 7000), p_mid.target_mbar);

    const p_done = lon.evaluateAt(35_000);
    try std.testing.expectEqual(ShotPhase.done, p_done.phase);
    try std.testing.expectEqual(@as(u32, 0), p_done.target_mbar);
}

test "Blooming profile enters zero-bar bloom phase and supports live editing" {
    var bloom = getDefault(.blooming);
    const ev = bloom.evaluateAt(10_000);
    try std.testing.expectEqual(ShotPhase.bloom, ev.phase);
    try std.testing.expectEqual(@as(u32, 0), ev.target_mbar);

    bloom.adjustBrewTemp(50);
    try std.testing.expectEqual(@as(i32, 9400), bloom.brew_temp_c_x100);
    bloom.adjustTargetYield(20);
    try std.testing.expectEqual(@as(u16, 440), bloom.target_yield_g_x10);
    bloom.adjustBloomS(2);
    try std.testing.expectEqual(@as(u16, 22), bloom.bloom_s);
    try std.testing.expect(bloom.isValid());
}
