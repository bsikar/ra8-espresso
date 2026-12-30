//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Test root for `ra8-espresso-controller` software-in-the-loop (SIL) verification on
//! `ra8-emulator` (`zig build test-emu -Dwith-emu=true`).

pub const e2e_boot = @import("e2e_boot.zig");
pub const fault_soak = @import("fault_soak.zig");
pub const web_main = @import("web_main.zig");

test {
    _ = e2e_boot;
    _ = fault_soak;
    _ = web_main;
}
