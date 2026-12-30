//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Crisp anti-aliased vector iconography for the 1024x600 espresso dashboard.
//! Zero bitmap assets, zero heap allocations.

const std = @import("std");
const fb = @import("framebuffer.zig");
const gfx = @import("glcdc_drw.zig");

pub const IconKind = enum(u8) {
    home,
    chart,
    settings,
    wifi,
    scale,
    power,
    refresh,
    edit,
    stop,
    check,
    warning,
    clock,
    steam,
    droplet,
    chevron_left,
    chevron_right,
};

pub fn drawIcon(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    cx: i32,
    cy: i32,
    kind: IconKind,
    color: fb.ColorId,
) void {
    switch (kind) {
        .home => {
            // Roof
            gfx.drawLine(mode, surf, cx - 9, cy - 1, cx, cy - 9, 2, color);
            gfx.drawLine(mode, surf, cx, cy - 9, cx + 9, cy - 1, 2, color);
            // Walls & floor
            gfx.drawLine(mode, surf, cx - 6, cy - 2, cx - 6, cy + 8, 2, color);
            gfx.drawLine(mode, surf, cx + 6, cy - 2, cx + 6, cy + 8, 2, color);
            gfx.drawLine(mode, surf, cx - 6, cy + 8, cx + 6, cy + 8, 2, color);
            // Door notch
            gfx.drawLine(mode, surf, cx - 2, cy + 8, cx - 2, cy + 3, 2, color);
            gfx.drawLine(mode, surf, cx + 2, cy + 8, cx + 2, cy + 3, 2, color);
            gfx.drawLine(mode, surf, cx - 2, cy + 3, cx + 2, cy + 3, 2, color);
        },
        .chart => {
            // Axes
            gfx.drawLine(mode, surf, cx - 8, cy - 8, cx - 8, cy + 8, 2, color);
            gfx.drawLine(mode, surf, cx - 8, cy + 8, cx + 9, cy + 8, 2, color);
            // Espresso extraction curve silhouette
            gfx.drawLine(mode, surf, cx - 6, cy + 5, cx - 2, cy - 4, 2, color);
            gfx.drawLine(mode, surf, cx - 2, cy - 4, cx + 3, cy - 2, 2, color);
            gfx.drawLine(mode, surf, cx + 3, cy - 2, cx + 8, cy + 2, 2, color);
        },
        .settings => {
            // Three clean horizontal sliders
            gfx.drawLine(mode, surf, cx - 8, cy - 6, cx + 8, cy - 6, 2, color);
            gfx.fillCircleAA(mode, surf, cx - 3, cy - 6, 3, color);
            gfx.drawLine(mode, surf, cx - 8, cy, cx + 8, cy, 2, color);
            gfx.fillCircleAA(mode, surf, cx + 3, cy, 3, color);
            gfx.drawLine(mode, surf, cx - 8, cy + 6, cx + 8, cy + 6, 2, color);
            gfx.fillCircleAA(mode, surf, cx - 2, cy + 6, 3, color);
        },
        .wifi => {
            gfx.fillCircleAA(mode, surf, cx, cy + 6, 2, color);
            gfx.drawLine(mode, surf, cx - 4, cy + 2, cx, cy, 2, color);
            gfx.drawLine(mode, surf, cx, cy, cx + 4, cy + 2, 2, color);
            gfx.drawLine(mode, surf, cx - 7, cy - 2, cx - 3, cy - 5, 2, color);
            gfx.drawLine(mode, surf, cx - 3, cy - 5, cx + 3, cy - 5, 2, color);
            gfx.drawLine(mode, surf, cx + 3, cy - 5, cx + 7, cy - 2, 2, color);
        },
        .scale => {
            // Minimalist coffee scale platform + readout dot
            gfx.strokeRoundedRect(mode, surf, .{
                .x = @intCast(@max(0, cx - 9)),
                .y = @intCast(@max(0, cy - 6)),
                .w = 18,
                .h = 14,
            }, 3, 2, color, null);
            gfx.drawLine(mode, surf, cx - 6, cy - 9, cx + 6, cy - 9, 2, color);
            gfx.drawLine(mode, surf, cx - 4, cy + 2, cx + 4, cy + 2, 2, color);
        },
        .power => {
            // Open-top power ring (break top gap cleanly) + vertical stem
            drawOpenArc(mode, surf, cx, cy + 1, 7, 2, -60, 240, color);
            gfx.drawLine(mode, surf, cx, cy - 8, cx, cy, 2, color);
        },
        .refresh => {
            // Open 280-degree circular arrow + crisp arrowhead
            drawOpenArc(mode, surf, cx, cy, 7, 2, 25, 315, color);
            gfx.drawLine(mode, surf, cx + 3, cy - 8, cx + 7, cy - 4, 2, color);
            gfx.drawLine(mode, surf, cx + 7, cy - 4, cx + 2, cy - 3, 2, color);
        },
        .edit => {
            // Diagonal stylus + baseline
            gfx.drawLine(mode, surf, cx - 6, cy + 5, cx + 5, cy - 6, 2, color);
            gfx.drawLine(mode, surf, cx + 2, cy - 7, cx + 7, cy - 2, 2, color);
            gfx.drawLine(mode, surf, cx - 7, cy + 7, cx - 3, cy + 6, 2, color);
            gfx.drawLine(mode, surf, cx - 8, cy + 9, cx + 8, cy + 9, 1, color);
        },
        .stop => {
            gfx.fillRoundedRect(mode, surf, .{
                .x = @intCast(@max(0, cx - 6)),
                .y = @intCast(@max(0, cy - 6)),
                .w = 13,
                .h = 13,
            }, 3, color, null);
        },
        .check => {
            gfx.drawLine(mode, surf, cx - 7, cy + 1, cx - 2, cy + 6, 2, color);
            gfx.drawLine(mode, surf, cx - 2, cy + 6, cx + 8, cy - 5, 2, color);
        },
        .warning => {
            gfx.drawLine(mode, surf, cx, cy - 9, cx - 9, cy + 7, 2, color);
            gfx.drawLine(mode, surf, cx, cy - 9, cx + 9, cy + 7, 2, color);
            gfx.drawLine(mode, surf, cx - 9, cy + 7, cx + 9, cy + 7, 2, color);
            gfx.drawLine(mode, surf, cx, cy - 3, cx, cy + 2, 2, color);
            gfx.fillCircleAA(mode, surf, cx, cy + 5, 1, color);
        },
        .clock => {
            gfx.strokeCircleAA(mode, surf, cx, cy, 8, 2, color);
            gfx.drawLine(mode, surf, cx, cy, cx, cy - 4, 2, color);
            gfx.drawLine(mode, surf, cx, cy, cx + 4, cy + 2, 2, color);
        },
        .steam => {
            gfx.drawLine(mode, surf, cx - 5, cy + 6, cx - 3, cy, 2, color);
            gfx.drawLine(mode, surf, cx - 3, cy, cx - 5, cy - 6, 2, color);
            gfx.drawLine(mode, surf, cx, cy + 6, cx + 2, cy, 2, color);
            gfx.drawLine(mode, surf, cx + 2, cy, cx, cy - 6, 2, color);
            gfx.drawLine(mode, surf, cx + 5, cy + 6, cx + 7, cy, 2, color);
            gfx.drawLine(mode, surf, cx + 7, cy, cx + 5, cy - 6, 2, color);
        },
        .droplet => {
            // Clean teardrop: V apex + open bottom semicircular arc
            gfx.drawLine(mode, surf, cx, cy - 8, cx - 5, cy + 1, 2, color);
            gfx.drawLine(mode, surf, cx, cy - 8, cx + 5, cy + 1, 2, color);
            drawOpenArc(mode, surf, cx, cy + 2, 5, 2, 0, 180, color);
        },
        .chevron_left => {
            gfx.drawLine(mode, surf, cx + 3, cy - 6, cx - 4, cy, 2, color);
            gfx.drawLine(mode, surf, cx - 4, cy, cx + 3, cy + 6, 2, color);
        },
        .chevron_right => {
            gfx.drawLine(mode, surf, cx - 3, cy - 6, cx + 4, cy, 2, color);
            gfx.drawLine(mode, surf, cx + 4, cy, cx - 3, cy + 6, 2, color);
        },
    }
}

fn drawOpenArc(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    cx: i32,
    cy: i32,
    r: u16,
    thickness: u16,
    start_deg: i32,
    end_deg: i32,
    color: fb.ColorId,
) void {
    const steps: i32 = 16;
    const rf: f32 = @floatFromInt(r);
    const s_rad: f32 = @as(f32, @floatFromInt(start_deg)) * (std.math.pi / 180.0);
    const e_rad: f32 = @as(f32, @floatFromInt(end_deg)) * (std.math.pi / 180.0);
    var prev_x: i32 = cx + @as(i32, @intFromFloat(@round(@cos(s_rad) * rf)));
    var prev_y: i32 = cy + @as(i32, @intFromFloat(@round(@sin(s_rad) * rf)));
    var i: i32 = 1;
    while (i <= steps) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
        const ang = s_rad + (e_rad - s_rad) * t;
        const nx: i32 = cx + @as(i32, @intFromFloat(@round(@cos(ang) * rf)));
        const ny: i32 = cy + @as(i32, @intFromFloat(@round(@sin(ang) * rf)));
        gfx.drawLine(mode, surf, prev_x, prev_y, nx, ny, thickness, color);
        prev_x = nx;
        prev_y = ny;
    }
}

test "all vector icons rasterize non-empty pixels cleanly" {
    const S = fb.Surface(.rgb565_single);
    const surf = try std.testing.allocator.create(S);
    defer std.testing.allocator.destroy(surf);
    surf.initInPlace();
    _ = surf.commitOnVsync();

    for (std.enums.values(IconKind), 0..) |kind, i| {
        const x: i32 = 40 + @as(i32, @intCast(i)) * 40;
        drawIcon(.rgb565_single, surf, x, 60, kind, .accent_crema);
    }
    try std.testing.expect(surf.commitOnVsync() > 0);
}
