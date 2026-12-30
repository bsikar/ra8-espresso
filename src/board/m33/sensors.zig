//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap deterministic sensor drivers for RA8D2 Cortex-M33:
//!   - MAX31865 SPI PT1000 Class A RTD driver (4.02 kOhm BOM R_REF, Callendar-Van Dusen
//!     conversion, configurable brew_temp_offset_c [0..15 C], open/short/OOR/SPI fault
//!     classification, and transient SPI error flagging eliminating blind-heating windows)
//!   - RA8D2 ADC_B ratiometric 0-16 bar pressure transducer sampling through the
//!     10 kOhm / 20 kOhm (0.6667x) analog divider on AN000, optional AN001 VREF_5V_DIV
//!     ratiometric rail compensation, wire-break detection, and 3-sample median + EMA
//!   - RA8D2 ADC_B AN002 HV board NTC over-temperature check helper (75 C ceiling)

const std = @import("std");

/// MAX31865 SPI register map (read address; OR with 0x80 for write).
pub const Max31865Reg = struct {
    pub const config_rd: u8 = 0x00;
    pub const rtd_msb_rd: u8 = 0x01;
    pub const rtd_lsb_rd: u8 = 0x02;
    pub const high_fault_msb_rd: u8 = 0x03;
    pub const high_fault_lsb_rd: u8 = 0x04;
    pub const low_fault_msb_rd: u8 = 0x05;
    pub const low_fault_lsb_rd: u8 = 0x06;
    pub const fault_status_rd: u8 = 0x07;
    pub const write_mask: u8 = 0x80;
};

/// MAX31865 configuration register bits.
pub const Max31865CfgBits = struct {
    pub const vbias_on: u8 = 1 << 7;
    pub const conv_auto: u8 = 1 << 6;
    pub const one_shot: u8 = 1 << 5;
    pub const three_wire: u8 = 1 << 4;
    pub const fault_clear: u8 = 1 << 1;
    pub const filter_50hz: u8 = 1 << 0;
};

/// MAX31865 fault status register bits (reg 0x07).
pub const Max31865FaultBits = struct {
    pub const rtd_high_thresh: u8 = 1 << 7;
    pub const rtd_low_thresh: u8 = 1 << 6;
    pub const refin_high: u8 = 1 << 5;
    pub const refin_low: u8 = 1 << 4;
    pub const rtdin_low: u8 = 1 << 3;
    pub const over_under_volt: u8 = 1 << 2;
};

pub const RtdFaultKind = enum(u8) {
    none = 0,
    open = 1,
    short = 2,
    out_of_range = 3,
    spi_fail = 4,
};

pub const min_brew_temp_offset_c: f32 = 0.0;
pub const max_brew_temp_offset_c: f32 = 15.0;

pub const Max31865Config = struct {
    /// Reference resistor in Ohms (4020 Ohm 0.1% BOM resistor matching `gaggia_e24.zig`).
    r_ref_ohm: f32 = 4020.0,
    /// Nominal RTD resistance at 0 C in Ohms (1000 Ohm for PT1000).
    r0_ohm: f32 = 1000.0,
    /// Boiler-to-grouphead brew temperature offset in Celsius (0.0..15.0 C; default 0.0).
    /// Subtracted from `temp_c` for brew control/telemetry; raw physical `boiler_temp_c`
    /// is ALWAYS preserved un-offset for safety cutoffs (`152 C`, dry-fire, steam).
    brew_temp_offset_c: f32 = 0.0,
    /// True for 3-wire RTD; false for 2-wire or 4-wire ungrounded PT1000.
    three_wire: bool = false,
    /// True for 50 Hz mains notch filter; false for 60 Hz notch filter.
    filter_50hz: bool = false,
    /// Valid physical boiler temperature band in Celsius.
    min_valid_temp_c: f32 = 0.0,
    max_valid_temp_c: f32 = 175.0,
    /// Resistance bounds for open/short classification (PT1000: 0 C = 1000 Ohm, 175 C = 1666 Ohm).
    short_ohm_thresh: f32 = 800.0,
    open_ohm_thresh: f32 = 2000.0,
    /// Maximum allowed consecutive SPI failures before faulting.
    max_spi_errors: u8 = 3,

    pub fn clampedBrewTempOffset(self: Max31865Config) f32 {
        if (!std.math.isFinite(self.brew_temp_offset_c)) return 0.0;
        return std.math.clamp(self.brew_temp_offset_c, min_brew_temp_offset_c, max_brew_temp_offset_c);
    }
};

pub const RtdSample = struct {
    /// Offset-adjusted brew temperature (`boiler_temp_c - brew_temp_offset_c`).
    temp_c: f32 = 0.0,
    /// Un-offset physical boiler RTD temperature (used for all safety ceilings & steaming).
    boiler_temp_c: f32 = 0.0,
    resistance_ohm: f32 = 0.0,
    raw_adc_15: u15 = 0,
    hw_fault_reg: u8 = 0,
    fault: RtdFaultKind = .none,
    /// True on transient SPI read failures before `max_spi_errors` latches `.spi_fail`.
    /// Callers MUST withhold heater power while true to eliminate the 2-tick blind window.
    spi_transient_err: bool = false,
};

/// Build the MAX31865 0x80 configuration write frame (`[reg_addr, cfg_byte]`).
pub fn buildMax31865ConfigFrame(cfg: Max31865Config, clear_fault: bool) [2]u8 {
    var val: u8 = Max31865CfgBits.vbias_on | Max31865CfgBits.conv_auto;
    if (cfg.three_wire) val |= Max31865CfgBits.three_wire;
    if (clear_fault) val |= Max31865CfgBits.fault_clear;
    if (cfg.filter_50hz) val |= Max31865CfgBits.filter_50hz;
    return .{ Max31865Reg.config_rd | Max31865Reg.write_mask, val };
}

/// Convert PT1000 resistance in Ohms to Celsius via IEC 60751 Callendar-Van Dusen
/// positive-temperature quadratic: R(T) = R0 * (1 + A*T + B*T^2).
pub fn rtdOhmToCelsius(r_ohm: f32, r0_ohm: f32) f32 {
    if (!std.math.isFinite(r_ohm) or !std.math.isFinite(r0_ohm) or r0_ohm <= 0.0) return -273.15;
    const a: f64 = 3.9083e-3;
    const b: f64 = -5.775e-7;
    const ratio = @as(f64, r_ohm) / @as(f64, r0_ohm);
    const disc = a * a - 4.0 * b * (1.0 - ratio);
    if (disc < 0.0) return -273.15;
    const temp = (-a + @sqrt(disc)) / (2.0 * b);
    return @floatCast(temp);
}

/// Inverse IEC 60751 formula (Celsius -> Ohms) for diagnostics and verification.
pub fn celsiusToRtdOhm(temp_c: f32, r0_ohm: f32) f32 {
    const a: f64 = 3.9083e-3;
    const b: f64 = -5.775e-7;
    const t = @as(f64, temp_c);
    return @floatCast(@as(f64, r0_ohm) * (1.0 + a * t + b * t * t));
}

/// Stateful MAX31865 decoder with SPI error counting and fault classification.
pub const Max31865Decoder = struct {
    cfg: Max31865Config = .{},
    consecutive_spi_errs: u8 = 0,
    last_good_temp_c: f32 = 25.0,
    last_good_boiler_temp_c: f32 = 25.0,
    has_good_sample: bool = false,

    pub fn init(cfg: Max31865Config) Max31865Decoder {
        return .{ .cfg = cfg };
    }

    /// Record an SPI bus transport error.
    /// Sets `spi_transient_err = true` on ticks before `max_spi_errors` so callers
    /// withhold heater drive rather than heating blindly on stale temperatures.
    pub fn recordSpiError(self: *Max31865Decoder) RtdSample {
        if (self.consecutive_spi_errs < 255) self.consecutive_spi_errs += 1;
        const latched = self.consecutive_spi_errs >= self.cfg.max_spi_errors;
        return .{
            .temp_c = self.last_good_temp_c,
            .boiler_temp_c = self.last_good_boiler_temp_c,
            .fault = if (latched) .spi_fail else .none,
            .spi_transient_err = !latched,
        };
    }

    /// Decode raw MAX31865 RTD MSB, RTD LSB, and Fault Status bytes.
    pub fn decode(self: *Max31865Decoder, rtd_msb: u8, rtd_lsb: u8, fault_reg: u8) RtdSample {
        // All-0xFF across RTD bytes and fault reg indicates floating/dead SPI bus.
        if (rtd_msb == 0xFF and rtd_lsb == 0xFF and fault_reg == 0xFF) {
            return self.recordSpiError();
        }
        if (rtd_msb == 0x00 and rtd_lsb == 0x00 and fault_reg == 0x00) {
            return .{
                .temp_c = 0.0,
                .boiler_temp_c = 0.0,
                .resistance_ohm = 0.0,
                .raw_adc_15 = 0,
                .hw_fault_reg = 0,
                .fault = .short,
            };
        }

        self.consecutive_spi_errs = 0;

        const raw_word: u16 = (@as(u16, rtd_msb) << 8) | @as(u16, rtd_lsb);
        const lsb_fault = (raw_word & 0x0001) != 0;
        const adc_15: u15 = @intCast(raw_word >> 1);
        const r_ohm: f32 = (@as(f32, @floatFromInt(adc_15)) * self.cfg.r_ref_ohm) / 32768.0;
        const boiler_temp_c = rtdOhmToCelsius(r_ohm, self.cfg.r0_ohm);
        const offset = self.cfg.clampedBrewTempOffset();
        const brew_temp_c = boiler_temp_c - offset;

        var out = RtdSample{
            .temp_c = brew_temp_c,
            .boiler_temp_c = boiler_temp_c,
            .resistance_ohm = r_ohm,
            .raw_adc_15 = adc_15,
            .hw_fault_reg = fault_reg,
            .fault = .none,
            .spi_transient_err = false,
        };

        // 1. Electrical open circuit (ADC railed high, resistance >= open threshold, or REFIN fault).
        // Note: `rtd_high_thresh` alone with in-range resistance is classified as `.out_of_range`,
        // matching `MAX31865` high-threshold comparator behavior for over-temp readings.
        if (adc_15 >= 0x7FF0 or
            r_ohm >= self.cfg.open_ohm_thresh or
            (fault_reg & (Max31865FaultBits.refin_high | Max31865FaultBits.refin_low)) != 0)
        {
            out.fault = .open;
            return out;
        }

        // 2. Electrical short circuit (ADC near zero, resistance <= short threshold, or RTDIN- low).
        if (adc_15 <= 0x0010 or
            r_ohm <= self.cfg.short_ohm_thresh or
            (fault_reg & Max31865FaultBits.rtdin_low) != 0)
        {
            out.fault = .short;
            return out;
        }

        // 3. Out-of-range temperature or threshold / over-under-voltage fault flags.
        if (lsb_fault or
            (fault_reg & (Max31865FaultBits.rtd_high_thresh | Max31865FaultBits.rtd_low_thresh | Max31865FaultBits.over_under_volt)) != 0 or
            !std.math.isFinite(boiler_temp_c) or
            boiler_temp_c < self.cfg.min_valid_temp_c or
            boiler_temp_c > self.cfg.max_valid_temp_c)
        {
            out.fault = .out_of_range;
            return out;
        }

        self.last_good_boiler_temp_c = boiler_temp_c;
        self.last_good_temp_c = brew_temp_c;
        self.has_good_sample = true;
        return out;
    }
};

/// Configuration for RA8D2 ADC_B ratiometric 0-16 bar pressure transducer on `P000/AN000`.
///
/// Hardware scaling note (RA8FW-2182):
///   The 0-16 bar pressure transducer is powered from `5.0 V` and outputs `0.5 V .. 4.5 V`
///   (10% .. 90% of Vcc). Because RA8D2 `ADC_B` operates at `Vref = 3.3 V`, a `10 kOhm / 20 kOhm`
///   (`0.6667x` = `2/3`) resistive divider scales `0.5 V .. 4.5 V` down to `0.333 V .. 3.000 V`
///   (protecting `P000/AN000` across the full `0..16 bar` span). Optional `P001/AN001`
///   (`VREF_5V_DIV_ADC`) monitors the `5.0 V` rail through a `10 kOhm / 10 kOhm` (`0.50x`)
///   divider for ratiometric supply-drift compensation via `updateRatiometric()`.
pub const PressureConfig = struct {
    adc_full_scale: u16 = 4095,
    zero_bar_counts: u16 = 410,
    full_bar_counts: u16 = 3686,
    /// Wire-break under-range threshold (< 5% FS) and short-to-Vdd threshold (> 96% FS).
    min_valid_counts: u16 = 200,
    max_valid_counts: u16 = 3930,
    full_scale_bar: f32 = 16.0,
    /// Analog divider ratio on AN000 (`10k / 20k` -> `20 / 30 = 0.6667x`).
    an000_divider_ratio: f32 = 2.0 / 3.0,
    /// ADC_B reference voltage (V) and nominal transducer supply rail (V).
    adc_vref_v: f32 = 3.3,
    sensor_vcc_nominal_v: f32 = 5.0,
    /// Divider ratio on AN001 (`VREF_5V_DIV_ADC`, default `10k / 10k` = `0.50x`).
    an001_vref_divider_ratio: f32 = 0.5,
    /// Acceptable 5 V transducer rail window (V) when using `updateRatiometric()`.
    vref_5v_min_v: f32 = 4.5,
    vref_5v_max_v: f32 = 5.5,
    /// First-order EMA smoothing factor (0..1]; 0.25 suppresses 60 Hz ULKA ripple.
    ema_alpha: f32 = 0.25,
    /// Consecutive out-of-range ADC reads required to latch sensor wire fault.
    fault_debounce_samples: u8 = 3,
};

pub const PressureSample = struct {
    raw_counts: u16 = 0,
    instant_bar: f32 = 0.0,
    filtered_bar: f32 = 0.0,
    fault: bool = false,
};

/// Zero-heap 3-sample median + EMA pressure transducer filter.
pub const PressureFilter = struct {
    cfg: PressureConfig = .{},
    window: [3]f32 = .{ 0.0, 0.0, 0.0 },
    window_idx: u8 = 0,
    sample_count: u8 = 0,
    filtered_bar: f32 = 0.0,
    bad_streak: u8 = 0,
    fault: bool = false,

    pub fn init(cfg: PressureConfig) PressureFilter {
        return .{ .cfg = cfg };
    }

    pub fn reset(self: *PressureFilter) void {
        const cfg = self.cfg;
        self.* = .{ .cfg = cfg };
    }

    /// Sample one raw ADC_B AN000 count and return filtered pressure in bar.
    pub fn update(self: *PressureFilter, raw_counts: u16) PressureSample {
        if (raw_counts < self.cfg.min_valid_counts or raw_counts > self.cfg.max_valid_counts) {
            if (self.bad_streak < 255) self.bad_streak += 1;
            if (self.bad_streak >= self.cfg.fault_debounce_samples) {
                self.fault = true;
            }
            return .{
                .raw_counts = raw_counts,
                .instant_bar = 0.0,
                .filtered_bar = self.filtered_bar,
                .fault = self.fault,
            };
        }

        self.bad_streak = 0;
        self.fault = false;

        const span = @as(f32, @floatFromInt(self.cfg.full_bar_counts - self.cfg.zero_bar_counts));
        const shifted = @as(f32, @floatFromInt(raw_counts)) - @as(f32, @floatFromInt(self.cfg.zero_bar_counts));
        var bar = (shifted / span) * self.cfg.full_scale_bar;
        if (bar < 0.0) bar = 0.0;
        if (bar > self.cfg.full_scale_bar) bar = self.cfg.full_scale_bar;

        self.window[self.window_idx] = bar;
        self.window_idx = (self.window_idx + 1) % 3;
        if (self.sample_count < 3) self.sample_count += 1;

        const med = if (self.sample_count < 3) bar else median3(self.window[0], self.window[1], self.window[2]);
        if (self.sample_count == 1) {
            self.filtered_bar = med;
        } else {
            self.filtered_bar = self.cfg.ema_alpha * med + (1.0 - self.cfg.ema_alpha) * self.filtered_bar;
        }

        return .{
            .raw_counts = raw_counts,
            .instant_bar = bar,
            .filtered_bar = self.filtered_bar,
            .fault = false,
        };
    }

    /// Sample AN000 pressure with live ratiometric compensation from `AN001` (`VREF_5V_DIV_ADC`).
    /// Faults cleanly if the measured 5 V rail falls outside `[vref_5v_min_v, vref_5v_max_v]`.
    pub fn updateRatiometric(self: *PressureFilter, raw_an000: u16, raw_an001_vref: u16) PressureSample {
        const fs = @as(f32, @floatFromInt(@max(self.cfg.adc_full_scale, 1)));
        const v_an001 = (@as(f32, @floatFromInt(raw_an001_vref)) / fs) * self.cfg.adc_vref_v;
        const v_rail_5v = if (self.cfg.an001_vref_divider_ratio > 0.0)
            v_an001 / self.cfg.an001_vref_divider_ratio
        else
            0.0;
        if (!std.math.isFinite(v_rail_5v) or
            v_rail_5v < self.cfg.vref_5v_min_v or
            v_rail_5v > self.cfg.vref_5v_max_v)
        {
            if (self.bad_streak < 255) self.bad_streak += 1;
            if (self.bad_streak >= self.cfg.fault_debounce_samples) {
                self.fault = true;
            }
            return .{
                .raw_counts = raw_an000,
                .instant_bar = 0.0,
                .filtered_bar = self.filtered_bar,
                .fault = self.fault,
            };
        }
        // Normalize raw AN000 count to nominal 5.0 V rail before applying standard calibration.
        const scale = self.cfg.sensor_vcc_nominal_v / v_rail_5v;
        const norm_f = std.math.clamp(@as(f32, @floatFromInt(raw_an000)) * scale, 0.0, fs);
        const norm_counts: u16 = @intFromFloat(@round(norm_f));
        return self.update(norm_counts);
    }
};

/// Configuration for `P002/AN002` (`BOARD_NTC`) HV relay/SSR board thermistor check.
pub const BoardNtcConfig = struct {
    adc_full_scale: u16 = 4095,
    pullup_ohm: f32 = 10_000.0,
    r25_ohm: f32 = 10_000.0,
    beta_k: f32 = 3950.0,
    max_board_temp_c: f32 = 75.0,
    min_valid_counts: u16 = 40,
    max_valid_counts: u16 = 4055,
};

pub const BoardNtcSample = struct {
    temp_c: f32 = 25.0,
    over_temp: bool = false,
    sensor_fault: bool = false,
};

/// Evaluate `P002/AN002` (`BOARD_NTC`) raw 12-bit ADC count against the 75 C HV board limit.
/// Assumes NTC to GND with `pullup_ohm` to `3.3 V` (`V_adc = 3.3 * R_ntc / (R_pullup + R_ntc)`).
pub fn evaluateBoardNtc(raw_an002: u16, cfg: BoardNtcConfig) BoardNtcSample {
    if (raw_an002 < cfg.min_valid_counts or raw_an002 > cfg.max_valid_counts or raw_an002 >= cfg.adc_full_scale) {
        return .{ .temp_c = 0.0, .over_temp = false, .sensor_fault = true };
    }
    const ratio = @as(f64, @floatFromInt(raw_an002)) / @as(f64, @floatFromInt(cfg.adc_full_scale - raw_an002));
    const r_ntc = @as(f64, cfg.pullup_ohm) * ratio;
    if (r_ntc <= 0.0) return .{ .temp_c = 0.0, .over_temp = false, .sensor_fault = true };

    const inv_t = (1.0 / 298.15) + (@log(r_ntc / @as(f64, cfg.r25_ohm)) / @as(f64, cfg.beta_k));
    if (inv_t <= 0.0) return .{ .temp_c = 0.0, .over_temp = false, .sensor_fault = true };
    const temp_c: f32 = @floatCast((1.0 / inv_t) - 273.15);
    return .{
        .temp_c = temp_c,
        .over_temp = temp_c >= cfg.max_board_temp_c,
        .sensor_fault = false,
    };
}

fn median3(a: f32, b: f32, c: f32) f32 {
    if (a <= b) {
        if (b <= c) return b;
        return if (a <= c) c else a;
    } else {
        if (a <= c) return a;
        return if (b <= c) c else b;
    }
}

test "PT1000 Callendar-Van Dusen matches IEC 60751 reference points" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), rtdOhmToCelsius(1000.0, 1000.0), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), rtdOhmToCelsius(1385.055, 1000.0), 0.02);

    const r93 = celsiusToRtdOhm(93.0, 1000.0);
    try std.testing.expectApproxEqAbs(@as(f32, 93.0), rtdOhmToCelsius(r93, 1000.0), 0.01);

    const r148 = celsiusToRtdOhm(148.0, 1000.0);
    try std.testing.expectApproxEqAbs(@as(f32, 148.0), rtdOhmToCelsius(r148, 1000.0), 0.02);
}

test "MAX31865 decoder uses 4020 Ohm R_REF, distinguishes over_range vs open, and flags transient SPI errors" {
    var dec = Max31865Decoder.init(.{});
    try std.testing.expectEqual(@as(f32, 4020.0), dec.cfg.r_ref_ohm);

    // Encode 93.0 C at R_ref = 4020 Ohm into 15-bit ADC word.
    const r93 = celsiusToRtdOhm(93.0, 1000.0);
    const adc15: u16 = @intFromFloat(@round((r93 / 4020.0) * 32768.0));
    const word: u16 = adc15 << 1;
    const good = dec.decode(@intCast(word >> 8), @intCast(word & 0xFF), 0x00);
    try std.testing.expectEqual(RtdFaultKind.none, good.fault);
    try std.testing.expect(!good.spi_transient_err);
    try std.testing.expectApproxEqAbs(@as(f32, 93.0), good.temp_c, 0.15);
    try std.testing.expectApproxEqAbs(@as(f32, 93.0), good.boiler_temp_c, 0.15);

    // Brew temp offset shifts temp_c while keeping raw physical boiler_temp_c un-offset.
    var dec_off = Max31865Decoder.init(.{ .brew_temp_offset_c = 8.0 });
    const off_s = dec_off.decode(@intCast(word >> 8), @intCast(word & 0xFF), 0x00);
    try std.testing.expectApproxEqAbs(@as(f32, 85.0), off_s.temp_c, 0.15);
    try std.testing.expectApproxEqAbs(@as(f32, 93.0), off_s.boiler_temp_c, 0.15);

    // Open RTD (0x7FFF -> MSB=0xFF, LSB=0xFE, fault_reg=0x80).
    const open_res = dec.decode(0xFF, 0xFE, Max31865FaultBits.rtd_high_thresh);
    try std.testing.expectEqual(RtdFaultKind.open, open_res.fault);

    // Shorted RTD (0x0000).
    const short_res = dec.decode(0x00, 0x00, 0x00);
    try std.testing.expectEqual(RtdFaultKind.short, short_res.fault);

    // Out-of-range over-temp (185 C -> ~1700 Ohm < 2000 Ohm) WITH rtd_high_thresh set
    // MUST classify as `.out_of_range`, NOT `.open`!
    const r185 = celsiusToRtdOhm(185.0, 1000.0);
    const adc185: u16 = @intFromFloat(@round((r185 / 4020.0) * 32768.0));
    const w185: u16 = adc185 << 1;
    const oor_res = dec.decode(@intCast(w185 >> 8), @intCast(w185 & 0xFF), Max31865FaultBits.rtd_high_thresh);
    try std.testing.expectEqual(RtdFaultKind.out_of_range, oor_res.fault);

    // 3 consecutive all-0xFF SPI reads flag spi_transient_err on ticks 1-2, then latch spi_fail.
    const t1 = dec.decode(0xFF, 0xFF, 0xFF);
    try std.testing.expectEqual(RtdFaultKind.none, t1.fault);
    try std.testing.expect(t1.spi_transient_err);
    const t2 = dec.decode(0xFF, 0xFF, 0xFF);
    try std.testing.expectEqual(RtdFaultKind.none, t2.fault);
    try std.testing.expect(t2.spi_transient_err);
    const t3 = dec.decode(0xFF, 0xFF, 0xFF);
    try std.testing.expectEqual(RtdFaultKind.spi_fail, t3.fault);
}

test "PressureFilter converts 0-16 bar, supports AN001 ratiometric scaling, and checks AN002 NTC" {
    var pf = PressureFilter.init(.{});

    // 9.0 bar -> 410 + (9/16) * (3686 - 410) = 2253 counts.
    var s: PressureSample = .{};
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        s = pf.update(2253);
    }
    try std.testing.expect(!s.fault);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), s.filtered_bar, 0.05);

    // Single 15 bar pulsation spike rejected by 3-sample median.
    const spiked = pf.update(3481);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), spiked.filtered_bar, 0.05);

    // Ratiometric AN001 compensation: 5.0 V rail through 0.5x divider -> 2.5 V / 3.3 V * 4095 = 3102 counts.
    pf.reset();
    // If 5 V rail droops 5% to 4.75 V (2947 counts), AN000 also droops 5% (2140 counts),
    // yet ratiometric compensation recovers ~9.0 bar!
    const rat = pf.updateRatiometric(2140, 2947);
    try std.testing.expect(!rat.fault);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), rat.instant_bar, 0.10);

    // Out-of-band 5 V rail (3.5 V = 2171 counts) faults cleanly after debounce.
    _ = pf.updateRatiometric(2253, 2171);
    _ = pf.updateRatiometric(2253, 2171);
    try std.testing.expect(pf.updateRatiometric(2253, 2171).fault);

    // AN002 BOARD_NTC helper: midpoint 2048 -> 25 C (safe); hot ~645 counts -> > 75 C (over_temp).
    const ntc_room = evaluateBoardNtc(2048, .{});
    try std.testing.expect(!ntc_room.sensor_fault);
    try std.testing.expect(!ntc_room.over_temp);
    try std.testing.expectApproxEqAbs(@as(f32, 25.0), ntc_room.temp_c, 0.5);

    const ntc_hot = evaluateBoardNtc(450, .{});
    try std.testing.expect(!ntc_hot.sensor_fault);
    try std.testing.expect(ntc_hot.over_temp);
    try std.testing.expect(ntc_hot.temp_c > 75.0);
}

test "MAX31865 config frame encodes 2/3/4-wire, 50/60 Hz notch, and fault clear" {
    const f60 = buildMax31865ConfigFrame(.{}, false);
    try std.testing.expectEqual(@as(u8, 0x80), f60[0]);
    try std.testing.expectEqual(Max31865CfgBits.vbias_on | Max31865CfgBits.conv_auto, f60[1]);

    const f50_3w = buildMax31865ConfigFrame(.{ .three_wire = true, .filter_50hz = true }, true);
    try std.testing.expectEqual(@as(u8, 0x80), f50_3w[0]);
    try std.testing.expectEqual(
        Max31865CfgBits.vbias_on | Max31865CfgBits.conv_auto |
            Max31865CfgBits.three_wire | Max31865CfgBits.fault_clear | Max31865CfgBits.filter_50hz,
        f50_3w[1],
    );
}

test "PressureFilter detects short-to-Vdd over-range and recovers on valid reads" {
    var pf = PressureFilter.init(.{});
    try std.testing.expect(!pf.update(4095).fault);
    try std.testing.expect(!pf.update(4095).fault);
    try std.testing.expect(pf.update(4095).fault);

    // Valid 0 bar reading (410 counts) clears fault cleanly.
    const ok = pf.update(410);
    try std.testing.expect(!ok.fault);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), ok.instant_bar, 0.01);
}
