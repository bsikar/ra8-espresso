//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure-Zig espresso plant model and deterministic 50/60 Hz control core.

pub const plant_params = @import("plant_params.zig");
pub const control_laws = @import("control_laws.zig");
pub const profiles = @import("profiles.zig");
pub const espresso_plant_core = @import("espresso_plant_core.zig");

pub const PlantParams = plant_params.PlantParams;
pub const BresenhamModulator = control_laws.BresenhamModulator;
pub const BrewPidConfig = control_laws.BrewPidConfig;
pub const BrewController = control_laws.BrewController;
pub const PumpPsmConfig = control_laws.PumpPsmConfig;
pub const PumpPsmController = control_laws.PumpPsmController;
pub const DreamSteamConfig = control_laws.DreamSteamConfig;
pub const DreamSteamController = control_laws.DreamSteamController;
pub const ProfileKind = profiles.ProfileKind;
pub const ProfileSpec = profiles.ProfileSpec;
pub const ProfileCommand = profiles.ProfileCommand;
pub const PlantInputs = espresso_plant_core.PlantInputs;
pub const PlantOutputs = espresso_plant_core.PlantOutputs;
pub const PlantState = espresso_plant_core.PlantState;
pub const EspressoPlant = espresso_plant_core.EspressoPlant;
pub const SimulationSummary = espresso_plant_core.SimulationSummary;
pub const runProfileSweep = espresso_plant_core.runProfileSweep;
pub const runProfileSweepWithParams = espresso_plant_core.runProfileSweepWithParams;

test {
    _ = plant_params;
    _ = control_laws;
    _ = profiles;
    _ = espresso_plant_core;
}
