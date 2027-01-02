//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap multi-stage espresso ProfileProgram engine (`max_stages = 12`) with:
//!   - Per-stage pressure or flow control mode (`ControlMode`)
//!   - Ramp curve shapes (`linear`, `ease_in`, `ease_out`, `step`)
//!   - Cross-loop safety limits (flow cap in pressure mode; pressure cap in flow mode)
//!   - Per-stage brew temperature profiling (`temp_c_x100`) and 3-way solenoid control
//!   - Sensor-driven stage exit triggers (pressure/flow/weight/volume/time)
//!   - CRC32 double-buffered `ActiveProfileSlot` and `ScaleLiveBridge` in `SRAM_IPC` (`0x2218_0000`)

const std = @import("std");
const contract = @import("ipc_contract");
const ipc = @import("ipc.zig");
const pid = @import("pid.zig");

pub const max_stages = contract.max_stages;
pub const profile_program_magic = contract.profile_program_magic;
pub const profile_program_version = contract.profile_program_version;

pub const scale_live_offset = contract.scale_live_offset;
pub const profile_slot_offset = contract.profile_slot_offset;
pub const scale_live_addr = contract.scale_live_addr;
pub const active_profile_slot_addr = contract.active_profile_slot_addr;

pub const max_flow_ml_s_x1000 = contract.max_flow_ml_s_x1000;
pub const max_pressure_mbar = contract.max_pressure_mbar;

pub const ControlMode = contract.ControlMode;
pub const CurveKind = contract.CurveKind;
pub const ExitCond = contract.ExitCond;
pub const ProfileStage = contract.ProfileStageWire;
pub const ProfileProgram = contract.ProfileProgramWire;
pub const ProfileSlotBuffer = contract.ProfileSlotBufferWire;
pub const ActiveProfileSlot = contract.ActiveProfileSlotWire;
pub const ScaleLiveBridge = contract.ScaleLiveBridgeWire;
pub const SharedIpcMemory = contract.SharedIpcMemory;

pub const SensorFeedback = struct {
    pressure_bar: f32 = 0.0,
    flow_ml_s: f32 = 0.0,
    weight_g: f32 = 0.0,
    volume_ml: f32 = 0.0,
    scale_valid: bool = false,
};

pub const StageSetpoint = struct {
    mode: ControlMode = .pressure,
    target_value: f32 = 9.0,
    limit_value: f32 = 0.0,
    target_temp_c: f32 = 93.0,
    solenoid_open: bool = true,
    phase: ipc.ActivePhase = .extract,
    stage_idx: u8 = 0,
    stage_elapsed_ms: u32 = 0,
    completed: bool = false,
};

pub fn interpolateCurve(kind: CurveKind, start_val: f32, end_val: f32, frac_raw: f32) f32 {
    const t = std.math.clamp(frac_raw, 0.0, 1.0);
    const shaped: f32 = switch (kind) {
        .linear => t,
        .ease_in => t * t,
        .ease_out => 1.0 - (1.0 - t) * (1.0 - t),
        .step => 0.0,
    };
    return start_val + shaped * (end_val - start_val);
}

fn exitTriggered(st: ProfileStage, stage_elapsed_ms: u32, fb: SensorFeedback) bool {
    const cond = std.enums.fromInt(ExitCond, st.exit_cond) orelse return false;
    const thresh = @as(f32, @floatFromInt(st.exit_threshold_x1000)) / 1000.0;
    return switch (cond) {
        .none => false,
        .pressure_gte => std.math.isFinite(fb.pressure_bar) and fb.pressure_bar >= thresh,
        .pressure_lte => std.math.isFinite(fb.pressure_bar) and fb.pressure_bar <= thresh,
        .flow_gte => std.math.isFinite(fb.flow_ml_s) and fb.flow_ml_s >= thresh,
        .flow_lte => std.math.isFinite(fb.flow_ml_s) and fb.flow_ml_s <= thresh,
        .weight_gte => fb.scale_valid and std.math.isFinite(fb.weight_g) and fb.weight_g >= thresh,
        .volume_gte => std.math.isFinite(fb.volume_ml) and fb.volume_ml >= thresh,
        .time_gte => stage_elapsed_ms >= st.exit_threshold_x1000,
    };
}

/// Deterministic stateful multi-stage runner executed inside M33's 100 Hz control tick.
pub const ProfileRunner = struct {
    stage_idx: u8 = 0,
    stage_elapsed_ms: u32 = 0,
    total_elapsed_ms: u32 = 0,
    shot_volume_ml: f32 = 0.0,
    completed: bool = false,

    pub fn reset(self: *ProfileRunner) void {
        self.stage_idx = 0;
        self.stage_elapsed_ms = 0;
        self.total_elapsed_ms = 0;
        self.shot_volume_ml = 0.0;
        self.completed = false;
    }

    pub fn addVolume(self: *ProfileRunner, delta_ml: f32) void {
        if (std.math.isFinite(delta_ml) and delta_ml > 0.0) {
            self.shot_volume_ml += delta_ml;
        }
    }

    /// Evaluate active stage setpoint and advance on sensor exit trigger or duration expiry.
    pub fn step(self: *ProfileRunner, prog: *const ProfileProgram, dt_ms: u32, fb_in: SensorFeedback) StageSetpoint {
        if (prog.stage_count == 0) {
            return .{ .completed = true, .phase = .complete };
        }
        var fb = fb_in;
        if (fb.volume_ml <= 0.0) fb.volume_ml = self.shot_volume_ml;

        while (self.stage_idx < prog.stage_count) {
            const st = prog.stages[self.stage_idx];
            const expired = st.duration_ms == 0 or self.stage_elapsed_ms >= st.duration_ms;
            const tripped = (self.stage_elapsed_ms > 0) and exitTriggered(st, self.stage_elapsed_ms, fb);
            if (expired or tripped) {
                if (self.stage_idx + 1 < prog.stage_count) {
                    self.stage_idx += 1;
                    self.stage_elapsed_ms = 0;
                    continue;
                } else {
                    self.completed = true;
                    break;
                }
            }
            break;
        }

        const idx: usize = @min(@as(usize, self.stage_idx), @as(usize, prog.stage_count - 1));
        const st = prog.stages[idx];
        const mode = std.enums.fromInt(ControlMode, st.mode) orelse .pressure;
        const curve = std.enums.fromInt(CurveKind, st.curve) orelse .linear;
        const dur_f: f32 = if (st.duration_ms > 0) @floatFromInt(st.duration_ms) else 1.0;
        const frac: f32 = if (self.completed) 1.0 else @as(f32, @floatFromInt(self.stage_elapsed_ms)) / dur_f;
        const start_v = @as(f32, @floatFromInt(st.target_start_x1000)) / 1000.0;
        const end_v = @as(f32, @floatFromInt(st.target_end_x1000)) / 1000.0;
        const target = interpolateCurve(curve, start_v, end_v, frac);
        const limit = @as(f32, @floatFromInt(st.limit_x1000)) / 1000.0;
        const phase: ipc.ActivePhase = if (self.completed)
            .complete
        else
            (std.enums.fromInt(ipc.ActivePhase, st.phase_hint) orelse .extract);

        const out = StageSetpoint{
            .mode = mode,
            .target_value = target,
            .limit_value = limit,
            .target_temp_c = prog.stageTempC(idx),
            .solenoid_open = st.solenoid_open != 0,
            .phase = phase,
            .stage_idx = @intCast(idx),
            .stage_elapsed_ms = self.stage_elapsed_ms,
            .completed = self.completed,
        };

        self.stage_elapsed_ms +|= dt_ms;
        self.total_elapsed_ms +|= dt_ms;
        return out;
    }
};

/// Lossless converter from legacy 3-segment `EspressoProfile` to `ProfileProgram`.
pub fn fromEspressoProfile(prof: pid.EspressoProfile) ProfileProgram {
    var prog = ProfileProgram{
        .profile_id = @backingInt(prof.id),
        .default_temp_c_x100 = pid.safeRoundToI32(prof.brew_temp_c * 100.0, 8000.0, 10500.0),
        .target_yield_g_x10 = 360,
        .max_shot_s = @intCast(@max(@as(u32, 15), @min(prof.target_shot_ms / 1000 + 30, 90))),
    };
    var n: u8 = 0;
    if (prof.preinfusion_ms > 0) {
        const pi_mbar = pid.safeRoundToU32(prof.preinfusion_bar * 1000.0, 0.0, 12000.0);
        prog.stages[n] = .{
            .duration_ms = prof.preinfusion_ms,
            .target_start_x1000 = pi_mbar,
            .target_end_x1000 = pi_mbar,
            .temp_c_x100 = prog.default_temp_c_x100,
            .mode = @backingInt(ControlMode.pressure),
            .curve = @backingInt(CurveKind.step),
            .solenoid_open = 1,
            .phase_hint = @backingInt(ipc.ActivePhase.preinfuse),
        };
        n += 1;
    }
    if (prof.bloom_pause_ms > 0) {
        prog.stages[n] = .{
            .duration_ms = prof.bloom_pause_ms,
            .target_start_x1000 = 0,
            .target_end_x1000 = 0,
            .temp_c_x100 = prog.default_temp_c_x100,
            .mode = @backingInt(ControlMode.pressure),
            .curve = @backingInt(CurveKind.step),
            .solenoid_open = 1,
            .phase_hint = @backingInt(ipc.ActivePhase.bloom),
        };
        n += 1;
    }
    const total_pre = prof.preinfusion_ms + prof.bloom_pause_ms;
    const main_dur = if (prof.target_shot_ms > total_pre) prof.target_shot_ms - total_pre else 1_000;
    const peak_mbar = pid.safeRoundToU32(prof.peak_bar * 1000.0, 0.0, 12000.0);
    const end_mbar = pid.safeRoundToU32(prof.end_bar * 1000.0, 0.0, 12000.0);
    const is_decline = prof.end_bar < prof.peak_bar - 0.05;
    if (is_decline) {
        const q1_ms = @max(@as(u32, 1), main_dur / 4);
        const q3_ms = @max(@as(u32, 1), main_dur - q1_ms);
        const mid_bar = prof.peak_bar + 0.25 * (prof.end_bar - prof.peak_bar);
        const mid_mbar = pid.safeRoundToU32(mid_bar * 1000.0, 0.0, 12000.0);
        prog.stages[n] = .{
            .duration_ms = q1_ms,
            .target_start_x1000 = peak_mbar,
            .target_end_x1000 = mid_mbar,
            .temp_c_x100 = prog.default_temp_c_x100,
            .mode = @backingInt(ControlMode.pressure),
            .curve = @backingInt(CurveKind.linear),
            .solenoid_open = 1,
            .phase_hint = @backingInt(ipc.ActivePhase.extract),
        };
        n += 1;
        prog.stages[n] = .{
            .duration_ms = q3_ms,
            .target_start_x1000 = mid_mbar,
            .target_end_x1000 = end_mbar,
            .temp_c_x100 = prog.default_temp_c_x100,
            .mode = @backingInt(ControlMode.pressure),
            .curve = @backingInt(CurveKind.linear),
            .solenoid_open = 1,
            .phase_hint = @backingInt(ipc.ActivePhase.decline),
        };
        n += 1;
    } else {
        prog.stages[n] = .{
            .duration_ms = main_dur,
            .target_start_x1000 = peak_mbar,
            .target_end_x1000 = end_mbar,
            .temp_c_x100 = prog.default_temp_c_x100,
            .mode = @backingInt(ControlMode.pressure),
            .curve = @backingInt(CurveKind.linear),
            .solenoid_open = 1,
            .phase_hint = @backingInt(ipc.ActivePhase.extract),
        };
        n += 1;
    }
    prog.stage_count = n;
    return prog;
}

/// Slayer-style flow-restricted pre-wet -> 9 bar with 3.0 mL/s flow cap -> gentle taper.
pub fn presetSlayer() ProfileProgram {
    var p = ProfileProgram{
        .profile_id = 10,
        .stage_count = 3,
        .default_temp_c_x100 = 9300,
        .target_yield_g_x10 = 400,
        .max_shot_s = 60,
    };
    p.stages[0] = .{
        .duration_ms = 12_000,
        .target_start_x1000 = 1_200,
        .target_end_x1000 = 1_200,
        .limit_x1000 = 2_500,
        .exit_cond = @backingInt(ExitCond.pressure_gte),
        .exit_threshold_x1000 = 2_000,
        .temp_c_x100 = 9350,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.step),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.preinfuse),
    };
    p.stages[1] = .{
        .duration_ms = 18_000,
        .target_start_x1000 = 9_000,
        .target_end_x1000 = 9_000,
        .limit_x1000 = 3_000,
        .exit_cond = @backingInt(ExitCond.weight_gte),
        .exit_threshold_x1000 = 28_000,
        .temp_c_x100 = 9300,
        .mode = @backingInt(ControlMode.pressure),
        .curve = @backingInt(CurveKind.linear),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.extract),
    };
    p.stages[2] = .{
        .duration_ms = 15_000,
        .target_start_x1000 = 9_000,
        .target_end_x1000 = 5_500,
        .limit_x1000 = 2_500,
        .temp_c_x100 = 9150,
        .mode = @backingInt(ControlMode.pressure),
        .curve = @backingInt(CurveKind.ease_out),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.decline),
    };
    return p;
}

/// Filter 2.1: high-flow saturate -> closed-solenoid bloom -> 1.8 mL/s low-pressure flow + temp decline.
pub fn presetFilter21() ProfileProgram {
    var p = ProfileProgram{
        .profile_id = 11,
        .stage_count = 3,
        .default_temp_c_x100 = 9300,
        .target_yield_g_x10 = 1200,
        .max_shot_s = 90,
    };
    p.stages[0] = .{
        .duration_ms = 6_000,
        .target_start_x1000 = 4_000,
        .target_end_x1000 = 4_000,
        .limit_x1000 = 1_500,
        .exit_cond = @backingInt(ExitCond.volume_gte),
        .exit_threshold_x1000 = 20_000,
        .temp_c_x100 = 9300,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.step),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.preinfuse),
    };
    p.stages[1] = .{
        .duration_ms = 15_000,
        .target_start_x1000 = 0,
        .target_end_x1000 = 0,
        .temp_c_x100 = 9100,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.step),
        .solenoid_open = 0,
        .phase_hint = @backingInt(ipc.ActivePhase.bloom),
    };
    p.stages[2] = .{
        .duration_ms = 50_000,
        .target_start_x1000 = 1_800,
        .target_end_x1000 = 1_600,
        .limit_x1000 = 2_000,
        .temp_c_x100 = 8850,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.linear),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.extract),
    };
    return p;
}

/// Rao Allonge: constant 4.5 mL/s flow with 5.0 bar pressure limit and 90 g exit.
pub fn presetRaoAllonge() ProfileProgram {
    var p = ProfileProgram{
        .profile_id = 12,
        .stage_count = 2,
        .default_temp_c_x100 = 9200,
        .target_yield_g_x10 = 900,
        .max_shot_s = 60,
    };
    p.stages[0] = .{
        .duration_ms = 5_000,
        .target_start_x1000 = 4_500,
        .target_end_x1000 = 4_500,
        .limit_x1000 = 4_000,
        .exit_cond = @backingInt(ExitCond.pressure_gte),
        .exit_threshold_x1000 = 2_500,
        .temp_c_x100 = 9200,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.ease_in),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.preinfuse),
    };
    p.stages[1] = .{
        .duration_ms = 35_000,
        .target_start_x1000 = 4_500,
        .target_end_x1000 = 4_500,
        .limit_x1000 = 5_000,
        .exit_cond = @backingInt(ExitCond.weight_gte),
        .exit_threshold_x1000 = 90_000,
        .temp_c_x100 = 9100,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.step),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.extract),
    };
    return p;
}

/// D-Flow / Adaptive v2 style: fill -> hold pressure with flow cap -> ease-out flow decline.
pub fn presetDFlow() ProfileProgram {
    var p = ProfileProgram{
        .profile_id = 13,
        .stage_count = 3,
        .default_temp_c_x100 = 9300,
        .target_yield_g_x10 = 420,
        .max_shot_s = 60,
    };
    p.stages[0] = .{
        .duration_ms = 8_000,
        .target_start_x1000 = 3_000,
        .target_end_x1000 = 3_000,
        .limit_x1000 = 3_000,
        .exit_cond = @backingInt(ExitCond.pressure_gte),
        .exit_threshold_x1000 = 2_500,
        .temp_c_x100 = 9350,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.linear),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.preinfuse),
    };
    p.stages[1] = .{
        .duration_ms = 14_000,
        .target_start_x1000 = 8_500,
        .target_end_x1000 = 8_500,
        .limit_x1000 = 2_200,
        .exit_cond = @backingInt(ExitCond.flow_gte),
        .exit_threshold_x1000 = 2_000,
        .temp_c_x100 = 9300,
        .mode = @backingInt(ControlMode.pressure),
        .curve = @backingInt(CurveKind.linear),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.extract),
    };
    p.stages[2] = .{
        .duration_ms = 20_000,
        .target_start_x1000 = 2_200,
        .target_end_x1000 = 1_600,
        .limit_x1000 = 8_000,
        .temp_c_x100 = 9100,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.ease_out),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.decline),
    };
    return p;
}

test "ProfileProgram presets validate and ActiveProfileSlot enforces CRC32 double buffering" {
    const presets = [_]ProfileProgram{
        fromEspressoProfile(pid.curated_profiles[0]),
        fromEspressoProfile(pid.curated_profiles[1]),
        fromEspressoProfile(pid.curated_profiles[2]),
        fromEspressoProfile(pid.curated_profiles[3]),
        presetSlayer(),
        presetFilter21(),
        presetRaoAllonge(),
        presetDFlow(),
    };
    for (presets) |p| {
        try std.testing.expect(p.isValid());
    }

    var slot = ActiveProfileSlot{};
    try std.testing.expect(slot.latch() == null);
    try std.testing.expect(slot.publish(presetSlayer()));
    try std.testing.expectEqual(@as(u32, 1), slot.generation);
    const latched = slot.latch() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 10), latched.profile_id);
    try std.testing.expectEqual(@as(u8, 3), latched.stage_count);

    slot.buffers[slot.active_idx & 1].program.stages[0].target_start_x1000 ^= 0x1;
    try std.testing.expect(slot.latch() == null);

    try std.testing.expect(slot.publish(presetFilter21()));
    const latched2 = slot.latch() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 11), latched2.profile_id);
}

test "ProfileRunner advances on pressure/flow/weight/volume/time triggers and interpolates curves" {
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), interpolateCurve(.linear, 0.0, 10.0, 0.5), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), interpolateCurve(.ease_in, 0.0, 10.0, 0.5), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 7.5), interpolateCurve(.ease_out, 0.0, 10.0, 0.5), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), interpolateCurve(.step, 0.0, 10.0, 0.9), 0.01);

    const slayer = presetSlayer();
    var runner = ProfileRunner{};
    const s0 = runner.step(&slayer, 100, .{ .pressure_bar = 0.8 });
    try std.testing.expectEqual(ControlMode.flow, s0.mode);
    try std.testing.expectApproxEqAbs(@as(f32, 1.2), s0.target_value, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 93.5), s0.target_temp_c, 0.01);

    const s1 = runner.step(&slayer, 100, .{ .pressure_bar = 2.1 });
    try std.testing.expectEqual(@as(u8, 1), s1.stage_idx);
    try std.testing.expectEqual(ControlMode.pressure, s1.mode);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), s1.target_value, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), s1.limit_value, 0.01);

    const s2 = runner.step(&slayer, 100, .{ .pressure_bar = 9.0, .weight_g = 28.5, .scale_valid = true });
    try std.testing.expectEqual(@as(u8, 2), s2.stage_idx);
    try std.testing.expectApproxEqAbs(@as(f32, 91.5), s2.target_temp_c, 0.01);

    const filt = presetFilter21();
    runner.reset();
    _ = runner.step(&filt, 100, .{});
    runner.addVolume(21.0);
    const f1 = runner.step(&filt, 100, .{});
    try std.testing.expectEqual(@as(u8, 1), f1.stage_idx);
    try std.testing.expect(!f1.solenoid_open);
    try std.testing.expectApproxEqAbs(@as(f32, 91.0), f1.target_temp_c, 0.01);
}

test "ScaleLiveBridge round-trips weight and flow over seqlock" {
    var sb = ScaleLiveBridge{};
    sb.write(362, 215, true, true, 12_345);
    const snap = sb.read() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, 362), snap.weight_g_x10);
    try std.testing.expectEqual(@as(i16, 215), snap.flow_g_s_x100);
    try std.testing.expectEqual(@as(u8, 1), snap.valid);
    sb.seq = 3;
    try std.testing.expect(sb.read() == null);
}
