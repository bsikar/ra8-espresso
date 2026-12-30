//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Standalone virtual hardware models for `bsikar/ra8-espresso-controller` (Gaggia Classic E24).
//! Compiles and tests with zero `ra8-emulator` dependency; `parts/board.zig` wraps
//! these models as a live `ra8.board.CustomPart`.

pub const max31865 = @import("max31865.zig");
pub const espresso_plant = @import("espresso_plant.zig");

pub const Max31865 = max31865.Max31865;
pub const VirtualE24Plant = espresso_plant.VirtualE24Plant;
pub const pins = espresso_plant.pins;
pub const Pin = espresso_plant.Pin;

test {
    _ = max31865;
    _ = espresso_plant;
}
