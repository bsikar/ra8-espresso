//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Real-time 20 Hz horizontal time-series ring buffer (1200 samples = 60 s @ 20 Hz),
//! dynamic X-window (40s->60s) & weight Y-axis (>60g), numeric X/Y axis ticks,
//! dashed target pressure curve overlay, and bounded 20-shot history ring buffer.

const std = @import("std");
const fb = @import("framebuffer.zig");
const gfx = @import("glcdc_drw.zig");
const profiles = @import("profiles.zig");

pub const max_samples: usize = 1200; // 60 s @ 20 Hz (~14.4 KiB)
pub const max_history: usize = 20;

pub const ShotSample = struct {
    elapsed_ms: u32 = 0,
    pressure_bar_x100: u16 = 0,
    flow_ml_s_x100: u16 = 0,
    weight_g_x10: u16 = 0,
    temp_c_x10: u16 = 930,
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
};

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
        return .{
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
    }

    pub fn mapY(plot_rect: fb.Rect, value: i32, min_val: i32, max_val: i32) i32 {
        const clamped = @max(min_val, @min(max_val, value));
        const span: i64 = @max(1, @as(i64, max_val - min_val));
        const norm: i64 = @as(i64, clamped - min_val);
        const h: i64 = @as(i64, plot_rect.h -| 2);
        const from_bottom = @divTrunc(norm * h, span);
        return @as(i32, plot_rect.bottom() -| 1) - @as(i32, @intCast(from_bottom));
    }

    pub fn mapX(self: *const SeriesRing, plot_rect: fb.Rect, elapsed_ms: u32) i32 {
        const win: u32 = @max(1000, self.window_ms);
        const t = @min(elapsed_ms, win);
        const w: u64 = plot_rect.w -| 2;
        const dx: u32 = @intCast((@as(u64, t) * w) / win);
        return @as(i32, plot_rect.x + 1) + @as(i32, @intCast(dx));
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
        gfx.drawCard(mode, surf, outer_rect, .panel, .border, false, drw);
        if (outer_rect.w < 100 or outer_rect.h < 90) return;

        gfx.drawText(mode, surf, outer_rect.x + 14, outer_rect.y + 10, 2, .pressure_cyan, "bar");
        gfx.drawText(mode, surf, outer_rect.x + 86, outer_rect.y + 10, 2, .flow_emerald, "mL/s");
        gfx.drawText(mode, surf, outer_rect.x + 178, outer_rect.y + 10, 2, .weight_gold, "g");
        gfx.drawText(mode, surf, outer_rect.x + 220, outer_rect.y + 10, 2, .temp_coral, "Temp \x7FC");
        gfx.drawText(mode, surf, outer_rect.x + 340, outer_rect.y + 10, 2, .accent_crema, "--Target");

        const plot: fb.Rect = .{
            .x = outer_rect.x + 42,
            .y = outer_rect.y + 34,
            .w = outer_rect.w - 54,
            .h = outer_rect.h - 62,
        };
        gfx.fillRect(mode, surf, plot, .bg, drw);
        gfx.drawRectOutline(mode, surf, plot, 1, .grid_line, drw);

        const y_labels = [_][]const u8{ "12", "9", "6", "3", "0" };
        for (y_labels, 0..) |lbl, idx| {
            const gy = plot.y + @as(u16, @intCast((@as(u32, plot.h) * idx) / 4));
            if (idx > 0 and idx < 4) {
                gfx.fillRect(mode, surf, .{ .x = plot.x + 1, .y = gy, .w = plot.w - 2, .h = 1 }, .grid_line, drw);
            }
            const ly = gy -| 4;
            gfx.drawText(mode, surf, outer_rect.x + 10, ly, 1, .text_muted, lbl);
        }

        const win_s: u32 = self.window_ms / 1000;
        const steps: u32 = if (win_s <= 40) 4 else if (win_s <= 50) 5 else 6;
        var gx_idx: u32 = 0;
        while (gx_idx <= steps) : (gx_idx += 1) {
            const gx = plot.x + @as(u16, @intCast((@as(u32, plot.w) * gx_idx) / steps));
            if (gx_idx > 0 and gx_idx < steps) {
                gfx.fillRect(mode, surf, .{ .x = gx, .y = plot.y + 1, .w = 1, .h = plot.h - 2 }, .grid_line, drw);
            }
            var tbuf: [8]u8 = undefined;
            const sec_val = (win_s * gx_idx) / steps;
            const label = formatSeconds(&tbuf, sec_val);
            const lx = if (gx_idx == steps) gx -| 20 else gx -| 6;
            gfx.drawText(mode, surf, lx, plot.bottom() + 6, 1, .text_muted, label);
        }

        if (target_profile) |prof| {
            var t_ms: u32 = 0;
            const dt_step: u32 = 1_000;
            var prev_x = self.mapX(plot, 0);
            var prev_y = mapY(plot, @intCast(prof.evaluateAt(0).target_mbar / 10), 0, 1200);
            while (t_ms < self.window_ms) {
                t_ms += dt_step;
                const ev = prof.evaluateAt(t_ms);
                if (ev.phase == .done and t_ms > @as(u32, prof.target_time_s) * 1000) break;
                const nx = self.mapX(plot, t_ms);
                const ny = mapY(plot, @intCast(ev.target_mbar / 10), 0, 1200);
                gfx.drawDashedLine(mode, surf, prev_x, prev_y, nx, ny, 2, .accent_crema);
                prev_x = nx;
                prev_y = ny;
            }
        }

        if (self.len < 2) return;

        const weight_max = self.effectiveWeightMaxX10();
        const t_min = target_temp_c_x10 - 50;
        const t_max = target_temp_c_x10 + 50;

        var i: usize = 1;
        while (i < self.len) : (i += 1) {
            const a = self.get(i - 1);
            const b = self.get(i);
            const x0 = self.mapX(plot, a.elapsed_ms);
            const x1 = self.mapX(plot, b.elapsed_ms);

            gfx.drawLine(mode, surf, x0, mapY(plot, a.temp_c_x10, t_min, t_max), x1, mapY(plot, b.temp_c_x10, t_min, t_max), 2, .temp_coral);
            gfx.drawLine(mode, surf, x0, mapY(plot, a.weight_g_x10, 0, weight_max), x1, mapY(plot, b.weight_g_x10, 0, weight_max), 2, .weight_gold);
            gfx.drawLine(mode, surf, x0, mapY(plot, a.flow_ml_s_x100, 0, 800), x1, mapY(plot, b.flow_ml_s_x100, 0, 800), 2, .flow_emerald);
            gfx.drawLine(mode, surf, x0, mapY(plot, a.pressure_bar_x100, 0, 1200), x1, mapY(plot, b.pressure_bar_x100, 0, 1200), 3, .pressure_cyan);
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
