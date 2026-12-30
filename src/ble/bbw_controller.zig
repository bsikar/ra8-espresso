//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Predictive Brew-by-Weight (BBW) stop controller with unconditional null-safe
//! fallback when no scale is connected or disconnects mid-shot.
//!
//! Default no-scale behavior (`NoScaleMode.manual_only`) lets the barista stop
//! the shot manually on the physical brew switch (guarded by M33's 60 s safety cap)
//! rather than aborting a pull unexpectedly at 30 s. Opt-in `.timed_fallback` is
//! available for automated timed stops.
//!
//! Predictive stop law (RA8FW-2087):
//!   W_stop = W_target - clamp(flow_rate * hydraulic_lag_s + residual_drip_g, 0, max_lead_g)

const std = @import("std");
const adapter = @import("scale_adapter.zig");

/// Behavior when no BLE scale is connected or scale disconnects mid-shot.
pub const NoScaleMode = enum(u8) {
    /// Default: barista stops manually (no surprise 30 s auto-cutoff).
    manual_only = 0,
    /// Opt-in: automatically stop shot after `fallback_shot_time_ms`.
    timed_fallback = 1,
};

pub const BbwConfig = struct {
    target_weight_g: f32 = 36.0,
    /// Hydraulic + solenoid + BLE notification latency in seconds.
    hydraulic_lag_s: f32 = 0.45,
    /// Post-cutoff residual drip from portafilter spouts in grams (adaptively refined).
    residual_drip_g: f32 = 0.60,
    /// Minimum cup weight before predictive stop may arm (prevents early false trigger).
    min_weight_guard_g: f32 = 5.0,
    /// Minimum shot elapsed time before predictive stop may fire.
    min_shot_time_ms: u32 = 4_000,
    /// Upper clamp on predictive lead (grams) to bound noisy flow transients.
    max_prediction_lead_g: f32 = 6.0,
    /// Fallback mode when no scale is paired or scale disconnects mid-shot.
    no_scale_mode: NoScaleMode = .manual_only,
    /// Opt-in timed fallback duration (ms) when `no_scale_mode == .timed_fallback`.
    fallback_shot_time_ms: u32 = 30_000,
};

pub const StopReason = enum(u8) {
    none = 0,
    bbw_predictive_target = 1,
    fallback_timed = 2,
};

pub const BbwStepResult = struct {
    should_stop: bool = false,
    reason: StopReason = .none,
    fallback_active: bool = false,
    stop_threshold_g: f32 = 0.0,
    predicted_final_g: f32 = 0.0,
};

pub const BbwController = struct {
    cfg: BbwConfig = .{},
    shot_active: bool = false,
    shot_start_ms: u32 = 0,
    fallback_latched: bool = false,
    scale_seen_in_shot: bool = false,

    // Adaptive drip-offset tracking from most recent predictive BBW stop.
    last_stop_weight_g: f32 = 0.0,
    last_stop_flow_g_per_s: f32 = 0.0,
    has_last_bbw_stop: bool = false,

    pub fn init(cfg: BbwConfig) BbwController {
        return .{ .cfg = cfg };
    }

    /// Synchronize BBW target yield (in 0.1 g units) and optional timed fallback from the active profile.
    pub fn syncProfileTarget(self: *BbwController, target_yield_g_x10: u16, fallback_time_s: u16) void {
        const yield_g = @as(f32, @floatFromInt(target_yield_g_x10)) / 10.0;
        self.cfg.target_weight_g = std.math.clamp(yield_g, 10.0, 200.0);
        if (fallback_time_s > 0) {
            const clamped_s: u32 = std.math.clamp(@as(u32, fallback_time_s), 10, 60);
            self.cfg.fallback_shot_time_ms = clamped_s * 1_000;
        }
    }

    pub fn startShot(self: *BbwController, now_ms: u32, scale_connected: bool) void {
        self.shot_active = true;
        self.shot_start_ms = now_ms;
        self.scale_seen_in_shot = scale_connected;
        self.fallback_latched = !scale_connected;
        self.has_last_bbw_stop = false;
    }

    pub fn endShot(self: *BbwController) void {
        self.shot_active = false;
    }

    /// Refine `residual_drip_g` after a BBW stop using the settled cup weight (bounded EMA).
    pub fn updateDripOffset(self: *BbwController, actual_final_g: f32) f32 {
        if (!self.has_last_bbw_stop) return self.cfg.residual_drip_g;
        const observed_drip = actual_final_g - self.last_stop_weight_g - (self.last_stop_flow_g_per_s * self.cfg.hydraulic_lag_s);
        const clamped_obs = std.math.clamp(observed_drip, 0.1, 2.5);
        const alpha: f32 = 0.25;
        self.cfg.residual_drip_g = std.math.clamp(
            alpha * clamped_obs + (1.0 - alpha) * self.cfg.residual_drip_g,
            0.1,
            2.5,
        );
        self.has_last_bbw_stop = false;
        return self.cfg.residual_drip_g;
    }

    /// Compute predictive stop threshold W_stop = W_target - (flow_rate * lag + drip).
    pub fn computeStopThreshold(self: *const BbwController, flow_g_per_s: f32) f32 {
        const safe_flow = std.math.clamp(flow_g_per_s, 0.0, 12.0);
        const lead = std.math.clamp(
            safe_flow * self.cfg.hydraulic_lag_s + self.cfg.residual_drip_g,
            0.0,
            self.cfg.max_prediction_lead_g,
        );
        return @max(self.cfg.target_weight_g - lead, self.cfg.min_weight_guard_g);
    }

    /// Evaluate one shot tick. Passing `reading == null` unconditionally activates
    /// null-safe manual/timed fallback with zero panics or bogus weight triggers.
    pub fn step(self: *BbwController, now_ms: u32, reading: ?adapter.ScaleReading) BbwStepResult {
        if (!self.shot_active) return .{};
        const elapsed_ms = now_ms -% self.shot_start_ms;

        if (reading) |r| {
            // Once a shot falls back mid-shot due to power-off, keep fallback active cleanly
            // unless we were still connected; if scale is live, run predictive BBW.
            if (!self.fallback_latched) {
                self.scale_seen_in_shot = true;
                const stop_thresh = self.computeStopThreshold(r.flow_g_per_s);
                const lead = self.cfg.target_weight_g - stop_thresh;
                const predicted_final = r.weight_g + lead;

                if (elapsed_ms >= self.cfg.min_shot_time_ms and
                    r.weight_g >= self.cfg.min_weight_guard_g and
                    r.weight_g >= stop_thresh)
                {
                    self.shot_active = false;
                    self.last_stop_weight_g = r.weight_g;
                    self.last_stop_flow_g_per_s = std.math.clamp(r.flow_g_per_s, 0.0, 12.0);
                    self.has_last_bbw_stop = true;
                    return .{
                        .should_stop = true,
                        .reason = .bbw_predictive_target,
                        .fallback_active = false,
                        .stop_threshold_g = stop_thresh,
                        .predicted_final_g = predicted_final,
                    };
                }
                return .{
                    .should_stop = false,
                    .reason = .none,
                    .fallback_active = false,
                    .stop_threshold_g = stop_thresh,
                    .predicted_final_g = predicted_final,
                };
            }
        } else {
            // Scale absent or disconnected mid-shot -> unconditional fallback!
            self.fallback_latched = true;
        }

        if (self.cfg.no_scale_mode == .timed_fallback and elapsed_ms >= self.cfg.fallback_shot_time_ms) {
            self.shot_active = false;
            return .{
                .should_stop = true,
                .reason = .fallback_timed,
                .fallback_active = true,
            };
        }
        return .{
            .should_stop = false,
            .reason = .none,
            .fallback_active = true,
        };
    }
};

test "BbwController computes W_stop, defaults to manual-only without scale, supports timed fallback and adaptive drip" {
    var bbw = BbwController.init(.{
        .target_weight_g = 36.0,
        .hydraulic_lag_s = 0.5,
        .residual_drip_g = 0.5,
        .fallback_shot_time_ms = 28_000,
    });
    // At 2.0 g/s: lead = 2.0 * 0.5 + 0.5 = 1.5 g -> W_stop = 34.5 g.
    try std.testing.expectApproxEqAbs(@as(f32, 34.5), bbw.computeStopThreshold(2.0), 0.01);

    // Default manual-only no-scale mode: never surprises barista with a 28 s cutoff.
    bbw.startShot(1_000, false);
    const late = bbw.step(40_000, null);
    try std.testing.expect(!late.should_stop);
    try std.testing.expect(late.fallback_active);
    bbw.endShot();

    // Opt-in timed fallback stops cleanly at 28 s.
    bbw.cfg.no_scale_mode = .timed_fallback;
    bbw.startShot(1_000, false);
    const mid = bbw.step(15_000, null);
    try std.testing.expect(!mid.should_stop);
    try std.testing.expect(mid.fallback_active);

    const end = bbw.step(29_000, null);
    try std.testing.expect(end.should_stop);
    try std.testing.expectEqual(StopReason.fallback_timed, end.reason);
    try std.testing.expect(end.fallback_active);

    // Profile target sync & adaptive drip offset learning.
    bbw.syncProfileTarget(420, 35);
    try std.testing.expectApproxEqAbs(@as(f32, 42.0), bbw.cfg.target_weight_g, 0.01);
    try std.testing.expectEqual(@as(u32, 35_000), bbw.cfg.fallback_shot_time_ms);

    bbw.startShot(100_000, true);
    const stop_res = bbw.step(110_000, .{
        .weight_g = 40.6,
        .flow_g_per_s = 2.0,
        .timestamp_ms = 110_000,
    });
    try std.testing.expect(stop_res.should_stop);
    // Suppose actual settled weight was 43.1 g -> observed drip = 43.1 - 40.6 - 1.0 = 1.5 g.
    const updated_drip = bbw.updateDripOffset(43.1);
    try std.testing.expect(updated_drip > 0.70 and updated_drip < 0.85);
}
