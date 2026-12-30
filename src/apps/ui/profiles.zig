//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Canonical 4 espresso extraction profiles (`9-Bar Flat`, `Blooming`,
//! `Londinium`, `Turbo`) unified across M33, UI, and Web API with
//! multi-stage pressure/flow/temperature curves and on-device editing helpers.

const std = @import("std");
const schedule = @import("schedule.zig");

pub const profile_count: usize = 4;
pub const max_stages: usize = 4;

pub const min_brew_temp_c_x100: i32 = 8500;
pub const max_brew_temp_c_x100: i32 = 9800;
pub const min_steam_temp_c_x100: i32 = 13500;
pub const max_steam_temp_c_x100: i32 = 15000;
pub const max_pressure_bar_x1000: u32 = 12000;
pub const min_yield_g_x10: u16 = 100;
pub const max_yield_g_x10: u16 = 1200;

pub const ProfileId = enum(u8) {
    flat_9bar = 0,
    blooming = 1,
    londinium = 2,
    turbo = 3,

    pub fn fromIndex(idx: u8) ProfileId {
        return switch (idx) {
            0 => .flat_9bar,
            1 => .blooming,
            2 => .londinium,
            else => .turbo,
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
};

pub const Stage = struct {
    phase: ShotPhase,
    duration_s: u16,
    pressure_start_mbar: u32,
    pressure_end_mbar: u32,
    flow_limit_ml_s_x100: u16,
};

pub const Profile = struct {
    id: ProfileId,
    name: []const u8,
    short_desc: []const u8,
    brew_temp_c_x100: i32,
    peak_pressure_mbar: u32,
    end_pressure_mbar: u32,
    preinfuse_s: u16,
    preinfuse_pressure_mbar: u32,
    bloom_s: u16,
    dose_g_x10: u16,
    target_yield_g_x10: u16,
    target_time_s: u16,
    stage_count: u8,
    stages: [max_stages]Stage,

    pub fn stageSlice(self: *const Profile) []const Stage {
        return self.stages[0..self.stage_count];
    }

    pub fn rebuildStages(self: *Profile) void {
        var idx: u8 = 0;
        var used_s: u16 = 0;
        if (self.preinfuse_s > 0) {
            self.stages[idx] = .{
                .phase = .preinfuse,
                .duration_s = self.preinfuse_s,
                .pressure_start_mbar = self.preinfuse_pressure_mbar,
                .pressure_end_mbar = self.preinfuse_pressure_mbar,
                .flow_limit_ml_s_x100 = 350,
            };
            idx += 1;
            used_s += self.preinfuse_s;
        }
        if (self.bloom_s > 0) {
            self.stages[idx] = .{
                .phase = .bloom,
                .duration_s = self.bloom_s,
                .pressure_start_mbar = 0,
                .pressure_end_mbar = 0,
                .flow_limit_ml_s_x100 = 0,
            };
            idx += 1;
            used_s += self.bloom_s;
        }
        const rem_s: u16 = if (self.target_time_s > used_s) self.target_time_s - used_s else 10;
        const main_phase: ShotPhase = if (self.end_pressure_mbar < self.peak_pressure_mbar) .decline else .extract;
        self.stages[idx] = .{
            .phase = main_phase,
            .duration_s = rem_s,
            .pressure_start_mbar = self.peak_pressure_mbar,
            .pressure_end_mbar = self.end_pressure_mbar,
            .flow_limit_ml_s_x100 = 400,
        };
        idx += 1;
        while (idx < max_stages) : (idx += 1) {
            self.stages[idx] = .{
                .phase = .idle,
                .duration_s = 0,
                .pressure_start_mbar = 0,
                .pressure_end_mbar = 0,
                .flow_limit_ml_s_x100 = 0,
            };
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

    pub fn adjustTargetYield(self: *Profile, delta_g_x10: i32) void {
        const next: i32 = @as(i32, self.target_yield_g_x10) + delta_g_x10;
        self.target_yield_g_x10 = @intCast(std.math.clamp(next, @as(i32, min_yield_g_x10), @as(i32, max_yield_g_x10)));
    }

    pub fn adjustPreinfuseS(self: *Profile, delta_s: i32) void {
        const next: i32 = @as(i32, self.preinfuse_s) + delta_s;
        self.preinfuse_s = @intCast(std.math.clamp(next, 0, 15));
        self.rebuildStages();
    }

    pub fn adjustBloomS(self: *Profile, delta_s: i32) void {
        const next: i32 = @as(i32, self.bloom_s) + delta_s;
        self.bloom_s = @intCast(std.math.clamp(next, 0, 20));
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

    pub fn evaluateAt(self: *const Profile, elapsed_ms: u32) struct { phase: ShotPhase, target_mbar: u32 } {
        var cursor_ms: u32 = 0;
        for (self.stageSlice()) |st| {
            const dur_ms: u32 = @as(u32, st.duration_s) * 1000;
            if (dur_ms == 0) continue;
            if (elapsed_ms < cursor_ms + dur_ms) {
                const local_ms = elapsed_ms - cursor_ms;
                const p0: i64 = st.pressure_start_mbar;
                const p1: i64 = st.pressure_end_mbar;
                const interp = p0 + @divTrunc((p1 - p0) * @as(i64, local_ms), @as(i64, dur_ms));
                return .{
                    .phase = st.phase,
                    .target_mbar = @intCast(@max(0, interp)),
                };
            }
            cursor_ms += dur_ms;
        }
        return .{ .phase = .done, .target_mbar = 0 };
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

    /// Compile this UI profile into a multi-stage `ProfileProgramWire` with active flow limits.
    pub fn toWireProgram(self: *const Profile) schedule.ProfileProgramWire {
        var prog = schedule.ProfileProgramWire{
            .stage_count = 0,
            .profile_id = @backingInt(self.id),
            .default_temp_c_x100 = self.brew_temp_c_x100,
            .target_yield_g_x10 = self.target_yield_g_x10,
            .max_shot_s = @max(self.target_time_s, @as(u16, 45)),
        };
        var n: u8 = 0;
        for (self.stageSlice()) |st| {
            if (st.duration_s == 0 or n >= 12) continue;
            prog.stages[n] = .{
                .duration_ms = @as(u32, st.duration_s) * 1000,
                .target_start_x1000 = st.pressure_start_mbar,
                .target_end_x1000 = st.pressure_end_mbar,
                .limit_x1000 = @as(u32, st.flow_limit_ml_s_x100) * 10,
                .temp_c_x100 = self.brew_temp_c_x100,
                .mode = 0,
                .curve = if (st.pressure_start_mbar == st.pressure_end_mbar) 3 else 0,
                .exit_cond = 0,
                .solenoid_open = 1,
                .phase_hint = @backingInt(st.phase),
            };
            n += 1;
        }
        prog.stage_count = n;
        return prog;
    }
};

pub const default_profiles: [profile_count]Profile = .{
    .{
        .id = .flat_9bar,
        .name = "9-Bar Flat",
        .short_desc = "93.0C | 9.0 bar | 36g / 30s",
        .brew_temp_c_x100 = 9300,
        .peak_pressure_mbar = 9000,
        .end_pressure_mbar = 9000,
        .preinfuse_s = 4,
        .preinfuse_pressure_mbar = 2000,
        .bloom_s = 0,
        .dose_g_x10 = 180,
        .target_yield_g_x10 = 360,
        .target_time_s = 30,
        .stage_count = 2,
        .stages = .{
            .{ .phase = .preinfuse, .duration_s = 4, .pressure_start_mbar = 2000, .pressure_end_mbar = 2000, .flow_limit_ml_s_x100 = 300 },
            .{ .phase = .extract, .duration_s = 26, .pressure_start_mbar = 9000, .pressure_end_mbar = 9000, .flow_limit_ml_s_x100 = 400 },
            .{ .phase = .idle, .duration_s = 0, .pressure_start_mbar = 0, .pressure_end_mbar = 0, .flow_limit_ml_s_x100 = 0 },
            .{ .phase = .idle, .duration_s = 0, .pressure_start_mbar = 0, .pressure_end_mbar = 0, .flow_limit_ml_s_x100 = 0 },
        },
    },
    .{
        .id = .blooming,
        .name = "Blooming",
        .short_desc = "93.5C | 8s bloom | 8.5->6 bar | 42g",
        .brew_temp_c_x100 = 9350,
        .peak_pressure_mbar = 8500,
        .end_pressure_mbar = 6000,
        .preinfuse_s = 4,
        .preinfuse_pressure_mbar = 2000,
        .bloom_s = 8,
        .dose_g_x10 = 180,
        .target_yield_g_x10 = 420,
        .target_time_s = 36,
        .stage_count = 3,
        .stages = .{
            .{ .phase = .preinfuse, .duration_s = 4, .pressure_start_mbar = 2000, .pressure_end_mbar = 2000, .flow_limit_ml_s_x100 = 400 },
            .{ .phase = .bloom, .duration_s = 8, .pressure_start_mbar = 0, .pressure_end_mbar = 0, .flow_limit_ml_s_x100 = 0 },
            .{ .phase = .decline, .duration_s = 24, .pressure_start_mbar = 8500, .pressure_end_mbar = 6000, .flow_limit_ml_s_x100 = 250 },
            .{ .phase = .idle, .duration_s = 0, .pressure_start_mbar = 0, .pressure_end_mbar = 0, .flow_limit_ml_s_x100 = 0 },
        },
    },
    .{
        .id = .londinium,
        .name = "Londinium",
        .short_desc = "93.0C | 5s PI | 9->5 bar | 38g",
        .brew_temp_c_x100 = 9300,
        .peak_pressure_mbar = 9000,
        .end_pressure_mbar = 5000,
        .preinfuse_s = 5,
        .preinfuse_pressure_mbar = 3000,
        .bloom_s = 0,
        .dose_g_x10 = 180,
        .target_yield_g_x10 = 380,
        .target_time_s = 32,
        .stage_count = 2,
        .stages = .{
            .{ .phase = .preinfuse, .duration_s = 5, .pressure_start_mbar = 3000, .pressure_end_mbar = 3000, .flow_limit_ml_s_x100 = 350 },
            .{ .phase = .decline, .duration_s = 27, .pressure_start_mbar = 9000, .pressure_end_mbar = 5000, .flow_limit_ml_s_x100 = 250 },
            .{ .phase = .idle, .duration_s = 0, .pressure_start_mbar = 0, .pressure_end_mbar = 0, .flow_limit_ml_s_x100 = 0 },
            .{ .phase = .idle, .duration_s = 0, .pressure_start_mbar = 0, .pressure_end_mbar = 0, .flow_limit_ml_s_x100 = 0 },
        },
    },
    .{
        .id = .turbo,
        .name = "Turbo",
        .short_desc = "91.5C | 6->5.5 bar | 48g / 18s",
        .brew_temp_c_x100 = 9150,
        .peak_pressure_mbar = 6000,
        .end_pressure_mbar = 5500,
        .preinfuse_s = 2,
        .preinfuse_pressure_mbar = 2500,
        .bloom_s = 0,
        .dose_g_x10 = 180,
        .target_yield_g_x10 = 480,
        .target_time_s = 18,
        .stage_count = 2,
        .stages = .{
            .{ .phase = .preinfuse, .duration_s = 2, .pressure_start_mbar = 2500, .pressure_end_mbar = 2500, .flow_limit_ml_s_x100 = 500 },
            .{ .phase = .decline, .duration_s = 16, .pressure_start_mbar = 6000, .pressure_end_mbar = 5500, .flow_limit_ml_s_x100 = 450 },
            .{ .phase = .idle, .duration_s = 0, .pressure_start_mbar = 0, .pressure_end_mbar = 0, .flow_limit_ml_s_x100 = 0 },
            .{ .phase = .idle, .duration_s = 0, .pressure_start_mbar = 0, .pressure_end_mbar = 0, .flow_limit_ml_s_x100 = 0 },
        },
    },
};

pub fn getDefault(id: ProfileId) Profile {
    return default_profiles[@backingInt(id)];
}

test "all 4 canonical profiles are valid and match shared spec" {
    for (default_profiles, 0..) |p, idx| {
        try std.testing.expect(p.isValid());
        try std.testing.expectEqual(@as(u8, @intCast(idx)), @backingInt(p.id));
    }
    try std.testing.expectEqual(@as(i32, 9300), default_profiles[0].brew_temp_c_x100);
    try std.testing.expectEqual(@as(u16, 360), default_profiles[0].target_yield_g_x10);
    try std.testing.expectEqual(@as(i32, 9350), default_profiles[1].brew_temp_c_x100);
    try std.testing.expectEqual(@as(u16, 8), default_profiles[1].bloom_s);
    try std.testing.expectEqual(@as(u16, 420), default_profiles[1].target_yield_g_x10);
    try std.testing.expectEqual(@as(i32, 9300), default_profiles[2].brew_temp_c_x100);
    try std.testing.expectEqual(@as(u32, 5000), default_profiles[2].end_pressure_mbar);
    try std.testing.expectEqual(@as(i32, 9150), default_profiles[3].brew_temp_c_x100);
    try std.testing.expectEqual(@as(u16, 480), default_profiles[3].target_yield_g_x10);
}

test "Londinium lever profile ramps down smoothly across 9->5 bar decline stage" {
    const lon = getDefault(.londinium);
    const p_pre = lon.evaluateAt(2_000);
    try std.testing.expectEqual(ShotPhase.preinfuse, p_pre.phase);
    try std.testing.expectEqual(@as(u32, 3000), p_pre.target_mbar);

    const p_mid = lon.evaluateAt(18_500);
    try std.testing.expectEqual(ShotPhase.decline, p_mid.phase);
    try std.testing.expectEqual(@as(u32, 7000), p_mid.target_mbar);

    const p_done = lon.evaluateAt(35_000);
    try std.testing.expectEqual(ShotPhase.done, p_done.phase);
    try std.testing.expectEqual(@as(u32, 0), p_done.target_mbar);
}

test "Blooming profile enters zero-bar bloom phase and supports live editing" {
    var bloom = getDefault(.blooming);
    const ev = bloom.evaluateAt(8_000);
    try std.testing.expectEqual(ShotPhase.bloom, ev.phase);
    try std.testing.expectEqual(@as(u32, 0), ev.target_mbar);

    bloom.adjustBrewTemp(50);
    try std.testing.expectEqual(@as(i32, 9400), bloom.brew_temp_c_x100);
    bloom.adjustTargetYield(20);
    try std.testing.expectEqual(@as(u16, 440), bloom.target_yield_g_x10);
    bloom.adjustBloomS(2);
    try std.testing.expectEqual(@as(u16, 10), bloom.bloom_s);
    try std.testing.expect(bloom.isValid());
}
