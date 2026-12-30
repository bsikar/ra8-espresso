//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Freestanding 2D drawing primitives for the 1024x600 espresso dashboard:
//! rectangles, borders, progress bars, Bresenham thick/dashed polylines for live
//! shot curves, and an embedded 5x7 ASCII+degree bitmap font with 1x..8x intege
//! scaling. Accepts an optional hardware DRW (Dave2D) fill hook on RA8D2 silicon
//! while providing bit-exact software rasterization for host and emulator previews.

const std = @import("std");
const fb = @import("framebuffer.zig");
pub const font = @import("font.zig");
pub const GlcdcTiming = fb.GlcdcTiming;
pub const er_tft070_6_timing = fb.er_tft070_6_timing;

pub const DrwFillFn = *const fn (ctx: *anyopaque, rect: fb.Rect, color: fb.ColorId) void;

pub const DrwAccel = struct {
    ctx: *anyopaque,
    fillRect: DrwFillFn,
};

pub fn fillRect(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    rect: fb.Rect,
    color: fb.ColorId,
    drw: ?DrwAccel,
) void {
    const clamped = rect.clampToScreen();
    if (clamped.isEmpty()) return;
    if (drw) |accel| {
        accel.fillRect(accel.ctx, clamped, color);
        surf.dirty.mark(clamped);
        return;
    }
    surf.fillRectRaw(clamped, color);
}

pub fn drawRectOutline(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    rect: fb.Rect,
    thickness: u16,
    color: fb.ColorId,
    drw: ?DrwAccel,
) void {
    if (rect.isEmpty() or thickness == 0) return;
    const t = @min(thickness, @min(rect.w, rect.h));
    fillRect(mode, surf, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = t }, color, drw);
    fillRect(mode, surf, .{ .x = rect.x, .y = rect.bottom() - t, .w = rect.w, .h = t }, color, drw);
    fillRect(mode, surf, .{ .x = rect.x, .y = rect.y, .w = t, .h = rect.h }, color, drw);
    fillRect(mode, surf, .{ .x = rect.right() - t, .y = rect.y, .w = t, .h = rect.h }, color, drw);
}

pub fn drawCard(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    rect: fb.Rect,
    fill_color: fb.ColorId,
    border_color: fb.ColorId,
    focused: bool,
    drw: ?DrwAccel,
) void {
    fillRect(mode, surf, rect, fill_color, drw);
    drawRectOutline(
        mode,
        surf,
        rect,
        if (focused) 3 else 2,
        if (focused) .focus_ring else border_color,
        drw,
    );
}

pub fn drawProgressBar(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    rect: fb.Rect,
    pct: u8,
    fill_color: fb.ColorId,
    drw: ?DrwAccel,
) void {
    fillRect(mode, surf, rect, .panel_alt, drw);
    drawRectOutline(mode, surf, rect, 1, .border, drw);
    const clamped_pct: u32 = @min(pct, 100);
    if (rect.w > 4 and rect.h > 4 and clamped_pct > 0) {
        const inner_w: u16 = @intCast((@as(u32, rect.w - 4) * clamped_pct) / 100);
        if (inner_w > 0) {
            fillRect(mode, surf, .{
                .x = rect.x + 2,
                .y = rect.y + 2,
                .w = inner_w,
                .h = rect.h - 4,
            }, fill_color, drw);
        }
    }
}

pub fn drawLine(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    x0_in: i32,
    y0_in: i32,
    x1_in: i32,
    y1_in: i32,
    thickness: u16,
    color: fb.ColorId,
) void {
    drawLineStyled(mode, surf, x0_in, y0_in, x1_in, y1_in, thickness, color, false);
}

pub fn drawDashedLine(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    x0_in: i32,
    y0_in: i32,
    x1_in: i32,
    y1_in: i32,
    thickness: u16,
    color: fb.ColorId,
) void {
    drawLineStyled(mode, surf, x0_in, y0_in, x1_in, y1_in, thickness, color, true);
}

fn drawLineStyled(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    x0_in: i32,
    y0_in: i32,
    x1_in: i32,
    y1_in: i32,
    thickness: u16,
    color: fb.ColorId,
    dashed: bool,
) void {
    var x0 = x0_in;
    var y0 = y0_in;
    const dx: i32 = @intCast(@abs(x1_in - x0_in));
    const sx: i32 = if (x0_in < x1_in) 1 else -1;
    const dy: i32 = -@as(i32, @intCast(@abs(y1_in - y0_in)));
    const sy: i32 = if (y0_in < y1_in) 1 else -1;
    var err: i32 = dx + dy;
    const half: i32 = @intCast(thickness / 2);
    const span: i32 = @intCast(@max(@as(u16, 1), thickness));

    const min_x: i32 = @max(0, @min(x0_in, x1_in) - half);
    const min_y: i32 = @max(0, @min(y0_in, y1_in) - half);
    const max_x: i32 = @min(@as(i32, fb.width) - 1, @max(x0_in, x1_in) + span);
    const max_y: i32 = @min(@as(i32, fb.height) - 1, @max(y0_in, y1_in) + span);
    if (max_x >= min_x and max_y >= min_y) {
        surf.dirty.mark(.{
            .x = @intCast(min_x),
            .y = @intCast(min_y),
            .w = @intCast(max_x - min_x + 1),
            .h = @intCast(max_y - min_y + 1),
        });
    }

    var guard: u32 = 0;
    const max_steps: u32 = @intCast(@as(u32, fb.width) + @as(u32, fb.height) + 4);
    while (guard < max_steps) : (guard += 1) {
        if (!dashed or ((guard / 6) & 1) == 0) {
            var oy: i32 = 0;
            while (oy < span) : (oy += 1) {
                var ox: i32 = 0;
                while (ox < span) : (ox += 1) {
                    const px = x0 + ox - half;
                    const py = y0 + oy - half;
                    if (px >= 0 and px < fb.width and py >= 0 and py < fb.height) {
                        surf.putPixel(@intCast(px), @intCast(py), color);
                    }
                }
            }
        }
        if (x0 == x1_in and y0 == y1_in) break;
        const e2 = err * 2;
        if (e2 >= dy) {
            err += dy;
            x0 += sx;
        }
        if (e2 <= dx) {
            err += dx;
            y0 += sy;
        }
    }
}

pub fn drawText(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    x: u16,
    y: u16,
    scale: u8,
    color: fb.ColorId,
    text: []const u8,
) void {
    const s: u16 = @max(@as(u16, 1), @min(@as(u16, scale), 8));
    const adv: u16 = 6 * s;
    const total_w: u16 = @intCast(@min(@as(u32, fb.width), @as(u32, @intCast(text.len)) * adv));
    surf.dirty.mark(.{ .x = x, .y = y, .w = total_w, .h = 7 * s });

    var cx: u16 = x;
    for (text) |raw_ch| {
        if (cx >= fb.width) break;
        const glyph = font.glyph5x7(raw_ch);
        var row: u16 = 0;
        while (row < 7) : (row += 1) {
            const bits = glyph[row];
            var col: u16 = 0;
            while (col < 5) : (col += 1) {
                const shift: u3 = @intCast(4 - col);
                if (((bits >> shift) & 1) != 0) {
                    var sy: u16 = 0;
                    while (sy < s) : (sy += 1) {
                        var sx: u16 = 0;
                        while (sx < s) : (sx += 1) {
                            const px = cx +| (col * s + sx);
                            const py = y +| (row * s + sy);
                            if (px < fb.width and py < fb.height) {
                                surf.putPixel(px, py, color);
                            }
                        }
                    }
                }
            }
        }
        cx +|= adv;
    }
}

pub fn drawTextCentered(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    rect: fb.Rect,
    scale: u8,
    color: fb.ColorId,
    text: []const u8,
) void {
    const tw = font.textWidthPx(text.len, scale);
    const th = font.textHeightPx(scale);
    const tx = rect.x + (if (rect.w > tw) (rect.w - tw) / 2 else 0);
    const ty = rect.y + (if (rect.h > th) (rect.h - th) / 2 else 0);
    drawText(mode, surf, tx, ty, scale, color, text);
}

pub const textWidthPx = font.textWidthPx;

test "drawText renders scaled 6:30 AM numerals with degree symbol into framebuffer" {
    const S = fb.Surface(.clut8_double);
    const surf = try std.testing.allocator.create(S);
    defer std.testing.allocator.destroy(surf);
    surf.initInPlace();

    drawText(.clut8_double, surf, 40, 80, 6, .text_primary, "93.0\x7FC");
    _ = surf.commitOnVsync();

    var lit: usize = 0;
    const expected = fb.colorRgb888(.text_primary);
    var y: u16 = 80;
    while (y < 80 + 42) : (y += 1) {
        var x: u16 = 40;
        while (x < 40 + 216) : (x += 1) {
            const p = surf.getPixelRgb888(x, y, true);
            if (p.r == expected.r and p.g == expected.g and p.b == expected.b) lit += 1;
        }
    }
    try std.testing.expect(lit > 500);
}

test "drawLine plots diagonal trace and invokes optional DRW accel on fillRect" {
    const S = fb.Surface(.rgb565_single);
    const surf = try std.testing.allocator.create(S);
    defer std.testing.allocator.destroy(surf);
    surf.initInPlace();
    _ = surf.commitOnVsync();

    const AccelCtx = struct {
        calls: u32 = 0,
        fn fill(ctx: *anyopaque, _: fb.Rect, _: fb.ColorId) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
        }
    };
    var actx: AccelCtx = .{};
    fillRect(.rgb565_single, surf, .{ .x = 0, .y = 0, .w = 100, .h = 50 }, .panel, .{
        .ctx = &actx,
        .fillRect = AccelCtx.fill,
    });
    try std.testing.expectEqual(@as(u32, 1), actx.calls);

    drawLine(.rgb565_single, surf, 10, 100, 110, 200, 3, .pressure_cyan);
    const mid = surf.getPixelRgb888(60, 150, true);
    try std.testing.expectEqual(fb.colorRgb888(.pressure_cyan).r & 0xF8, mid.r);

    drawDashedLine(.rgb565_single, surf, 10, 220, 110, 220, 2, .accent_crema);
    const dash_start = surf.getPixelRgb888(12, 220, true);
    try std.testing.expectEqual(fb.colorRgb888(.accent_crema).r & 0xF8, dash_start.r);
}
