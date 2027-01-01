//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Freestanding 2D anti-aliased drawing primitives for the 1024x600 espresso
//! dashboard: rounded cards, pills, circles, shaded curve area fills, smooth AA
//! solid/dashed polylines, and pre-rasterized 4-bit RA8UISans proportional
//! typography (with legacy 5x7 bitmap fallback preserved for compatibility).

const std = @import("std");
const fb = @import("framebuffer.zig");
pub const font = @import("font.zig");
pub const aa_font = @import("aa_font.zig");
pub const TextStyle = aa_font.TextStyle;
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

pub fn drawHLine(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    x: u16,
    y: u16,
    w: u16,
    color: fb.ColorId,
    drw: ?DrwAccel,
) void {
    fillRect(mode, surf, .{ .x = x, .y = y, .w = w, .h = 1 }, color, drw);
}

pub fn drawVLine(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    x: u16,
    y: u16,
    h: u16,
    color: fb.ColorId,
    drw: ?DrwAccel,
) void {
    fillRect(mode, surf, .{ .x = x, .y = y, .w = 1, .h = h }, color, drw);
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

fn subpixelCircleCoverage(dx_px: i32, dy_px: i32, r_inner8: i32, r_outer8: i32) u4 {
    const outer_sq: i64 = @as(i64, r_outer8) * @as(i64, r_outer8);
    const inner_sq: i64 = if (r_inner8 > 0) @as(i64, r_inner8) * @as(i64, r_inner8) else -1;
    const bx: i32 = dx_px * 8;
    const by: i32 = dy_px * 8;
    var hits: u8 = 0;
    const offs = [4]i32{ 1, 3, 5, 7 };
    for (offs) |oy| {
        const sy: i64 = by + oy;
        const sy2 = sy * sy;
        for (offs) |ox| {
            const sx: i64 = bx + ox;
            const d2 = sx * sx + sy2;
            if (d2 <= outer_sq and (inner_sq < 0 or d2 >= inner_sq)) {
                hits += 1;
            }
        }
    }
    if (hits >= 15) return 15;
    return @intCast(hits);
}

pub fn fillRoundedRect(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    raw_rect: fb.Rect,
    raw_radius: u16,
    color: fb.ColorId,
    drw: ?DrwAccel,
) void {
    const rect = raw_rect.clampToScreen();
    if (rect.isEmpty()) return;
    const r = @min(raw_radius, @min(rect.w / 2, rect.h / 2));
    if (r == 0) {
        fillRect(mode, surf, rect, color, drw);
        return;
    }

    surf.dirty.mark(rect);
    // Center vertical band + top/bottom horizontal bands via fast fillRect.
    if (rect.h > 2 * r) {
        fillRect(mode, surf, .{ .x = rect.x, .y = rect.y + r, .w = rect.w, .h = rect.h - 2 * r }, color, drw);
    }
    if (rect.w > 2 * r) {
        fillRect(mode, surf, .{ .x = rect.x + r, .y = rect.y, .w = rect.w - 2 * r, .h = r }, color, drw);
        fillRect(mode, surf, .{ .x = rect.x + r, .y = rect.bottom() - r, .w = rect.w - 2 * r, .h = r }, color, drw);
    }

    const r8: i32 = @as(i32, r) * 8;
    const ri: i32 = @intCast(r);
    var ly: i32 = 0;
    while (ly < ri) : (ly += 1) {
        var lx: i32 = 0;
        while (lx < ri) : (lx += 1) {
            const cov = subpixelCircleCoverage(ri - 1 - lx, ri - 1 - ly, 0, r8);
            if (cov == 0) continue;
            const ux: u16 = @intCast(lx);
            const uy: u16 = @intCast(ly);
            surf.blendPixel(rect.x + ux, rect.y + uy, color, cov);
            surf.blendPixel(rect.right() - 1 - ux, rect.y + uy, color, cov);
            surf.blendPixel(rect.x + ux, rect.bottom() - 1 - uy, color, cov);
            surf.blendPixel(rect.right() - 1 - ux, rect.bottom() - 1 - uy, color, cov);
        }
    }
}

pub fn strokeRoundedRect(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    raw_rect: fb.Rect,
    raw_radius: u16,
    thickness: u16,
    color: fb.ColorId,
    drw: ?DrwAccel,
) void {
    const rect = raw_rect.clampToScreen();
    if (rect.isEmpty() or thickness == 0) return;
    const r = @min(raw_radius, @min(rect.w / 2, rect.h / 2));
    if (r == 0) {
        drawRectOutline(mode, surf, rect, thickness, color, drw);
        return;
    }

    const t = @min(thickness, r);
    surf.dirty.mark(rect);
    if (rect.w > 2 * r) {
        fillRect(mode, surf, .{ .x = rect.x + r, .y = rect.y, .w = rect.w - 2 * r, .h = t }, color, drw);
        fillRect(mode, surf, .{ .x = rect.x + r, .y = rect.bottom() - t, .w = rect.w - 2 * r, .h = t }, color, drw);
    }
    if (rect.h > 2 * r) {
        fillRect(mode, surf, .{ .x = rect.x, .y = rect.y + r, .w = t, .h = rect.h - 2 * r }, color, drw);
        fillRect(mode, surf, .{ .x = rect.right() - t, .y = rect.y + r, .w = t, .h = rect.h - 2 * r }, color, drw);
    }

    const r_outer8: i32 = @as(i32, r) * 8;
    const r_inner8: i32 = @as(i32, r - t) * 8;
    const ri: i32 = @intCast(r);
    var ly: i32 = 0;
    while (ly < ri) : (ly += 1) {
        var lx: i32 = 0;
        while (lx < ri) : (lx += 1) {
            const cov = subpixelCircleCoverage(ri - 1 - lx, ri - 1 - ly, r_inner8, r_outer8);
            if (cov == 0) continue;
            const ux: u16 = @intCast(lx);
            const uy: u16 = @intCast(ly);
            surf.blendPixel(rect.x + ux, rect.y + uy, color, cov);
            surf.blendPixel(rect.right() - 1 - ux, rect.y + uy, color, cov);
            surf.blendPixel(rect.x + ux, rect.bottom() - 1 - uy, color, cov);
            surf.blendPixel(rect.right() - 1 - ux, rect.bottom() - 1 - uy, color, cov);
        }
    }
}

pub fn drawRoundedCard(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    rect: fb.Rect,
    radius: u16,
    fill_color: fb.ColorId,
    border_color: fb.ColorId,
    focused: bool,
    drw: ?DrwAccel,
) void {
    fillRoundedRect(mode, surf, rect, radius, fill_color, drw);
    strokeRoundedRect(
        mode,
        surf,
        rect,
        radius,
        if (focused) 2 else 1,
        if (focused) .focus_ring else border_color,
        drw,
    );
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
    drawRoundedCard(mode, surf, rect, 12, fill_color, border_color, focused, drw);
}

pub fn drawPill(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    rect: fb.Rect,
    fill_color: fb.ColorId,
    border_color: ?fb.ColorId,
    style: TextStyle,
    text_color: fb.ColorId,
    text: []const u8,
    drw: ?DrwAccel,
) void {
    const r: u16 = @min(rect.h / 2, 24);
    fillRoundedRect(mode, surf, rect, r, fill_color, drw);
    if (border_color) |bc| {
        strokeRoundedRect(mode, surf, rect, r, 1, bc, drw);
    }
    drawTextCenteredStyle(mode, surf, rect, style, text_color, text);
}

pub fn fillCircleAA(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    cx: i32,
    cy: i32,
    radius: u16,
    color: fb.ColorId,
) void {
    if (radius == 0) return;
    const ri: i32 = @intCast(radius);
    const r8: i32 = ri * 8;
    const min_x: i32 = @max(0, cx - ri - 1);
    const min_y: i32 = @max(0, cy - ri - 1);
    const max_x: i32 = @min(@as(i32, fb.width) - 1, cx + ri + 1);
    const max_y: i32 = @min(@as(i32, fb.height) - 1, cy + ri + 1);
    if (max_x < min_x or max_y < min_y) return;
    surf.dirty.mark(.{
        .x = @intCast(min_x),
        .y = @intCast(min_y),
        .w = @intCast(max_x - min_x + 1),
        .h = @intCast(max_y - min_y + 1),
    });

    var py: i32 = min_y;
    while (py <= max_y) : (py += 1) {
        var px: i32 = min_x;
        while (px <= max_x) : (px += 1) {
            const cov = subpixelCircleCoverage(px - cx, py - cy, 0, r8);
            if (cov > 0) {
                surf.blendPixel(@intCast(px), @intCast(py), color, cov);
            }
        }
    }
}

pub fn strokeCircleAA(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    cx: i32,
    cy: i32,
    radius: u16,
    thickness: u16,
    color: fb.ColorId,
) void {
    if (radius == 0 or thickness == 0) return;
    const ri: i32 = @intCast(radius);
    const t: i32 = @intCast(@min(thickness, radius));
    const r_outer8: i32 = ri * 8;
    const r_inner8: i32 = (ri - t) * 8;
    const min_x: i32 = @max(0, cx - ri - 1);
    const min_y: i32 = @max(0, cy - ri - 1);
    const max_x: i32 = @min(@as(i32, fb.width) - 1, cx + ri + 1);
    const max_y: i32 = @min(@as(i32, fb.height) - 1, cy + ri + 1);
    if (max_x < min_x or max_y < min_y) return;
    surf.dirty.mark(.{
        .x = @intCast(min_x),
        .y = @intCast(min_y),
        .w = @intCast(max_x - min_x + 1),
        .h = @intCast(max_y - min_y + 1),
    });

    var py: i32 = min_y;
    while (py <= max_y) : (py += 1) {
        var px: i32 = min_x;
        while (px <= max_x) : (px += 1) {
            const cov = subpixelCircleCoverage(px - cx, py - cy, r_inner8, r_outer8);
            if (cov > 0) {
                surf.blendPixel(@intCast(px), @intCast(py), color, cov);
            }
        }
    }
}

pub fn drawProgressBar(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    rect: fb.Rect,
    pct: u8,
    fill_color: fb.ColorId,
    drw: ?DrwAccel,
) void {
    const r: u16 = @min(rect.h / 2, 12);
    fillRoundedRect(mode, surf, rect, r, .panel_alt, drw);
    strokeRoundedRect(mode, surf, rect, r, 1, .border, drw);
    const clamped_pct: u32 = @min(pct, 100);
    if (rect.w > 4 and rect.h > 4 and clamped_pct > 0) {
        const inner_w: u16 = @intCast((@as(u32, rect.w - 4) * clamped_pct) / 100);
        if (inner_w > 0) {
            const ir: u16 = @min((rect.h - 4) / 2, inner_w / 2);
            fillRoundedRect(mode, surf, .{
                .x = rect.x + 2,
                .y = rect.y + 2,
                .w = inner_w,
                .h = rect.h - 4,
            }, ir, fill_color, drw);
        }
    }
}

/// Translucent flat-tinted area fill beneath a chart segment from y(x) to baseline_y
/// (flat subtle alpha avoids 4-bit horizontal banding on RGB565 panels).
pub fn fillUnderSegment(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    x0_in: i32,
    y0_in: i32,
    x1_in: i32,
    y1_in: i32,
    baseline_y: i32,
    color: fb.ColorId,
    alpha: u4,
) void {
    if (alpha == 0 or mode == .clut8_double) return;
    var x0 = x0_in;
    var y0 = y0_in;
    var x1 = x1_in;
    var y1 = y1_in;
    if (x0 > x1) {
        std.mem.swap(i32, &x0, &x1);
        std.mem.swap(i32, &y0, &y1);
    }
    if (x1 <= x0) return;
    const span_x: i64 = x1 - x0;
    var x: i32 = @max(0, x0);
    const x_end: i32 = @min(@as(i32, fb.width) - 1, x1 - 1);
    while (x <= x_end) : (x += 1) {
        const ty: i32 = y0 + @as(i32, @intCast(@divTrunc(@as(i64, y1 - y0) * @as(i64, x - x0), span_x)));
        const y_start: i32 = @max(0, ty);
        const y_end: i32 = @min(@as(i32, fb.height) - 1, baseline_y);
        if (y_end <= y_start) continue;
        var y: i32 = y_start;
        while (y < y_end) : (y += 1) {
            surf.blendPixel(@intCast(x), @intCast(y), color, alpha);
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
    const t_f: f32 = @floatFromInt(@max(@as(u16, 1), thickness));
    const half_r: f32 = t_f * 0.5;
    const pad: i32 = @as(i32, @intCast(@max(@as(u16, 1), thickness))) + 1;

    const min_x: i32 = @max(0, @min(x0_in, x1_in) - pad);
    const min_y: i32 = @max(0, @min(y0_in, y1_in) - pad);
    const max_x: i32 = @min(@as(i32, fb.width) - 1, @max(x0_in, x1_in) + pad);
    const max_y: i32 = @min(@as(i32, fb.height) - 1, @max(y0_in, y1_in) + pad);
    if (max_x < min_x or max_y < min_y) return;

    surf.dirty.mark(.{
        .x = @intCast(min_x),
        .y = @intCast(min_y),
        .w = @intCast(max_x - min_x + 1),
        .h = @intCast(max_y - min_y + 1),
    });

    const fx0: f32 = @floatFromInt(x0_in);
    const fy0: f32 = @floatFromInt(y0_in);
    const fdx: f32 = @as(f32, @floatFromInt(x1_in - x0_in));
    const fdy: f32 = @as(f32, @floatFromInt(y1_in - y0_in));
    const len_sq: f32 = fdx * fdx + fdy * fdy;
    const seg_len: f32 = if (len_sq > 0.0001) @sqrt(len_sq) else 0.0;

    var py: i32 = min_y;
    while (py <= max_y) : (py += 1) {
        const fpy: f32 = @floatFromInt(py);
        var px: i32 = min_x;
        while (px <= max_x) : (px += 1) {
            const fpx: f32 = @floatFromInt(px);
            var proj: f32 = 0.0;
            if (len_sq > 0.0001) {
                proj = ((fpx - fx0) * fdx + (fpy - fy0) * fdy) / len_sq;
                proj = std.math.clamp(proj, 0.0, 1.0);
            }
            if (dashed) {
                const along = proj * seg_len;
                const phase: u32 = @intFromFloat(@floor(along / 7.0));
                if ((phase & 1) != 0) continue;
            }
            const cx = fx0 + proj * fdx;
            const cy = fy0 + proj * fdy;
            const d = @sqrt((fpx - cx) * (fpx - cx) + (fpy - cy) * (fpy - cy));
            if (d >= half_r + 0.85) continue;
            const alpha_f = std.math.clamp((half_r + 0.85 - d) / 1.15, 0.0, 1.0);
            const cov: u4 = @intFromFloat(@round(alpha_f * 15.0));
            if (cov > 0) {
                surf.blendPixel(@intCast(px), @intCast(py), color, cov);
            }
        }
    }
}

pub fn textWidthStyle(style: TextStyle, text: []const u8) u16 {
    return aa_font.measureWidth(style, text);
}

pub fn textHeightStyle(style: TextStyle) u16 {
    return aa_font.lineHeight(style);
}

pub fn drawTextStyle(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    x: u16,
    y: u16,
    style: TextStyle,
    color: fb.ColorId,
    text: []const u8,
) void {
    const face = aa_font.getFace(style);
    const total_w = aa_font.measureWidth(style, text);
    if (total_w == 0) return;
    surf.dirty.mark(.{ .x = x, .y = y, .w = total_w +| 2, .h = face.line_height +| 2 });

    var pen_x: i32 = @intCast(x);
    const base_y: i32 = @intCast(y);
    var i: usize = 0;
    while (i < text.len) {
        if (pen_x >= @as(i32, fb.width)) break;
        var ch = text[i];
        if (ch == 0xC2 and i + 1 < text.len and text[i + 1] == 0xB0) {
            ch = 0x7F;
            i += 2;
        } else {
            i += 1;
        }
        const g = face.glyphs[aa_font.glyphIndex(ch)];
        const gx0: i32 = pen_x + g.x_off;
        const gy0: i32 = base_y + g.y_off;
        var ly: u16 = 0;
        while (ly < g.h) : (ly += 1) {
            const py = gy0 + @as(i32, ly);
            if (py < 0 or py >= @as(i32, fb.height)) continue;
            var lx: u16 = 0;
            while (lx < g.w) : (lx += 1) {
                const px = gx0 + @as(i32, lx);
                if (px < 0 or px >= @as(i32, fb.width)) continue;
                const cov = aa_font.coverageAt(face, g, lx, ly);
                if (cov > 0) {
                    surf.blendPixel(@intCast(px), @intCast(py), color, cov);
                }
            }
        }
        pen_x += g.advance;
    }
}

pub fn drawTextCenteredStyle(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    rect: fb.Rect,
    style: TextStyle,
    color: fb.ColorId,
    text: []const u8,
) void {
    const tw = aa_font.measureWidth(style, text);
    const th = aa_font.lineHeight(style);
    const tx = rect.x + (if (rect.w > tw) (rect.w - tw) / 2 else 0);
    const ty = rect.y + (if (rect.h > th) (rect.h - th) / 2 else 0);
    drawTextStyle(mode, surf, tx, ty, style, color, text);
}

pub fn drawTextRightStyle(
    comptime mode: fb.BufferMode,
    surf: *fb.Surface(mode),
    right_x: u16,
    y: u16,
    style: TextStyle,
    color: fb.ColorId,
    text: []const u8,
) void {
    const tw = aa_font.measureWidth(style, text);
    const tx = right_x -| tw;
    drawTextStyle(mode, surf, tx, y, style, color, text);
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
    surf.dirty.mark(.{ .x = x, .y = y, .w = total_w, .h = 8 * s });

    var cx: u16 = x;
    for (text) |raw_ch| {
        if (cx >= fb.width) break;
        const glyph = font.glyph5x7(raw_ch);
        const y_desc = font.descenderOffsetRows(raw_ch) * s;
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
                            const py = y +| y_desc +| (row * s + sy);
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

test "drawText and drawTextStyle render 6:30 AM numerals with degree symbol" {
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

    const SRgb = fb.Surface(.rgb565_single);
    const srgb = try std.testing.allocator.create(SRgb);
    defer std.testing.allocator.destroy(srgb);
    srgb.initInPlace();
    drawTextStyle(.rgb565_single, srgb, 40, 80, .hero, .text_primary, "93.5\x7FC");
    try std.testing.expect(srgb.commitOnVsync() > 0);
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
