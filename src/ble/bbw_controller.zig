//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Predictive Brew-by-Weight (BBW) stop controller with unconditional null-safe
//! fallback to manual/timed stop whenever no scale is connected or disconnects mid-shot.
//!
//! Predictive stop law (RA8FW-2087):
//!   W_stop = W_target - clamp(flow_rate * hydraulic_lag_s + residual_drip_g, 0, max_lead_g)

const std = @import("std");
const adapter = @import("scale_adapter.zig");

pub const BbwConfig = struct {
    target_weight_g: f32 = 36.0,
    /// Hydraulic + solenoid + BLE notification latency in seconds.
    hydraulic_lag_s: f32 = 0.45,
    /// Post-cutoff residual drip from portafilter spouts in grams.
    residual_drip_g: f32 = 0.60,
    /// Minimum cup weight before predictive stop may arm (prevents early false trigger).
    min_weight_guard_g: f32 = 5.0,
    /// Minimum shot elapsed time before predictive stop may fire.
    min_shot_time_ms: u32 = 4_000,
    /// Upper clamp on predictive lead (grams) to bound noisy flow transients.
    max_prediction_lead_g: f32 = 6.0,
    /// Unconditional timed fallback duration (ms) when no scale is connected or lost mid-shot.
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

    pub fn init(cfg: BbwConfig) BbwController {
        return .{ .cfg = cfg };
    }

    pub fn startShot(self: *BbwController, now_ms: u32, scale_connected: bool) void {
        self.shot_active = true;
        self.shot_start_ms = now_ms;
        self.scale_seen_in_shot = scale_connected;
        self.fallback_latched = !scale_connected;
    }

    pub fn endShot(self: *BbwController) void {
        self.shot_active = false;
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
    /// null-safe timed/manual fallback with zero panics or bogus weight triggers.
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

        if (elapsed_ms >= self.cfg.fallback_shot_time_ms) {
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

test "BbwController computes W_stop = W_target - (flow * lag + drip) and falls back safely without scale" {
    var bbw = BbwController.init(.{
        .target_weight_g = 36.0,
        .hydraulic_lag_s = 0.5,
        .residual_drip_g = 0.5,
        .fallback_shot_time_ms = 28_000,
    });
    // At 2.0 g/s: lead = 2.0 * 0.5 + 0.5 = 1.5 g -> W_stop = 34.5 g.
    try std.testing.expectApproxEqAbs(@as(f32, 34.5), bbw.computeStopThreshold(2.0), 0.01);

    // No-scale fallback: never triggers bogus weight stop, stops cleanly at 28 s.
    bbw.startShot(1_000, false);
    const mid = bbw.step(15_000, null);
    try std.testing.expect(!mid.should_stop);
    try std.testing.expect(mid.fallback_active);

    const end = bbw.step(29_000, null);
    try std.testing.expect(end.should_stop);
    try std.testing.expectEqual(StopReason.fallback_timed, end.reason);
    try std.testing.expect(end.fallback_active);
}
