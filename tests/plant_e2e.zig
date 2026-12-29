//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! End-to-end deterministic plant & control acceptance suite for RA8FW-2082.
//! Validates all 5 espresso/steam profiles, thermal stability, feedforward droop
//! reduction, 9-bar OPV relief, puck resistance/channeling, 3-way solenoid vent,
//! and board profile parity.

const std = @import("std");
const board = @import("board");
const plant = @import("plant");

test "E24 machine profile and plant parameters agree on all electrical, thermal, and hydraulic ratings" {
    const prof = board.gaggia_e24.profile;
    const params = plant.PlantParams{};

    try std.testing.expect(prof.validate());
    try std.testing.expect(params.validate());
    try std.testing.expectApproxEqAbs(prof.mains_voltage_rms_v, params.mains_voltage_rms_v, 1e-9);
    try std.testing.expectApproxEqAbs(prof.mains_freq_hz, params.mains_freq_hz, 1e-9);
    try std.testing.expectApproxEqAbs(prof.heater_power_w, params.heater_power_max_w, 1e-9);
    try std.testing.expectApproxEqAbs(prof.heater_current_rms_a, params.heaterCurrentRmsA(), 1e-9);
    try std.testing.expectApproxEqAbs(prof.boiler_volume_ml, params.boiler_volume_ml, 1e-9);
    try std.testing.expectApproxEqAbs(prof.boiler_mass_kg, params.brass_boiler_mass_kg, 1e-9);
    try std.testing.expectApproxEqAbs(prof.pump_stall_pressure_bar, params.ulka_stall_pressure_bar, 1e-9);
    try std.testing.expectApproxEqAbs(prof.pump_free_flow_ml_per_s, params.ulka_free_flow_ml_per_s, 1e-9);
    try std.testing.expectApproxEqAbs(prof.opv_crack_bar, params.opv_crack_bar, 1e-9);
}

test "E2E deterministic sweeps pass across all 5 canonical profiles" {
    const kinds = [_]plant.ProfileKind{
        .flat_9bar,
        .blooming,
        .londinium,
        .turbo,
        .dreamsteam,
    };

    for (kinds) |kind| {
        const s1 = plant.runProfileSweep(kind, .{ .feedforward_enabled = true });
        const s2 = plant.runProfileSweep(kind, .{ .feedforward_enabled = true });

        // Strict bit-for-bit determinism across repeated runs.
        try std.testing.expectEqual(s1.steady_state_error_max_c, s2.steady_state_error_max_c);
        try std.testing.expectEqual(s1.shot_droop_c, s2.shot_droop_c);
        try std.testing.expectEqual(s1.peak_pressure_bar, s2.peak_pressure_bar);
        try std.testing.expectEqual(s1.total_yield_ml, s2.total_yield_ml);
        try std.testing.expectEqual(s1.peak_temp_c, s2.peak_temp_c);

        if (kind == .dreamsteam) {
            try std.testing.expect(s1.peak_temp_c >= 145.0 and s1.peak_temp_c <= 152.0);
            try std.testing.expect(s1.peak_temp_c < board.gaggia_e24.profile.series_thermostat_c);
            try std.testing.expect(s1.steam_end_temp_c >= 136.0);
            try std.testing.expect(s1.min_water_fraction >= 0.65);
        } else {
            try std.testing.expect(s1.steady_state_error_max_c <= 0.20);
            try std.testing.expect(s1.shot_droop_c < 0.50);
            try std.testing.expect(s1.final_vent_pressure_bar < 0.25);
            try std.testing.expect(s1.peak_pressure_bar <= 9.25);
        }
    }
}

test "E2E pump-coupled inlet-water feedforward materially reduces intra-shot thermal droop" {
    const with_ff = plant.runProfileSweep(.flat_9bar, .{ .feedforward_enabled = true });
    const no_ff = plant.runProfileSweep(.flat_9bar, .{ .feedforward_enabled = false });
    try std.testing.expect(with_ff.shot_droop_c < 0.50);
    try std.testing.expect(with_ff.shot_droop_c < no_ff.shot_droop_c);
}

test "E2E puck resistance R = P/Q^2, blooming pause, channeling transient, and 3-way vent" {
    var params = plant.PlantParams{};
    params.channeling_time_s = 12.0;
    params.channeling_drop_factor = 0.45;

    var sim = plant.EspressoPlant.initEquilibrium(params, 93.0);
    const dt = params.fullCycleSeconds();

    var pre_chan_r: f64 = 0.0;
    var post_chan_r: f64 = 0.0;
    var i: usize = 0;
    while (i < 960) : (i += 1) {
        const out = sim.step(.{
            .heater_on = false,
            .pump_on = true,
            .solenoid_open = true,
        }, dt);
        if (i == 600 and out.puck_flow_ml_s > 0.1) {
            pre_chan_r = out.pressure_bar / (out.puck_flow_ml_s * out.puck_flow_ml_s);
        }
        if (i == 900 and out.puck_flow_ml_s > 0.1) {
            post_chan_r = out.pressure_bar / (out.puck_flow_ml_s * out.puck_flow_ml_s);
        }
    }
    try std.testing.expect(pre_chan_r > 0.8);
    try std.testing.expect(post_chan_r < pre_chan_r * 0.65);

    // Close 3-way solenoid -> rapid pressure vent to drip tray.
    var p_vent: f64 = sim.state.pressure_bar;
    var j: usize = 0;
    while (j < 24) : (j += 1) {
        p_vent = sim.step(.{
            .heater_on = false,
            .pump_on = false,
            .solenoid_open = false,
        }, dt).pressure_bar;
    }
    try std.testing.expect(p_vent < 0.5);
}
