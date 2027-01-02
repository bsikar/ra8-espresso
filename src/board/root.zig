//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8D2 board support and machine profile root module for `ra8-espresso-controller`.

pub const memory_map = @import("memory_map.zig");
pub const linker_contract = @import("linker_contract.zig");
pub const linker_scripts = @import("linker_scripts.zig");
pub const gaggia_e24 = @import("gaggia_e24.zig");
pub const pinmux = @import("pinmux.zig");

test {
    _ = memory_map;
    _ = linker_contract;
    _ = linker_scripts;
    _ = gaggia_e24;
    _ = pinmux;
}
