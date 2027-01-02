//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Machine profile for the Gaggia Classic E24 (`SIN035R`, North America 120 V / 60 Hz).
//! Single source of truth for electrical, thermal, hydraulic, sensor, and safety ratings.

const std = @import("std");

pub const MachineProfile = struct {
    model_name: []const u8,
    model_code: []const u8,
    mains_voltage_rms_v: f64,
    mains_freq_hz: f64,
    heater_power_w: f64,
    heater_current_rms_a: f64,
    half_cycle_ms: f64,
    full_cycle_ms: f64,
    boiler_material: []const u8,
    boiler_volume_ml: f64,
    boiler_mass_kg: f64,
    pump_model: []const u8,
    pump_has_internal_diode: bool,
    pump_stall_pressure_bar: f64,
    pump_free_flow_ml_per_s: f64,
    opv_model: []const u8,
    opv_nominal_bar: f64,
    opv_crack_bar: f64,
    brew_temp_default_c: f64,
    brew_temp_max_c: f64,
    steam_temp_min_c: f64,
    steam_temp_max_c: f64,
    sw_hard_cutoff_c: f64,
    series_thermostat_c: f64,
    tco_fuse_c: f64,
    /// MAX31865 PT1000 precision reference resistor on BOM (4.02 kOhm 0.1%).
    rtd_r_ref_ohm: f64 = 4020.0,
    /// Analog divider ratio on AN000 pressure transducer (`R222 = 10.0k 0.1%`, `R223 = 15.0k 0.1%` -> `15/25 = 0.6000`).
    pressure_divider_ratio: f64 = 15.0 / 25.0,
    /// HV board NTC over-temperature limit on AN002 (degC).
    board_ntc_max_c: f64 = 75.0,

    pub fn validate(self: MachineProfile) bool {
        if (self.mains_voltage_rms_v <= 0.0 or self.mains_freq_hz <= 0.0) return false;
        if (self.heater_power_w <= 0.0 or self.boiler_volume_ml <= 0.0) return false;
        if (self.rtd_r_ref_ohm <= 0.0 or self.pressure_divider_ratio <= 0.0 or self.pressure_divider_ratio > 1.0) return false;
        if (self.board_ntc_max_c <= 0.0) return false;
        const expected_i = self.heater_power_w / self.mains_voltage_rms_v;
        if (@abs(self.heater_current_rms_a - expected_i) > 0.05) return false;
        const expected_full_ms = 1000.0 / self.mains_freq_hz;
        const expected_half_ms = 500.0 / self.mains_freq_hz;
        if (@abs(self.full_cycle_ms - expected_full_ms) > 0.02) return false;
        if (@abs(self.half_cycle_ms - expected_half_ms) > 0.02) return false;
        // Strict safety hierarchy: brew < steam < sw_hard_cutoff < series_thermostat < TCO
        if (!(self.brew_temp_default_c < self.brew_temp_max_c)) return false;
        if (!(self.brew_temp_max_c < self.steam_temp_min_c)) return false;
        if (!(self.steam_temp_min_c < self.steam_temp_max_c)) return false;
        if (!(self.steam_temp_max_c < self.sw_hard_cutoff_c)) return false;
        if (!(self.sw_hard_cutoff_c < self.series_thermostat_c)) return false;
        if (!(self.series_thermostat_c < self.tco_fuse_c)) return false;
        return true;
    }
};

/// Canonical Gaggia Classic E24 (`SIN035R`) machine profile.
pub const profile: MachineProfile = .{
    .model_name = "Gaggia Classic E24",
    .model_code = "SIN035R",
    .mains_voltage_rms_v = 120.0,
    .mains_freq_hz = 60.0,
    .heater_power_w = 1350.0,
    .heater_current_rms_a = 11.25,
    .half_cycle_ms = 8.333333333333334,
    .full_cycle_ms = 16.666666666666668,
    .boiler_material = "lead-free brass",
    .boiler_volume_ml = 108.0,
    .boiler_mass_kg = 1.10,
    .pump_model = "ULKA EX5/EP5 60 Hz",
    .pump_has_internal_diode = true,
    .pump_stall_pressure_bar = 15.0,
    .pump_free_flow_ml_per_s = 10.83,
    .opv_model = "Shades 9-bar OPV",
    .opv_nominal_bar = 9.0,
    .opv_crack_bar = 8.85,
    .brew_temp_default_c = 93.0,
    .brew_temp_max_c = 105.0,
    .steam_temp_min_c = 145.0,
    .steam_temp_max_c = 150.0,
    .sw_hard_cutoff_c = 152.0,
    .series_thermostat_c = 155.0,
    .tco_fuse_c = 184.0,
    .rtd_r_ref_ohm = 4020.0,
    .pressure_divider_ratio = 15.0 / 25.0,
    .board_ntc_max_c = 75.0,
};

comptime {
    if (!profile.validate()) {
        @compileError("gaggia_e24 machine profile failed safety/physics invariants");
    }
}

test "Gaggia Classic E24 SIN035R profile matches electrical, hydraulic, sensor, and thermal safety hierarchy" {
    try std.testing.expect(profile.validate());
    try std.testing.expectEqualStrings("SIN035R", profile.model_code);
    try std.testing.expectApproxEqAbs(@as(f64, 11.25), profile.heater_current_rms_a, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 8.333333333333334), profile.half_cycle_ms, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 108.0), profile.boiler_volume_ml, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.10), profile.boiler_mass_kg, 1e-9);
    try std.testing.expect(profile.pump_has_internal_diode);
    try std.testing.expectApproxEqAbs(@as(f64, 9.0), profile.opv_nominal_bar, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 4020.0), profile.rtd_r_ref_ohm, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.6000), profile.pressure_divider_ratio, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 75.0), profile.board_ntc_max_c, 1e-9);
    try std.testing.expect(profile.sw_hard_cutoff_c < profile.series_thermostat_c);
    try std.testing.expect(profile.series_thermostat_c < profile.tco_fuse_c);
}
