//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap deterministic PID + flow-gated inlet-water feedforward boiler
//! controller, ULKA/OPV flow estimator, pressure profiler, unified 4 curated
//! profiles, and UI-independent House Default (93.0 C / 9.0 bar) fallback.

const std = @import("std");
const ipc = @import("ipc.zig");
const safety = @import("safety.zig");

pub const house_default_temp_c: f32 = 93.0;
pub const house_default_pressure_bar: f32 = 9.0;
pub const default_steam_temp_c: f32 = 148.0;
pub const min_brew_temp_c: f32 = 80.0;
pub const max_brew_temp_c: f32 = safety.gaggia_e24_brew_temp_max_c; // 105.0 C
pub const min_steam_temp_c: f32 = 130.0;
pub const max_steam_temp_c: f32 = safety.gaggia_e24_steam_temp_max_c; // 150.0 C
pub const min_pressure_bar: f32 = 1.0;
pub const max_pressure_bar: f32 = 12.0;

/// Safe float-to-integer conversion guarding all `@intFromFloat` calls against NaN/Inf.
pub fn safeRoundToU16(v: f32, lo: f32, hi: f32) u16 {
    if (!std.math.isFinite(v)) return 0;
    const clamped = std.math.clamp(v, lo, hi);
    return @intFromFloat(@round(clamped));
}

pub fn safeRoundToU32(v: f32, lo: f32, hi: f32) u32 {
    if (!std.math.isFinite(v)) return 0;
    const clamped = std.math.clamp(v, lo, hi);
    return @intFromFloat(@round(clamped));
}

pub fn safeRoundToI32(v: f32, lo: f32, hi: f32) i32 {
    if (!std.math.isFinite(v)) return 0;
    const clamped = std.math.clamp(v, lo, hi);
    return @intFromFloat(@round(clamped));
}

pub const ProfileId = enum(u8) {
    flat_9bar = 0,
    blooming = 1,
    londinium = 2,
    turbo = 3,
};

/// Fixed-layout espresso extraction profile (no heap strings or slices).
pub const EspressoProfile = struct {
    id: ProfileId,
    brew_temp_c: f32,
    preinfusion_ms: u32,
    preinfusion_bar: f32,
    bloom_pause_ms: u32,
    peak_bar: f32,
    end_bar: f32,
    target_shot_ms: u32,
};

/// Canonical 4 curated profiles (unified identically across M33, Plant, and UI):
///   0 flat_9bar: 93.0 C, 4000 ms PI @ 2.0 bar, 0 ms bloom, 9.0 -> 9.0 bar, 30000 ms
///   1 blooming:  93.5 C, 4000 ms PI @ 2.0 bar, 8000 ms bloom (0 bar), 8.5 -> 6.0 bar, 36000 ms
///   2 londinium: 93.0 C, 5000 ms PI @ 3.0 bar, 0 ms bloom, 9.0 -> 5.0 bar, 32000 ms
///   3 turbo:     91.5 C, 2000 ms PI @ 2.5 bar, 0 ms bloom, 6.0 -> 5.5 bar, 18000 ms
pub const curated_profiles = [4]EspressoProfile{
    // 0: House Default / 9-bar Flat
    .{
        .id = .flat_9bar,
        .brew_temp_c = 93.0,
        .preinfusion_ms = 4_000,
        .preinfusion_bar = 2.0,
        .bloom_pause_ms = 0,
        .peak_bar = 9.0,
        .end_bar = 9.0,
        .target_shot_ms = 30_000,
    },
    // 1: Blooming Espresso
    .{
        .id = .blooming,
        .brew_temp_c = 93.5,
        .preinfusion_ms = 4_000,
        .preinfusion_bar = 2.0,
        .bloom_pause_ms = 8_000,
        .peak_bar = 8.5,
        .end_bar = 6.0,
        .target_shot_ms = 36_000,
    },
    // 2: Londinium Lever Decline
    .{
        .id = .londinium,
        .brew_temp_c = 93.0,
        .preinfusion_ms = 5_000,
        .preinfusion_bar = 3.0,
        .bloom_pause_ms = 0,
        .peak_bar = 9.0,
        .end_bar = 5.0,
        .target_shot_ms = 32_000,
    },
    // 3: Turbo Shot
    .{
        .id = .turbo,
        .brew_temp_c = 91.5,
        .preinfusion_ms = 2_000,
        .preinfusion_bar = 2.5,
        .bloom_pause_ms = 0,
        .peak_bar = 6.0,
        .end_bar = 5.5,
        .target_shot_ms = 18_000,
    },
};

/// Compute target grouphead pressure (bar) at `elapsed_ms` into a shot.
pub fn profileTargetPressure(profile: EspressoProfile, elapsed_ms: u32) f32 {
    if (elapsed_ms < profile.preinfusion_ms) {
        return profile.preinfusion_bar;
    }
    const after_pi = elapsed_ms - profile.preinfusion_ms;
    if (after_pi < profile.bloom_pause_ms) {
        return 0.0;
    }
    const main_elapsed = after_pi - profile.bloom_pause_ms;
    const total_pre = profile.preinfusion_ms + profile.bloom_pause_ms;
    const main_dur = if (profile.target_shot_ms > total_pre)
        profile.target_shot_ms - total_pre
    else
        1;
    if (main_elapsed >= main_dur) {
        return profile.end_bar;
    }
    const frac = @as(f32, @floatFromInt(main_elapsed)) / @as(f32, @floatFromInt(main_dur));
    return profile.peak_bar + frac * (profile.end_bar - profile.peak_bar);
}

/// Classify active shot phase for `Telemetry.reserved[0]`.
pub fn profileActivePhase(profile: EspressoProfile, elapsed_ms: u32) ipc.ActivePhase {
    if (elapsed_ms < profile.preinfusion_ms) return .preinfuse;
    const after_pi = elapsed_ms - profile.preinfusion_ms;
    if (after_pi < profile.bloom_pause_ms) return .bloom;
    if (elapsed_ms >= profile.target_shot_ms) return .complete;
    if (profile.end_bar < profile.peak_bar - 0.05) {
        const total_pre = profile.preinfusion_ms + profile.bloom_pause_ms;
        const main_elapsed = after_pi - profile.bloom_pause_ms;
        const main_dur = if (profile.target_shot_ms > total_pre) profile.target_shot_ms - total_pre else 1;
        if (main_elapsed * 4 >= main_dur) return .decline;
    }
    return .extract;
}

/// Physics-based ULKA EX5 / Shades 9-bar OPV grouphead flow estimator (mL/s).
/// Returns 0.0 when outlet is closed, tank is empty, pressure sensor is faulted,
/// or backflushing against a blind basket (preventing blind-basket heater FF overshoot).
pub fn estimateFlowMlPerS(
    pump_duty_permille: u16,
    pressure_bar: f32,
    outlet_open: bool,
    empty_tank: bool,
    pressure_fault: bool,
    blind_basket: bool,
) f32 {
    if (!outlet_open or empty_tank or pressure_fault or blind_basket or pump_duty_permille == 0) {
        return 0.0;
    }
    if (!std.math.isFinite(pressure_bar)) return 0.0;
    const duty = @as(f32, @floatFromInt(@min(pump_duty_permille, 1000))) / 1000.0;
    const p = std.math.clamp(pressure_bar, 0.0, 15.0);
    const norm = 1.0 - (p / 15.0);
    const q_pump: f32 = if (norm > 0.0)
        duty * 10.83 * std.math.pow(f32, norm, 1.35)
    else
        0.0;
    // Shades 9-bar OPV relief (8.85 bar crack, 28.0 mL/s/bar conductance).
    const q_opv: f32 = if (p > 8.85) 28.0 * (p - 8.85) else 0.0;
    return @max(0.0, q_pump - q_opv);
}

/// Calibrated gains for E24 108 mL / 1.10 kg brass boiler (1,350 W) thermal PID +
/// flow-gated cold-water inlet enthalpy feedforward.
pub const BoilerPidConfig = struct {
    /// Proportional gain (permille / C; calibrated toward plant-validated 0.75/C).
    kp_permille_per_c: f32 = 550.0,
    /// Integral gain (permille / (C * s); calibrated toward plant-validated 0.12/(C*s)).
    ki_permille_per_c_s: f32 = 80.0,
    /// Derivative gain (permille * s / C), applied on measurement to avoid setpoint kick.
    kd_permille_s_per_c: f32 = 300.0,
    /// Integral clamp in permille.
    i_min_permille: f32 = -250.0,
    i_max_permille: f32 = 450.0,
    /// Legacy pump-coupled feedforward permille at 100% pump duty (used by `step()`).
    feedforward_permille_at_full_pump: f32 = 550.0,
    /// Flow-gated cold-water inlet enthalpy feedforward (permille per mL/s):
    /// 1 mL/s * 4.186 J/g/K * 73 K / 1350 W = ~226 permille per mL/s.
    feedforward_permille_per_ml_s: f32 = 225.0,
    /// Low-pass filter alpha for derivative term.
    d_alpha: f32 = 0.15,
};

/// Deterministic zero-heap boiler thermal PID controller.
pub const BoilerPid = struct {
    cfg: BoilerPidConfig = .{},
    integral: f32 = 0.0,
    prev_temp_c: f32 = 0.0,
    d_filtered: f32 = 0.0,
    initialized: bool = false,

    pub fn init(cfg: BoilerPidConfig) BoilerPid {
        return .{ .cfg = cfg };
    }

    pub fn reset(self: *BoilerPid) void {
        self.integral = 0.0;
        self.d_filtered = 0.0;
        self.initialized = false;
    }

    /// Compute boiler SSR duty in permille `[0..1000]` with explicit estimated flow (mL/s).
    /// Zero flow (blind basket, empty tank, idle) injects strictly zero feedforward.
    pub fn stepWithFlow(
        self: *BoilerPid,
        setpoint_c: f32,
        measured_c: f32,
        dt_s: f32,
        est_flow_ml_s: f32,
    ) u16 {
        if (!std.math.isFinite(setpoint_c) or
            !std.math.isFinite(measured_c) or
            !std.math.isFinite(dt_s) or
            dt_s <= 0.0)
        {
            return 0;
        }
        const flow = if (std.math.isFinite(est_flow_ml_s)) @max(0.0, est_flow_ml_s) else 0.0;
        const ff_term = std.math.clamp(self.cfg.feedforward_permille_per_ml_s * flow, 0.0, 800.0);
        return self.stepInternal(setpoint_c, measured_c, dt_s, ff_term);
    }

    /// Backward-compatible boiler PID step taking raw `pump_duty_permille`.
    pub fn step(
        self: *BoilerPid,
        setpoint_c: f32,
        measured_c: f32,
        dt_s: f32,
        pump_duty_permille: u16,
    ) u16 {
        if (!std.math.isFinite(setpoint_c) or
            !std.math.isFinite(measured_c) or
            !std.math.isFinite(dt_s) or
            dt_s <= 0.0)
        {
            return 0;
        }
        const pump_frac = @as(f32, @floatFromInt(@min(pump_duty_permille, 1000))) / 1000.0;
        const ff_term = self.cfg.feedforward_permille_at_full_pump * pump_frac;
        return self.stepInternal(setpoint_c, measured_c, dt_s, ff_term);
    }

    fn stepInternal(
        self: *BoilerPid,
        setpoint_c: f32,
        measured_c: f32,
        dt_s: f32,
        ff_term: f32,
    ) u16 {
        const err = setpoint_c - measured_c;
        const p_term = self.cfg.kp_permille_per_c * err;

        var d_term: f32 = 0.0;
        if (self.initialized) {
            const d_meas = (measured_c - self.prev_temp_c) / dt_s;
            self.d_filtered = self.cfg.d_alpha * d_meas + (1.0 - self.cfg.d_alpha) * self.d_filtered;
            d_term = -self.cfg.kd_permille_s_per_c * self.d_filtered;
        } else {
            self.initialized = true;
            self.d_filtered = 0.0;
        }
        self.prev_temp_c = measured_c;

        const unclamped_pre_i = p_term + self.integral + d_term + ff_term;
        // Conditional anti-windup: only integrate if not pushing further into saturation.
        const sat_high = unclamped_pre_i >= 1000.0 and err > 0.0;
        const sat_low = unclamped_pre_i <= 0.0 and err < 0.0;
        if (!sat_high and !sat_low) {
            self.integral += self.cfg.ki_permille_per_c_s * err * dt_s;
            self.integral = std.math.clamp(self.integral, self.cfg.i_min_permille, self.cfg.i_max_permille);
        }

        const total = p_term + self.integral + d_term + ff_term;
        return safeRoundToU16(total, 0.0, 1000.0);
    }
};

/// Closed-loop pressure controller for ULKA PSM or BLDC PWM duty `[0..1000]`.
pub const PressurePid = struct {
    kp_permille_per_bar: f32 = 160.0,
    ki_permille_per_bar_s: f32 = 90.0,
    ff_permille_per_bar: f32 = 65.0,
    integral: f32 = 0.0,

    pub fn reset(self: *PressurePid) void {
        self.integral = 0.0;
    }

    pub fn step(self: *PressurePid, target_bar: f32, measured_bar: f32, dt_s: f32) u16 {
        if (!std.math.isFinite(target_bar) or
            !std.math.isFinite(measured_bar) or
            !std.math.isFinite(dt_s) or
            target_bar <= 0.05 or
            dt_s <= 0.0)
        {
            self.integral = 0.0;
            return 0;
        }
        const err = target_bar - measured_bar;
        const ff = self.ff_permille_per_bar * target_bar;
        const p_term = self.kp_permille_per_bar * err;
        const pre = ff + p_term + self.integral;
        const sat_high = pre >= 1000.0 and err > 0.0;
        const sat_low = pre <= 0.0 and err < 0.0;
        if (!sat_high and !sat_low) {
            self.integral = std.math.clamp(self.integral + self.ki_permille_per_bar_s * err * dt_s, -300.0, 450.0);
        }
        const total = ff + p_term + self.integral;
        return safeRoundToU16(total, 0.0, 1000.0);
    }
};

/// Closed-loop flow controller / channeling limiter for ULKA PSM or BLDC PWM duty `[0..1000]`.
pub const FlowPid = struct {
    kp_permille_per_ml_s: f32 = 180.0,
    ki_permille_per_ml_s_s: f32 = 110.0,
    ff_permille_per_ml_s: f32 = 95.0,
    integral: f32 = 0.0,

    pub fn reset(self: *FlowPid) void {
        self.integral = 0.0;
    }

    pub fn step(self: *FlowPid, target_ml_s: f32, measured_ml_s: f32, dt_s: f32) u16 {
        if (!std.math.isFinite(target_ml_s) or
            !std.math.isFinite(measured_ml_s) or
            !std.math.isFinite(dt_s) or
            target_ml_s <= 0.05 or
            dt_s <= 0.0)
        {
            self.integral = 0.0;
            return 0;
        }
        const err = target_ml_s - @max(0.0, measured_ml_s);
        const ff = self.ff_permille_per_ml_s * target_ml_s;
        const p_term = self.kp_permille_per_ml_s * err;
        const pre = ff + p_term + self.integral;
        const sat_high = pre >= 1000.0 and err > 0.0;
        const sat_low = pre <= 0.0 and err < 0.0;
        if (!sat_high and !sat_low) {
            self.integral = std.math.clamp(self.integral + self.ki_permille_per_ml_s_s * err * dt_s, -350.0, 450.0);
        }
        const total = ff + p_term + self.integral;
        return safeRoundToU16(total, 0.0, 1000.0);
    }
};

pub const DualLoopResult = struct {
    pump_duty: u16 = 0,
    limited_by_cross_loop: bool = false,
    pressure_duty: u16 = 0,
    flow_duty: u16 = 0,
};

/// Dual-loop min-select pump controller:
///   - Pressure mode (`!flow_mode`): `pump_duty = @min(pressure_duty, flow_limit_duty)` when `limit > 0`
///   - Flow mode (`flow_mode`): `pump_duty = @min(flow_duty, pressure_limit_duty)` when `limit > 0`
pub fn stepDualLoop(
    pressure_pid: *PressurePid,
    flow_pid: *FlowPid,
    flow_mode: bool,
    target: f32,
    limit: f32,
    measured_bar: f32,
    measured_flow_ml_s: f32,
    dt_s: f32,
) DualLoopResult {
    if (!flow_mode) {
        const p_duty = pressure_pid.step(target, measured_bar, dt_s);
        if (limit > 0.05) {
            const f_duty = flow_pid.step(limit, measured_flow_ml_s, dt_s);
            const limited = f_duty < p_duty;
            if (limited and pressure_pid.integral > 0.0) {
                pressure_pid.integral *= 0.85;
            }
            return .{
                .pump_duty = @min(p_duty, f_duty),
                .limited_by_cross_loop = limited,
                .pressure_duty = p_duty,
                .flow_duty = f_duty,
            };
        }
        flow_pid.reset();
        return .{ .pump_duty = p_duty, .pressure_duty = p_duty };
    }

    const f_duty = flow_pid.step(target, measured_flow_ml_s, dt_s);
    if (limit > 0.05) {
        const p_duty = pressure_pid.step(limit, measured_bar, dt_s);
        const limited = p_duty < f_duty;
        if (limited and flow_pid.integral > 0.0) {
            flow_pid.integral *= 0.85;
        }
        return .{
            .pump_duty = @min(f_duty, p_duty),
            .limited_by_cross_loop = limited,
            .pressure_duty = p_duty,
            .flow_duty = f_duty,
        };
    }
    pressure_pid.reset();
    return .{ .pump_duty = f_duty, .flow_duty = f_duty };
}

test "BoilerPid injects flow-gated feedforward, guards NaN/Inf, and clamps anti-windup" {
    var bp = BoilerPid.init(.{});
    try std.testing.expectEqual(@as(u16, 0), bp.stepWithFlow(93.0, 93.0, 0.1, 0.0));

    // At 2.5 mL/s cold-water extraction -> ~563 permille feedforward.
    const brew_duty = bp.stepWithFlow(93.0, 93.0, 0.1, 2.5);
    try std.testing.expect(brew_duty >= 550 and brew_duty <= 575);

    // Blind basket / zero flow -> 0 feedforward!
    try std.testing.expectEqual(@as(u16, 0), bp.stepWithFlow(93.0, 93.0, 0.1, 0.0));

    // NaN / Inf inputs return 0 safely without panicking or corrupting integral.
    try std.testing.expectEqual(@as(u16, 0), bp.stepWithFlow(std.math.nan(f32), 93.0, 0.1, 2.0));
    try std.testing.expectEqual(@as(u16, 0), bp.stepWithFlow(93.0, std.math.inf(f32), 0.1, 2.0));
    try std.testing.expect(std.math.isFinite(bp.integral));

    // Large cold error saturates at 1000 without runaway integral.
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        _ = bp.step(93.0, 25.0, 0.1, 0);
    }
    try std.testing.expect(bp.integral <= bp.cfg.i_max_permille);
}

test "Canonical 4 profiles produce unified pressure curves and phases" {
    const flat = curated_profiles[@backingInt(ProfileId.flat_9bar)];
    try std.testing.expectApproxEqAbs(@as(f32, 93.0), flat.brew_temp_c, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), profileTargetPressure(flat, 2_000), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), profileTargetPressure(flat, 4_000), 0.01);
    try std.testing.expectEqual(ipc.ActivePhase.preinfuse, profileActivePhase(flat, 1_000));
    try std.testing.expectEqual(ipc.ActivePhase.extract, profileActivePhase(flat, 10_000));

    const blooming = curated_profiles[@backingInt(ProfileId.blooming)];
    try std.testing.expectApproxEqAbs(@as(f32, 93.5), blooming.brew_temp_c, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), profileTargetPressure(blooming, 2_000), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), profileTargetPressure(blooming, 8_000), 0.01);
    try std.testing.expectEqual(ipc.ActivePhase.bloom, profileActivePhase(blooming, 8_000));
    try std.testing.expectApproxEqAbs(@as(f32, 8.5), profileTargetPressure(blooming, 12_000), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 6.0), profileTargetPressure(blooming, 36_000), 0.01);

    const londinium = curated_profiles[@backingInt(ProfileId.londinium)];
    try std.testing.expectApproxEqAbs(@as(f32, 93.0), londinium.brew_temp_c, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), profileTargetPressure(londinium, 1_000), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), profileTargetPressure(londinium, 5_000), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), profileTargetPressure(londinium, 32_000), 0.01);

    const turbo = curated_profiles[@backingInt(ProfileId.turbo)];
    try std.testing.expectApproxEqAbs(@as(f32, 91.5), turbo.brew_temp_c, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), profileTargetPressure(turbo, 1_000), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 6.0), profileTargetPressure(turbo, 2_000), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 5.5), profileTargetPressure(turbo, 18_000), 0.01);
}

test "PressurePid tracks 9 bar, cuts during bloom pause, and guards NaN" {
    var pp = PressurePid{};
    const d_low = pp.step(9.0, 0.0, 0.05);
    try std.testing.expect(d_low >= 900);
    const d_pause = pp.step(0.0, 2.0, 0.05);
    try std.testing.expectEqual(@as(u16, 0), d_pause);
    try std.testing.expectEqual(@as(u16, 0), pp.step(std.math.nan(f32), 2.0, 0.05));
    try std.testing.expectEqual(@as(u16, 0), pp.step(9.0, std.math.nan(f32), 0.05));
}

test "estimateFlowMlPerS computes realistic extraction flow and returns 0 on blind basket or empty tank" {
    const q_extract = estimateFlowMlPerS(800, 8.5, true, false, false, false);
    try std.testing.expect(q_extract > 2.0 and q_extract < 3.5);
    // Blind basket / backflush or OPV-clamped 9.0 bar -> 0 flow.
    try std.testing.expectEqual(@as(f32, 0.0), estimateFlowMlPerS(1000, 9.0, true, false, false, true));
    try std.testing.expectEqual(@as(f32, 0.0), estimateFlowMlPerS(1000, 9.0, true, false, false, false));
    // Empty tank -> 0 flow.
    try std.testing.expectEqual(@as(f32, 0.0), estimateFlowMlPerS(1000, 0.2, true, true, false, false));
}

test "FlowPid and dual-loop min-select cap puck channeling in pressure mode and limit pressure in flow mode" {
    var pp = PressurePid{};
    var fp = FlowPid{};
    const ch = stepDualLoop(&pp, &fp, false, 9.0, 2.5, 4.0, 5.5, 0.05);
    try std.testing.expect(ch.pressure_duty >= 900);
    try std.testing.expect(ch.limited_by_cross_loop);
    try std.testing.expect(ch.pump_duty < 300);

    pp.reset();
    fp.reset();
    const fl = stepDualLoop(&pp, &fp, true, 2.0, 6.0, 8.5, 0.4, 0.05);
    try std.testing.expect(fl.flow_duty > 300);
    try std.testing.expect(fl.limited_by_cross_loop);
    try std.testing.expectEqual(@as(u16, 0), fl.pump_duty);
}
