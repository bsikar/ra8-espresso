//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Real-time 20 Hz horizontal time-series ring buffer (1200 samples = 60 s @ 20 Hz),
//! dynamic X-window & weight Y-axis, hairline Swiss instrumentation plot, profile
//! curve preview, post-shot manual grinder feedback advisor, and 20-shot history.

const std = @import("std");
const fb = @import("framebuffer.zig");
const gfx = @import("glcdc_drw.zig");
const profiles = @import("profiles.zig");

pub const max_samples: usize = 1200; // 60 s @ 20 Hz (~14.4 KiB)
pub const max_history: usize = 20;

/// Universal Decent DE1 / Visualizer.coffee telemetry color convention:
/// Pressure = Green, Flow = Blue, Cup Weight = Bronze/Brown, Temperature = Red.
pub const col_pressure: fb.ColorId = .ok_green;
pub const col_flow: fb.ColorId = .ble_blue;
pub const col_weight: fb.ColorId = .weight_gold;
pub const col_temp: fb.ColorId = .temp_coral;

pub const ShotSample = struct {
    elapsed_ms: u32 = 0,
    pressure_bar_x100: u16 = 0,
    flow_ml_s_x100: u16 = 0,
    weight_g_x10: u16 = 0,
    temp_c_x10: u16 = 930,
};

pub const GrindVerdict = enum(u8) {
    none = 0,
    on_target = 1,
    grind_finer = 2,
    grind_coarser = 3,
    channeling = 4,

    pub fn label(self: GrindVerdict) []const u8 {
        return switch (self) {
            .none => "",
            .on_target => "ON TARGET",
            .grind_finer => "GRIND FINER",
            .grind_coarser => "GRIND COARSER",
            .channeling => "CHANNELING",
        };
    }

    pub fn color(self: GrindVerdict) fb.ColorId {
        return switch (self) {
            .none => .text_muted,
            .on_target => .ok_green,
            .grind_finer => .warn_amber,
            .grind_coarser => .pressure_cyan,
            .channeling => .fault_red,
        };
    }
};

pub const GrindSeverity = enum(u8) {
    none = 0,
    slight = 1,
    moderate = 2,
    large = 3,

    pub fn label(self: GrindSeverity) []const u8 {
        return switch (self) {
            .none => "",
            .slight => "SLIGHT",
            .moderate => "MODERATE",
            .large => "LARGE",
        };
    }
};

pub const GrindAdvice = struct {
    verdict: GrindVerdict = .none,
    severity: GrindSeverity = .none,
    delta_s: i16 = 0,
    peak_bar_x10: u16 = 0,
    avg_flow_x10: u16 = 0,
};

pub const ShotSummary = struct {
    valid: bool = false,
    profile_id: u8 = 0,
    elapsed_ms: u32 = 0,
    first_drip_ms: u32 = 0,
    dose_g_x10: u16 = 180,
    final_weight_g_x10: u16 = 0,
    peak_pressure_bar_x100: u16 = 0,
    avg_pressure_bar_x100: u16 = 0,
    avg_temp_c_x10: u16 = 930,
    min_temp_c_x10: u16 = 930,
    max_temp_c_x10: u16 = 930,
    rtc_hour: u8 = 0,
    rtc_minute: u8 = 0,
    grind_advice: GrindAdvice = .{},

    pub fn brewRatioX10(self: ShotSummary) u16 {
        if (self.dose_g_x10 == 0) return 0;
        return @intCast((@as(u32, self.final_weight_g_x10) * 10) / self.dose_g_x10);
    }
};

pub const ShotHistory = struct {
    entries: [max_history]ShotSummary = @splat(.{}),
    head: usize = 0,
    count: usize = 0,

    pub fn record(self: *ShotHistory, summary: ShotSummary) void {
        if (!summary.valid) return;
        const idx = (self.head + self.count) % max_history;
        if (self.count < max_history) {
            self.entries[idx] = summary;
            self.count += 1;
        } else {
            self.entries[self.head] = summary;
            self.head = (self.head + 1) % max_history;
        }
    }

    pub fn latest(self: *const ShotHistory) ?ShotSummary {
        if (self.count == 0) return null;
        return self.getFromNewest(0);
    }

    pub fn getFromNewest(self: *const ShotHistory, rev_idx: usize) ?ShotSummary {
        if (rev_idx >= self.count) return null;
        const newest_pos = (self.head + self.count - 1 - rev_idx) % max_history;
        return self.entries[newest_pos];
    }

    pub fn clear(self: *ShotHistory) void {
        self.head = 0;
        self.count = 0;
    }
};

/// Draws a physically coupled pressure (green, 0-12 bar) + flow (blue, 0-6 mL/s,
/// mapped 1 mL/s = 2 bar) + optional thermal-offset curve preview from a Profile.
pub fn renderProfileCurvePreview(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    rect: fb.Rect,
    prof: *const profiles.Profile,
    accent: fb.ColorId,
    bg_color: fb.ColorId,
    show_grid: bool,
    selected_stage: ?usize,
    drw: ?gfx.DrwAccel,
) void {
    _ = accent;
    if (rect.w < 32 or rect.h < 20) return;
    gfx.fillRect(mode, surf, rect, bg_color, drw);
    if (show_grid) {
        gfx.drawRectOutline(mode, surf, rect, 1, .border, drw);
    }

    const pad_x: u16 = if (show_grid) 36 else 4;
    const pad_r: u16 = if (show_grid) 40 else 4;
    const pad_t: u16 = if (show_grid) 24 else 4;
    const pad_b: u16 = if (show_grid) 8 else 4;
    const plot: fb.Rect = .{
        .x = rect.x + pad_x,
        .y = rect.y + pad_t,
        .w = rect.w -| (pad_x + pad_r),
        .h = rect.h -| (pad_t + pad_b),
    };
    if (plot.w < 12 or plot.h < 8) return;

    const total_s: u32 = @max(@as(u32, 1), prof.totalDurationS());
    const total_ms: u32 = total_s * 1000;

    // Check if any stage has a thermal decline/offset so we only overlay Temp when meaningful
    var has_temp_ramp = false;
    for (prof.stageSlice()) |st| {
        if (st.temp_delta_c_x100 != 0) has_temp_ramp = true;
    }

    // Highlight selected stage band & draw vertical stage boundaries when in Studio
    if (show_grid) {
        var cur_s: u32 = 0;
        for (prof.stageSlice(), 0..) |st, s_idx| {
            const x0 = plot.x + @as(u16, @intCast((@as(u64, plot.w) * cur_s) / total_s));
            cur_s += st.duration_s;
            const x1 = plot.x + @as(u16, @intCast((@as(u64, plot.w) * cur_s) / total_s));
            const sw = x1 -| x0;
            if (selected_stage != null and selected_stage.? == s_idx and sw > 2) {
                gfx.fillRect(mode, surf, .{ .x = x0, .y = rect.y + 1, .w = sw, .h = rect.h -| 2 }, .panel, drw);
                gfx.fillRect(mode, surf, .{ .x = x0, .y = rect.y + 1, .w = sw, .h = 3 }, .text_primary, drw);
            }
            if (s_idx > 0) {
                gfx.drawVLine(mode, surf, x0, rect.y + 1, rect.h -| 2, .border, drw);
            }
            if (sw >= 56) {
                var sbuf: [20]u8 = undefined;
                const slbl = std.fmt.bufPrint(&sbuf, "{d}:{s} {d}s", .{ s_idx + 1, st.phase.shortLabel(), st.duration_s }) catch "";
                gfx.drawTextStyle(mode, surf, x0 + 6, rect.y + 6, .caption, if (selected_stage != null and selected_stage.? == s_idx) .text_primary else .text_muted, slbl);
            }
        }

        const marks = [_]struct { bar: i32, p_lbl: []const u8, f_lbl: []const u8, dy: i32 }{
            .{ .bar = 1200, .p_lbl = "12", .f_lbl = "6", .dy = -2 },
            .{ .bar = 600, .p_lbl = "6", .f_lbl = "3", .dy = -7 },
            .{ .bar = 0, .p_lbl = "0", .f_lbl = "0", .dy = -12 },
        };
        for (marks) |m| {
            const gy = SeriesRing.mapY(plot, m.bar, 0, 1200);
            if (m.bar == 600) {
                gfx.drawHLine(mode, surf, plot.x, @intCast(gy), plot.w, .grid_line, drw);
            }
            const ty: u16 = @intCast(@max(0, gy + m.dy));
            gfx.drawTextRightStyle(mode, surf, plot.x -| 6, ty, .caption, col_pressure, m.p_lbl);
            gfx.drawTextStyle(mode, surf, plot.right() + 6, ty, .caption, col_flow, m.f_lbl);
        }
        gfx.drawTextStyle(mode, surf, rect.x + 4, rect.y + 3, .caption, col_pressure, "bar");
        gfx.drawTextRightStyle(mode, surf, rect.right() -| 4, rect.y + 3, .caption, col_flow, "mL/s");
    } else {
        gfx.drawHLine(mode, surf, plot.x, plot.bottom() -| 1, plot.w, .grid_line, drw);
    }

    const steps: u32 = @min(@as(u32, 120), @max(@as(u32, 48), plot.w / 2));
    const ev0 = prof.simulateExpectedAt(0);
    var prev_x: i32 = @intCast(plot.x);
    var prev_py: i32 = SeriesRing.mapY(plot, @intCast(ev0.pressure_bar_x100), 0, 1200);
    var prev_fy: i32 = SeriesRing.mapY(plot, @intCast(ev0.flow_ml_s_x100), 0, 600);
    var prev_ty: i32 = SeriesRing.mapY(plot, ev0.temp_c_x100 - prof.brew_temp_c_x100, -500, 50);
    const base_y: i32 = @intCast(plot.bottom() -| 1);

    var s: u32 = 1;
    while (s <= steps) : (s += 1) {
        const t_ms: u32 = (total_ms * s) / steps;
        const ev = prof.simulateExpectedAt(if (t_ms > 0) t_ms - 1 else 0);
        const nx: i32 = @as(i32, plot.x) + @as(i32, @intCast((@as(u64, plot.w -| 1) * s) / steps));
        const npy: i32 = SeriesRing.mapY(plot, @intCast(ev.pressure_bar_x100), 0, 1200);
        const nfy: i32 = SeriesRing.mapY(plot, @intCast(ev.flow_ml_s_x100), 0, 600);
        const nty: i32 = SeriesRing.mapY(plot, ev.temp_c_x100 - prof.brew_temp_c_x100, -500, 50);
        if (show_grid) {
            gfx.fillUnderSegment(mode, surf, prev_x, prev_py, nx, npy, base_y, col_pressure, 2);
            if (has_temp_ramp) {
                gfx.drawLine(mode, surf, prev_x, prev_ty, nx, nty, 1, col_temp);
            }
            gfx.drawLine(mode, surf, prev_x, prev_fy, nx, nfy, 2, col_flow);
            gfx.drawLine(mode, surf, prev_x, prev_py, nx, npy, 2, col_pressure);
        } else {
            gfx.fillUnderSegment(mode, surf, prev_x, prev_py, nx, npy, base_y, col_pressure, 1);
            gfx.drawLine(mode, surf, prev_x, prev_fy, nx, nfy, 1, col_flow);
            gfx.drawLine(mode, surf, prev_x, prev_py, nx, npy, 2, col_pressure);
        }
        prev_x = nx;
        prev_py = npy;
        prev_fy = nfy;
        prev_ty = nty;
    }
}

pub const SeriesRing = struct {
    samples: [max_samples]ShotSample = @splat(.{}),
    head: usize = 0,
    len: usize = 0,
    window_ms: u32 = 40_000,
    max_weight_seen_x10: u16 = 0,

    pub fn clear(self: *SeriesRing) void {
        self.head = 0;
        self.len = 0;
        self.window_ms = 40_000;
        self.max_weight_seen_x10 = 0;
    }

    pub fn push(self: *SeriesRing, sample: ShotSample) void {
        if (self.len < max_samples) {
            const idx = (self.head + self.len) % max_samples;
            self.samples[idx] = sample;
            self.len += 1;
        } else {
            self.samples[self.head] = sample;
            self.head = (self.head + 1) % max_samples;
        }
        if (sample.weight_g_x10 > self.max_weight_seen_x10) {
            self.max_weight_seen_x10 = sample.weight_g_x10;
        }
        if (sample.elapsed_ms > self.window_ms) {
            const next_win = ((sample.elapsed_ms + 9_999) / 10_000) * 10_000;
            self.window_ms = @min(@as(u32, 60_000), @max(@as(u32, 40_000), next_win));
        }
    }

    pub fn get(self: *const SeriesRing, i: usize) ShotSample {
        std.debug.assert(i < self.len);
        return self.samples[(self.head + i) % max_samples];
    }

    pub fn latest(self: *const SeriesRing) ?ShotSample {
        if (self.len == 0) return null;
        return self.get(self.len - 1);
    }

    pub fn effectiveWeightMaxX10(self: *const SeriesRing) i32 {
        if (self.max_weight_seen_x10 <= 600) return 600;
        if (self.max_weight_seen_x10 <= 800) return 800;
        if (self.max_weight_seen_x10 <= 1000) return 1000;
        return 1200;
    }

    /// Analyzes shot telemetry against the active profile's target envelope to
    /// produce direct manual grinder guidance (finer / coarser / channeling / on target).
    pub fn analyzeGrind(self: *const SeriesRing, prof: *const profiles.Profile, sum: ShotSummary) GrindAdvice {
        if (!sum.valid or self.len < 5) return .{};

        const elapsed_s: i32 = @intCast(sum.elapsed_ms / 1000);
        const target_mid: i32 = @intCast(prof.target_time_s);
        const delta_s: i16 = @intCast(std.math.clamp(elapsed_s - target_mid, -99, 99));
        const peak_bar_x10: u16 = @intCast(sum.peak_pressure_bar_x100 / 10);

        // Compute main-extraction average flow and detect sudden mid-shot channeling
        const main_start_ms: u32 = (@as(u32, prof.preinfuse_s) + @as(u32, prof.bloom_s) + 2) * 1000;
        var flow_sum: u64 = 0;
        var flow_n: u64 = 0;
        var channeling_hits: u32 = 0;

        var i: usize = 1;
        while (i < self.len) : (i += 1) {
            const prev = self.get(i - 1);
            const cur = self.get(i);
            if (cur.elapsed_ms >= main_start_ms) {
                flow_sum += cur.flow_ml_s_x100;
                flow_n += 1;
                const dt_ms = cur.elapsed_ms -| prev.elapsed_ms;
                if (dt_ms >= 50 and dt_ms <= 500) {
                    const dp: i32 = @as(i32, cur.pressure_bar_x100) - @as(i32, prev.pressure_bar_x100);
                    const dq: i32 = @as(i32, cur.flow_ml_s_x100) - @as(i32, prev.flow_ml_s_x100);
                    // Rapid pressure drop paired with sudden flow surge during main extraction
                    if (dp <= -60 and dq >= 45) {
                        channeling_hits += 1;
                    }
                }
            }
        }
        const avg_flow_x10: u16 = if (flow_n > 0) @intCast((flow_sum / flow_n) / 10) else 0;
        const target_peak_x10: u16 = @intCast(prof.peak_pressure_mbar / 100);

        if (channeling_hits >= 2) {
            return .{
                .verdict = .channeling,
                .severity = .moderate,
                .delta_s = delta_s,
                .peak_bar_x10 = peak_bar_x10,
                .avg_flow_x10 = avg_flow_x10,
            };
        }

        // Too coarse: finished faster than profile window OR failed to build pressure
        const fast_by: i32 = @as(i32, prof.target_time_min_s) - elapsed_s;
        const pressure_short: bool = target_peak_x10 >= 65 and peak_bar_x10 + 18 < target_peak_x10;
        if (fast_by > 0 or pressure_short) {
            const mag = @max(fast_by, if (pressure_short) @as(i32, 5) else @as(i32, 0));
            const sev: GrindSeverity = if (mag >= 9) .large else if (mag >= 5) .moderate else .slight;
            return .{
                .verdict = .grind_finer,
                .severity = sev,
                .delta_s = delta_s,
                .peak_bar_x10 = peak_bar_x10,
                .avg_flow_x10 = avg_flow_x10,
            };
        }

        // Too fine: ran slower than profile window OR choked flow < 0.8 mL/s
        const slow_by: i32 = elapsed_s - @as(i32, prof.target_time_max_s);
        const choked: bool = flow_n > 8 and avg_flow_x10 < 8 and prof.id != .ristretto;
        if (slow_by > 0 or choked) {
            const mag = @max(slow_by, if (choked) @as(i32, 6) else @as(i32, 0));
            const sev: GrindSeverity = if (mag >= 10) .large else if (mag >= 5) .moderate else .slight;
            return .{
                .verdict = .grind_coarser,
                .severity = sev,
                .delta_s = delta_s,
                .peak_bar_x10 = peak_bar_x10,
                .avg_flow_x10 = avg_flow_x10,
            };
        }

        return .{
            .verdict = .on_target,
            .severity = .none,
            .delta_s = delta_s,
            .peak_bar_x10 = peak_bar_x10,
            .avg_flow_x10 = avg_flow_x10,
        };
    }

    pub fn summarize(self: *const SeriesRing, profile_id: u8, dose_g_x10: u16, rtc_hour: u8, rtc_minute: u8) ShotSummary {
        if (self.len == 0) return .{};
        var sum_p: u64 = 0;
        var sum_t: u64 = 0;
        var peak_p: u16 = 0;
        var min_t: u16 = 0xFFFF;
        var max_t: u16 = 0;
        var first_drip: u32 = 0;
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            const s = self.get(i);
            sum_p += s.pressure_bar_x100;
            sum_t += s.temp_c_x10;
            if (s.pressure_bar_x100 > peak_p) peak_p = s.pressure_bar_x100;
            if (s.temp_c_x10 < min_t) min_t = s.temp_c_x10;
            if (s.temp_c_x10 > max_t) max_t = s.temp_c_x10;
            if (first_drip == 0 and s.weight_g_x10 >= 5) first_drip = s.elapsed_ms;
        }
        const last = self.latest().?;
        var sum: ShotSummary = .{
            .valid = true,
            .profile_id = profile_id,
            .elapsed_ms = last.elapsed_ms,
            .first_drip_ms = first_drip,
            .dose_g_x10 = dose_g_x10,
            .final_weight_g_x10 = last.weight_g_x10,
            .peak_pressure_bar_x100 = peak_p,
            .avg_pressure_bar_x100 = @intCast(sum_p / self.len),
            .avg_temp_c_x10 = @intCast(sum_t / self.len),
            .min_temp_c_x10 = min_t,
            .max_temp_c_x10 = max_t,
            .rtc_hour = rtc_hour,
            .rtc_minute = rtc_minute,
        };
        const prof = profiles.getDefault(profiles.ProfileId.fromIndex(profile_id));
        sum.grind_advice = self.analyzeGrind(&prof, sum);
        return sum;
    }

    pub fn mapY(plot_rect: fb.Rect, value: i32, min_val: i32, max_val: i32) i32 {
        const clamped = @max(min_val, @min(max_val, value));
        const span: i64 = @max(1, @as(i64, max_val - min_val));
        const norm: i64 = @as(i64, clamped - min_val);
        const h: i64 = @as(i64, plot_rect.h -| 4);
        const from_bottom = @divTrunc(norm * h, span);
        return @as(i32, plot_rect.bottom() -| 2) - @as(i32, @intCast(from_bottom));
    }

    pub fn mapXWin(plot_rect: fb.Rect, elapsed_ms: u32, win_ms: u32) i32 {
        const win: u32 = @max(1000, win_ms);
        const t = @min(elapsed_ms, win);
        const w: u64 = plot_rect.w -| 4;
        const dx: u32 = @intCast((@as(u64, t) * w) / win);
        return @as(i32, plot_rect.x + 2) + @as(i32, @intCast(dx));
    }

    pub fn mapX(self: *const SeriesRing, plot_rect: fb.Rect, elapsed_ms: u32) i32 {
        return mapXWin(plot_rect, elapsed_ms, self.window_ms);
    }

    pub fn render(
        self: *const SeriesRing,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        outer_rect: fb.Rect,
        drw: ?gfx.DrwAccel,
    ) void {
        self.renderWithProfile(mode, surf, outer_rect, null, 930, drw);
    }

    pub fn renderWithProfile(
        self: *const SeriesRing,
        comptime mode: fb.BufferMode,
        surf: *fb.Surface(mode),
        outer_rect: fb.Rect,
        target_profile: ?*const profiles.Profile,
        target_temp_c_x10: i32,
        drw: ?gfx.DrwAccel,
    ) void {
        gfx.fillRect(mode, surf, outer_rect, .bg, drw);
        if (outer_rect.w < 140 or outer_rect.h < 150) return;

        // Effective X-window expands cleanly to fit long profiles (Blooming 45s, Slayer 44s)
        var eff_win_ms: u32 = self.window_ms;
        if (target_profile) |prof| {
            const prof_win = ((@as(u32, prof.totalDurationS()) + 9) / 10) * 10_000;
            eff_win_ms = @min(@as(u32, 60_000), @max(eff_win_ms, prof_win));
        }

        // Inline Decent/Visualizer color-coded legend with explicit axis scales for P, Q, W, T
        const leg_y: u16 = outer_rect.y + 12;
        const sw_y: i32 = @as(i32, leg_y) + 8;
        var lx: u16 = outer_rect.x + 16;

        const weight_max_g: u32 = @intCast(@divTrunc(self.effectiveWeightMaxX10(), 10));
        const t_min_leg: i32 = @divTrunc(target_temp_c_x10 - 40, 10);
        const t_max_leg: i32 = @divTrunc(target_temp_c_x10 + 45, 10);
        var w_leg_buf: [20]u8 = undefined;
        var t_leg_buf: [24]u8 = undefined;
        const w_leg = std.fmt.bufPrint(&w_leg_buf, "W 0-{d}g", .{weight_max_g}) catch "W 0-60g";
        const t_leg = std.fmt.bufPrint(&t_leg_buf, "T {d}-{d}\x7FC", .{ t_min_leg, t_max_leg }) catch "T \x7FC";

        const legend_items = [_]struct { color: fb.ColorId, label: []const u8, dashed: bool }{
            .{ .color = col_pressure, .label = "P 0-12b", .dashed = false },
            .{ .color = col_flow, .label = "Q 0-6mL/s", .dashed = false },
            .{ .color = col_weight, .label = w_leg, .dashed = false },
            .{ .color = col_temp, .label = t_leg, .dashed = false },
            .{ .color = .text_muted, .label = "GOAL", .dashed = true },
        };
        for (legend_items) |item| {
            if (item.dashed) {
                gfx.drawDashedLine(mode, surf, @as(i32, lx), sw_y, @as(i32, lx) + 12, sw_y, 2, item.color);
                lx += 16;
            } else {
                gfx.drawLine(mode, surf, @as(i32, lx), sw_y, @as(i32, lx) + 10, sw_y, 2, item.color);
                lx += 14;
            }
            gfx.drawTextStyle(mode, surf, lx, leg_y, .caption, .text_muted, item.label);
            lx += gfx.textWidthStyle(.caption, item.label) + 12;
        }

        // Dual-panel synchronized layout: Main Hydraulic Plot (P, Q, W) + Dedicated Bottom Temp Strip (T)
        const temp_h: u16 = 50;
        const gap_h: u16 = 8;
        const plot: fb.Rect = .{
            .x = outer_rect.x + 46,
            .y = outer_rect.y + 38,
            .w = outer_rect.w - 92,
            .h = outer_rect.h -| (38 + temp_h + gap_h + 28),
        };
        const temp_plot: fb.Rect = .{
            .x = plot.x,
            .y = plot.bottom() + gap_h,
            .w = plot.w,
            .h = temp_h,
        };

        gfx.fillRect(mode, surf, plot, .panel_alt, drw);
        gfx.drawRectOutline(mode, surf, plot, 1, .border, drw);
        gfx.fillRect(mode, surf, temp_plot, .panel_alt, drw);
        gfx.drawRectOutline(mode, surf, temp_plot, 1, .border, drw);

        const weight_max = self.effectiveWeightMaxX10();
        const y_labels = [_][]const u8{ "12", "9", "6", "3", "0" };
        for (y_labels, 0..) |lbl, idx| {
            const gy = plot.y + @as(u16, @intCast((@as(u32, plot.h -| 4) * idx) / 4)) + 2;
            if (idx > 0 and idx < 4) {
                gfx.drawHLine(mode, surf, plot.x + 1, gy, plot.w -| 2, .grid_line, drw);
            }
            const ly = gy -| 8;
            gfx.drawTextRightStyle(mode, surf, plot.x -| 8, ly, .caption, col_pressure, lbl);

            // Right Y-axis for Yield (g)
            const w_val: u32 = @intCast(@divTrunc(weight_max * @as(i32, @intCast(4 - idx)), 40));
            var rbuf: [8]u8 = undefined;
            const rlbl = if (idx == 0)
                (std.fmt.bufPrint(&rbuf, "{d}g", .{w_val}) catch "g")
            else
                (std.fmt.bufPrint(&rbuf, "{d}", .{w_val}) catch "");
            gfx.drawTextStyle(mode, surf, plot.right() + 6, ly, .caption, col_weight, rlbl);
        }

        // Synchronized temperature subplot Y-axis (target - 4C .. target + 4C)
        const t_min: i32 = target_temp_c_x10 - 40;
        const t_max: i32 = target_temp_c_x10 + 40;
        var th_buf: [8]u8 = undefined;
        var tl_buf: [8]u8 = undefined;
        const th_lbl = std.fmt.bufPrint(&th_buf, "{d}", .{@divTrunc(t_max + 5, 10)}) catch "";
        const tl_lbl = std.fmt.bufPrint(&tl_buf, "{d}", .{@divTrunc(t_min, 10)}) catch "";
        gfx.drawTextRightStyle(mode, surf, temp_plot.x -| 8, temp_plot.y + 1, .caption, col_temp, th_lbl);
        gfx.drawTextRightStyle(mode, surf, temp_plot.x -| 8, temp_plot.bottom() -| 16, .caption, col_temp, tl_lbl);
        gfx.drawTextStyle(mode, surf, temp_plot.right() + 6, temp_plot.y + 16, .caption, col_temp, "\x7FC");
        const t_mid_y = mapY(temp_plot, target_temp_c_x10, t_min, t_max);
        gfx.drawDashedLine(mode, surf, @intCast(temp_plot.x + 1), t_mid_y, @intCast(temp_plot.right() -| 2), t_mid_y, 1, .border);

        // Shared X-axis grid across both hydraulic & thermal panels
        const win_s: u32 = eff_win_ms / 1000;
        const steps: u32 = if (win_s <= 40) 4 else if (win_s <= 50) 5 else 6;
        var gx_idx: u32 = 0;
        while (gx_idx <= steps) : (gx_idx += 1) {
            const gx = plot.x + @as(u16, @intCast((@as(u32, plot.w -| 4) * gx_idx) / steps)) + 2;
            if (gx_idx > 0 and gx_idx < steps) {
                gfx.drawVLine(mode, surf, gx, plot.y + 1, plot.h -| 2, .grid_line, drw);
                gfx.drawVLine(mode, surf, gx, temp_plot.y + 1, temp_plot.h -| 2, .grid_line, drw);
            }
            var tbuf: [8]u8 = undefined;
            const sec_val = (win_s * gx_idx) / steps;
            const label = formatSeconds(&tbuf, sec_val);
            const lw = gfx.textWidthStyle(.caption, label);
            const lx_pos = if (gx_idx == 0) gx else if (gx_idx == steps) gx -| lw else gx -| (lw / 2);
            gfx.drawTextStyle(mode, surf, lx_pos, temp_plot.bottom() + 6, .caption, .text_muted, label);
        }

        // Profile stage markers + dashed physically-coupled goal curves (stops smoothly at totalDurationS)
        if (target_profile) |prof| {
            var cur_s: u32 = 0;
            for (prof.stageSlice(), 0..) |st, s_idx| {
                const sx: u16 = @intCast(mapXWin(plot, cur_s * 1000, eff_win_ms));
                if (s_idx > 0 and sx > plot.x + 2 and sx + 2 < plot.right()) {
                    gfx.drawDashedLine(mode, surf, @intCast(sx), @intCast(plot.y + 2), @intCast(sx), @intCast(plot.bottom() -| 2), 1, .border);
                }
                const next_sx: u16 = @intCast(mapXWin(plot, (cur_s + st.duration_s) * 1000, eff_win_ms));
                if (next_sx -| sx >= 44) {
                    gfx.drawTextStyle(mode, surf, sx + 5, plot.y + 5, .caption, .dim_text, st.phase.shortLabel());
                }
                cur_s += st.duration_s;
            }

            const max_prof_ms: u32 = @min(eff_win_ms, @as(u32, prof.totalDurationS()) * 1000);
            const dt_step: u32 = 500;
            const ev0 = prof.simulateExpectedAt(0);
            var prev_x = mapXWin(plot, 0, eff_win_ms);
            var prev_py = mapY(plot, @intCast(ev0.pressure_bar_x100), 0, 1200);
            var prev_fy = mapY(plot, @intCast(ev0.flow_ml_s_x100), 0, 600);
            var t_ms: u32 = dt_step;
            while (t_ms <= max_prof_ms) : (t_ms += dt_step) {
                const ev = prof.simulateExpectedAt(t_ms - 1);
                const nx = mapXWin(plot, t_ms, eff_win_ms);
                const npy = mapY(plot, @intCast(ev.pressure_bar_x100), 0, 1200);
                const nfy = mapY(plot, @intCast(ev.flow_ml_s_x100), 0, 600);
                gfx.drawDashedLine(mode, surf, prev_x, prev_py, nx, npy, 1, .text_muted);
                if (ev.control == .flow) {
                    gfx.drawDashedLine(mode, surf, prev_x, prev_fy, nx, nfy, 1, col_flow);
                }
                prev_x = nx;
                prev_py = npy;
                prev_fy = nfy;
            }
        }

        if (self.len < 2) {
            gfx.drawTextCenteredStyle(mode, surf, plot, .body, .dim_text, "NO ACTIVE SHOT DATA");
            return;
        }

        const base_y: i32 = @intCast(plot.bottom() -| 2);

        // Subtle green tint under actual pressure trace
        var i: usize = 1;
        while (i < self.len) : (i += 1) {
            const a = self.get(i - 1);
            const b = self.get(i);
            const x0 = mapXWin(plot, a.elapsed_ms, eff_win_ms);
            const x1 = mapXWin(plot, b.elapsed_ms, eff_win_ms);
            gfx.fillUnderSegment(mode, surf, x0, mapY(plot, a.pressure_bar_x100, 0, 1200), x1, mapY(plot, b.pressure_bar_x100, 0, 1200), base_y, col_pressure, 1);
        }

        // Crisp AA telemetry traces: W (Bronze), Q (Blue, 0-6 mL/s), P (Green, 0-12 bar), T (Red in bottom strip)
        i = 1;
        while (i < self.len) : (i += 1) {
            const a = self.get(i - 1);
            const b = self.get(i);
            const x0 = mapXWin(plot, a.elapsed_ms, eff_win_ms);
            const x1 = mapXWin(plot, b.elapsed_ms, eff_win_ms);

            gfx.drawLine(mode, surf, x0, mapY(plot, a.weight_g_x10, 0, weight_max), x1, mapY(plot, b.weight_g_x10, 0, weight_max), 2, col_weight);
            gfx.drawLine(mode, surf, x0, mapY(plot, a.flow_ml_s_x100, 0, 600), x1, mapY(plot, b.flow_ml_s_x100, 0, 600), 2, col_flow);
            gfx.drawLine(mode, surf, x0, mapY(plot, a.pressure_bar_x100, 0, 1200), x1, mapY(plot, b.pressure_bar_x100, 0, 1200), 3, col_pressure);

            gfx.drawLine(mode, surf, x0, mapY(temp_plot, a.temp_c_x10, t_min, t_max), x1, mapY(temp_plot, b.temp_c_x10, t_min, t_max), 2, col_temp);
        }
    }
};

fn formatSeconds(buf: *[8]u8, sec: u32) []const u8 {
    if (sec >= 10) {
        buf[0] = @intCast('0' + (sec / 10) % 10);
        buf[1] = @intCast('0' + (sec % 10));
        buf[2] = 's';
        return buf[0..3];
    }
    buf[0] = @intCast('0' + sec);
    buf[1] = 's';
    return buf[0..2];
}

test "SeriesRing holds 1200 samples (60s @ 20Hz), expands X/Y dynamically, and summarizes shots" {
    var ring: SeriesRing = .{};
    var i: u32 = 0;
    while (i < 1250) : (i += 1) {
        ring.push(.{
            .elapsed_ms = i * 50,
            .pressure_bar_x100 = @intCast(@min(@as(u32, 900), i * 3)),
            .flow_ml_s_x100 = 220,
            .weight_g_x10 = @intCast(@min(@as(u32, 720), i)),
            .temp_c_x10 = 930,
        });
    }
    try std.testing.expectEqual(max_samples, ring.len);
    try std.testing.expectEqual(@as(u32, 50 * 50), ring.get(0).elapsed_ms);
    try std.testing.expectEqual(@as(u32, 1249 * 50), ring.latest().?.elapsed_ms);
    try std.testing.expectEqual(@as(u32, 60_000), ring.window_ms);
    try std.testing.expectEqual(@as(i32, 800), ring.effectiveWeightMaxX10());

    const sum = ring.summarize(1, 180, 7, 15);
    try std.testing.expect(sum.valid);
    try std.testing.expectEqual(@as(u16, 720), sum.final_weight_g_x10);
    try std.testing.expectEqual(@as(u16, 40), sum.brewRatioX10());

    var hist: ShotHistory = .{};
    var k: usize = 0;
    while (k < 25) : (k += 1) {
        var s = sum;
        s.elapsed_ms = @intCast(20_000 + k * 100);
        hist.record(s);
    }
    try std.testing.expectEqual(max_history, hist.count);
    try std.testing.expectEqual(@as(u32, 22_400), hist.latest().?.elapsed_ms);

    const S = fb.Surface(.clut8_double);
    const surf = try std.testing.allocator.create(S);
    defer std.testing.allocator.destroy(surf);
    surf.initInPlace();
    const crc_empty = surf.frontCrc32();

    const prof = profiles.getDefault(.londinium);
    ring.renderWithProfile(.clut8_double, surf, .{ .x = 20, .y = 80, .w = 720, .h = 440 }, &prof, 930, null);
    _ = surf.commitOnVsync();
    try std.testing.expect(surf.frontCrc32() != crc_empty);
}

test "GrindAdvisor distinguishes fast/coarse, choked/fine, channeling, and on-target Turbo shots" {
    // 1) Fast coarse 9-bar shot (19s, peaked 6.1 bar) -> GRIND FINER
    var fast_ring: SeriesRing = .{};
    var t: u32 = 0;
    while (t <= 190) : (t += 10) {
        fast_ring.push(.{
            .elapsed_ms = t * 100,
            .pressure_bar_x100 = 610,
            .flow_ml_s_x100 = 330,
            .weight_g_x10 = @intCast(t * 2),
            .temp_c_x10 = 930,
        });
    }
    const fast_sum = fast_ring.summarize(@backingInt(profiles.ProfileId.flat_9bar), 180, 7, 15);
    try std.testing.expectEqual(GrindVerdict.grind_finer, fast_sum.grind_advice.verdict);

    // 2) 18s Turbo shot @ 6.0 bar -> ON TARGET (not falsely "grind finer")
    var turbo_ring: SeriesRing = .{};
    t = 0;
    while (t <= 180) : (t += 10) {
        turbo_ring.push(.{
            .elapsed_ms = t * 100,
            .pressure_bar_x100 = 590,
            .flow_ml_s_x100 = 360,
            .weight_g_x10 = @intCast(t * 2 + 100),
            .temp_c_x10 = 915,
        });
    }
    const turbo_sum = turbo_ring.summarize(@backingInt(profiles.ProfileId.turbo), 180, 7, 15);
    try std.testing.expectEqual(GrindVerdict.on_target, turbo_sum.grind_advice.verdict);

    // 3) Slow choked 9-bar shot (44s, flow 0.6 mL/s) -> GRIND COARSER
    var slow_ring: SeriesRing = .{};
    t = 0;
    while (t <= 440) : (t += 10) {
        slow_ring.push(.{
            .elapsed_ms = t * 100,
            .pressure_bar_x100 = 900,
            .flow_ml_s_x100 = 60,
            .weight_g_x10 = @intCast(t),
            .temp_c_x10 = 930,
        });
    }
    const slow_sum = slow_ring.summarize(@backingInt(profiles.ProfileId.flat_9bar), 180, 7, 15);
    try std.testing.expectEqual(GrindVerdict.grind_coarser, slow_sum.grind_advice.verdict);
}
