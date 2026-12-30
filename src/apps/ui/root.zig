//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Public entry point for `ra8-espresso-controller` UI (`RA8FW-2085`): Zig freestanding
//! RA8D2 Cortex-M85 1024x600 GLCDC + DRW espresso dashboard targeting ER-TFT070-6
//! with zero external SDRAM (1,664 KiB on-chip SRAM).

pub const framebuffer = @import("framebuffer.zig");
pub const font = @import("font.zig");
pub const aa_font = @import("aa_font.zig");
pub const glcdc_drw = @import("glcdc_drw.zig");
pub const icons = @import("icons.zig");
pub const profiles = @import("profiles.zig");
pub const live_shot = @import("live_shot.zig");
pub const schedule = @import("schedule.zig");
pub const backflush = @import("backflush.zig");
pub const input = @import("input.zig");
pub const dashboard = @import("dashboard.zig");

test {
    _ = framebuffer;
    _ = font;
    _ = aa_font;
    _ = glcdc_drw;
    _ = icons;
    _ = profiles;
    _ = live_shot;
    _ = schedule;
    _ = backflush;
    _ = input;
    _ = dashboard;
}
