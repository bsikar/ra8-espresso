//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap deterministic sensor decoding and filtering for RA8D2 Cortex-M33:
//!   - MAX31865 PT1000 RTD (Callendar-Van Dusen math delegated to `fw_drv_ext.max31865`,
//!     R_ref = 4.02 kOhm 0.1% BOM, fault classification & transient SPI glitch debounce)
//!   - ADC_B ratiometric 0-16 bar pressure transducer (`P000/AN000`, `10.0k / 15.0k` 0.1%
//!     divider = `0.6000x` -> `372..3350` 12-bit counts across `0..16 bar`, `2048` @ 9 bar)
//!   - Optional `P001/AN001` (`VREF_5V_DIV_ADC`, `10k/10k` = `0.50x`) ratiometric compensation
//!   - `P002/AN002` (`BOARD_NTC`) HV relay/SSR ambient board thermistor check (75 C limit)

const std = @import("std");
const fw_drv_ext = @import("fw_drv_ext");

const ext_rtd = fw_drv_ext.max31865;

/// MAX31865 Fault Status Register (0x07) bit masks (re-exported from `fw_drv_ext.max31865`).
pub const Max31865FaultBits = struct {
    pub const rtd_high_thresh: u8 = ext_rtd.FaultBits.rtd_high_thresh;
    pub const rtd_low_thresh: u8 = ext_rtd.FaultBits.rtd_low_thresh;
    pub const refin_low: u8 = ext_rtd.FaultBits.refin_low;
    pub const refin_high: u8 = ext_rtd.FaultBits.refin_high;
    pub const rtdin_low: u8 = ext_rtd.FaultBits.rtdin_low;
    pub const over_under_volt: u8 = ext_rtd.FaultBits.over_under_volt;
};

pub const RtdFaultKind = enum(u8) {
    none = 0,
    open = 1,
    short = 2,
    out_of_range = 3,
    spi_fail = 4,
};

pub const Max31865Config = RtdConfig;
pub const RtdConfig = struct {
    r0_ohm: f32 = 1000.0,
    /// Precision 4.02 kOhm 0.1% reference resistor on BOM (matches `gaggia_e24.profile.rtd_r_ref_ohm`).
    r_ref_ohm: f32 = 4020.0,
    /// Sensor-to-grouphead brew temperature offset (degC, clamped to [-15.0, +25.0]).
    brew_temp_offset_c: f32 = 0.0,
    open_ohm_thresh: f32 = 2000.0,
    short_ohm_thresh: f32 = 800.0,
    min_valid_temp_c: f32 = -10.0,
    max_valid_temp_c: f32 = 180.0,
    /// Consecutive invalid SPI bus frames (0xFF/0xFF/0xFF) before latching `.spi_fail`.
    max_spi_err_streak: u8 = 3,

    pub fn clampedBrewTempOffset(self: RtdConfig) f32 {
        return std.math.clamp(self.brew_temp_offset_c, -15.0, 25.0);
    }
};

pub const RtdSample = struct {
    temp_c: f32 = 0.0,
    boiler_temp_c: f32 = 0.0,
    resistance_ohm: f32 = 0.0,
    raw_adc_15: u15 = 0,
    hw_fault_reg: u8 = 0,
    fault: RtdFaultKind = .none,
    spi_transient_err: bool = false,
};

/// IEC 60751 Callendar-Van Dusen conversion from RTD resistance to Celsius (`fw_drv_ext.max31865`).
pub fn rtdOhmToCelsius(r_ohm: f32, r0_ohm: f32) f32 {
    return ext_rtd.rtdOhmToCelsius(r_ohm, r0_ohm);
}

/// Forward IEC 60751 Callendar-Van Dusen resistance for a given Celsius temperature (`fw_drv_ext.max31865`).
pub fn celsiusToRtdOhm(temp_c: f32, r0_ohm: f32) f32 {
    return ext_rtd.celsiusToRtdOhm(temp_c, r0_ohm);
}

/// Zero-heap MAX31865 RTD frame decoder backed by `fw_drv_ext.max31865`.
pub const Max31865Decoder = struct {
    cfg: RtdConfig = .{},
    consecutive_spi_errs: u8 = 0,
    last_good_boiler_temp_c: f32 = 25.0,
    last_good_temp_c: f32 = 25.0,
    has_good_sample: bool = false,

    pub fn init(cfg: RtdConfig) Max31865Decoder {
        return .{ .cfg = cfg };
    }

    pub fn recordSpiError(self: *Max31865Decoder) RtdSample {
        if (self.consecutive_spi_errs < 255) {
            self.consecutive_spi_errs += 1;
        }
        const latched = self.consecutive_spi_errs >= self.cfg.max_spi_err_streak;
        return .{
            .temp_c = if (self.has_good_sample) self.last_good_temp_c else 0.0,
            .boiler_temp_c = if (self.has_good_sample) self.last_good_boiler_temp_c else 0.0,
            .resistance_ohm = 0.0,
            .raw_adc_15 = 0,
            .hw_fault_reg = 0xFF,
            .fault = if (latched) .spi_fail else .none,
            .spi_transient_err = !latched,
        };
    }

    pub fn decode(self: *Max31865Decoder, rtd_msb: u8, rtd_lsb: u8, fault_reg: u8) RtdSample {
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

        if (adc_15 >= 0x7FF0 or
            r_ohm >= self.cfg.open_ohm_thresh or
            (fault_reg & (Max31865FaultBits.refin_high | Max31865FaultBits.refin_low)) != 0)
        {
            out.fault = .open;
            return out;
        }

        if (adc_15 <= 0x0010 or
            r_ohm <= self.cfg.short_ohm_thresh or
            (fault_reg & Max31865FaultBits.rtdin_low) != 0)
        {
            out.fault = .short;
            return out;
        }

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
/// Hardware scaling (RA8FW-2707, `espresso_hv_bom.csv` R222/R223 & `specs/pinmux.json`):
///   The 0-16 bar pressure transducer is powered from `5.0 V` and outputs `0.5 V .. 4.5 V`
///   (10% .. 90% of Vcc). Because RA8D2 `ADC_B` operates at `Vref = 3.3 V`, the HV board
///   uses `R222 = 10.0 kOhm 0.1%` / `R223 = 15.0 kOhm 0.1%` (`15 / 25 = 0.6000x`) scaling
///   `0.5 V .. 4.5 V` to `0.300 V .. 2.700 V` (`372 .. 3350` 12-bit counts; `2048` @ 9.0 bar).
///   Optional `P001/AN001` (`VREF_5V_DIV_ADC`) monitors the `5.0 V` rail through a `10k / 10k`
///   (`0.50x`) divider for ratiometric supply-drift compensation via `updateRatiometric()`.
pub const PressureConfig = struct {
    adc_full_scale: u16 = 4095,
    /// `0.5 V * 0.6000 / 3.3 V * 4095 = 372.27 -> 372` counts at 0.0 bar.
    zero_bar_counts: u16 = 372,
    /// `4.5 V * 0.6000 / 3.3 V * 4095 = 3350.45 -> 3350` counts at 16.0 bar.
    full_bar_counts: u16 = 3350,
    /// Wire-break under-range threshold (< 0.145 V) and short-to-Vdd threshold (> 3.06 V).
    min_valid_counts: u16 = 180,
    max_valid_counts: u16 = 3800,
    full_scale_bar: f32 = 16.0,
    /// Analog divider ratio on AN000 (`R222 = 10.0k` / `R223 = 15.0k` -> `15 / 25 = 0.6000x`).
    an000_divider_ratio: f32 = 15.0 / 25.0,
    /// ADC_B reference voltage (V) and nominal transducer supply rail (V).
    adc_vref_v: f32 = 3.3,
    sensor_vcc_nominal_v: f32 = 5.0,
    /// Divider ratio on AN001 (`VREF_5V_DIV_ADC`, `10k / 10k` = `0.50x`).
    an001_vref_divider_ratio: f32 = 0.5,
    /// Acceptable 5 V transducer rail window (V) when using `updateRatiometric()`.
    vref_5v_min_v: f32 = 4.5,
    vref_5v_max_v: f32 = 5.5,
    /// First-order EMA smoothing factor (0..1]; 0.25 suppresses 60 Hz ULKA ripple.
    ema_alpha: f32 = 0.25,
    /// Consecutive out-of-range ADC reads required to latch sensor wire fault.
    fault_debounce_samples: u8 = 3,

    /// Compute the ideal 12-bit ADC count for `bar` using the physical `10k/15k` divider chain.
    pub fn expectedCountsForBar(self: PressureConfig, bar: f32) u16 {
        const clamped = std.math.clamp(bar, 0.0, self.full_scale_bar);
        const v_sensor = self.sensor_vcc_nominal_v * (0.1 + 0.8 * (clamped / self.full_scale_bar));
        const v_adc = v_sensor * self.an000_divider_ratio;
        const counts = (v_adc / self.adc_vref_v) * @as(f32, @floatFromInt(self.adc_full_scale));
        return @intFromFloat(@round(std.math.clamp(counts, 0.0, @as(f32, @floatFromInt(self.adc_full_scale)))));
    }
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

    const r93 = celsiusToRtdOhm(93.0, 1000.0);
    const adc15: u16 = @intFromFloat(@round((r93 / 4020.0) * 32768.0));
    const word: u16 = adc15 << 1;
    const good = dec.decode(@intCast(word >> 8), @intCast(word & 0xFF), 0x00);
    try std.testing.expectEqual(RtdFaultKind.none, good.fault);
    try std.testing.expect(!good.spi_transient_err);
    try std.testing.expectApproxEqAbs(@as(f32, 93.0), good.temp_c, 0.15);
    try std.testing.expectApproxEqAbs(@as(f32, 93.0), good.boiler_temp_c, 0.15);

    var dec_off = Max31865Decoder.init(.{ .brew_temp_offset_c = 8.0 });
    const off_s = dec_off.decode(@intCast(word >> 8), @intCast(word & 0xFF), 0x00);
    try std.testing.expectApproxEqAbs(@as(f32, 85.0), off_s.temp_c, 0.15);
    try std.testing.expectApproxEqAbs(@as(f32, 93.0), off_s.boiler_temp_c, 0.15);

    const open_res = dec.decode(0xFF, 0xFE, Max31865FaultBits.rtd_high_thresh);
    try std.testing.expectEqual(RtdFaultKind.open, open_res.fault);

    const short_res = dec.decode(0x00, 0x00, 0x00);
    try std.testing.expectEqual(RtdFaultKind.short, short_res.fault);

    const r185 = celsiusToRtdOhm(185.0, 1000.0);
    const adc185: u16 = @intFromFloat(@round((r185 / 4020.0) * 32768.0));
    const w185: u16 = adc185 << 1;
    const oor_res = dec.decode(@intCast(w185 >> 8), @intCast(w185 & 0xFF), Max31865FaultBits.rtd_high_thresh);
    try std.testing.expectEqual(RtdFaultKind.out_of_range, oor_res.fault);

    const t1 = dec.decode(0xFF, 0xFF, 0xFF);
    try std.testing.expectEqual(RtdFaultKind.none, t1.fault);
    try std.testing.expect(t1.spi_transient_err);
    const t2 = dec.decode(0xFF, 0xFF, 0xFF);
    try std.testing.expectEqual(RtdFaultKind.none, t2.fault);
    try std.testing.expect(t2.spi_transient_err);
    const t3 = dec.decode(0xFF, 0xFF, 0xFF);
    try std.testing.expectEqual(RtdFaultKind.spi_fail, t3.fault);
}

test "PressureFilter converts 0-16 bar with 10k/15k (0.6000) divider, supports AN001 ratiometric scaling, and checks AN002 NTC" {
    var pf = PressureFilter.init(.{});
    try std.testing.expectApproxEqAbs(@as(f32, 0.6000), pf.cfg.an000_divider_ratio, 1e-6);
    try std.testing.expectEqual(@as(u16, 372), pf.cfg.expectedCountsForBar(0.0));
    try std.testing.expectEqual(@as(u16, 2048), pf.cfg.expectedCountsForBar(9.0));
    try std.testing.expectEqual(@as(u16, 3350), pf.cfg.expectedCountsForBar(16.0));

    // 9.0 bar -> 2048 counts (1.650 V / 3.3 V * 4095).
    var s: PressureSample = .{};
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        s = pf.update(2048);
    }
    try std.testing.expect(!s.fault);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), s.filtered_bar, 0.05);

    // Single 15 bar pulsation spike rejected by 3-sample median.
    const spiked = pf.update(pf.cfg.expectedCountsForBar(15.0));
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), spiked.filtered_bar, 0.05);

    // Ratiometric AN001 compensation: if 5 V rail droops 5% to 4.75 V (2947 counts),
    // AN000 also droops 5% (1945 counts), yet ratiometric compensation recovers ~9.0 bar.
    pf.reset();
    const rat = pf.updateRatiometric(1945, 2947);
    try std.testing.expect(!rat.fault);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), rat.instant_bar, 0.10);

    // Out-of-band 5 V rail (3.5 V = 2171 counts) faults cleanly after debounce.
    _ = pf.updateRatiometric(2048, 2171);
    _ = pf.updateRatiometric(2048, 2171);
    try std.testing.expect(pf.updateRatiometric(2048, 2171).fault);

    // AN002 BOARD_NTC helper: midpoint 2048 -> 25 C (safe); hot 460 counts (~80 C) -> > 75 C (over_temp).
    const ntc_room = evaluateBoardNtc(2048, .{});
    try std.testing.expect(!ntc_room.sensor_fault);
    try std.testing.expect(!ntc_room.over_temp);
    try std.testing.expectApproxEqAbs(@as(f32, 25.0), ntc_room.temp_c, 0.5);

    const ntc_hot = evaluateBoardNtc(460, .{});
    try std.testing.expect(!ntc_hot.sensor_fault);
    try std.testing.expect(ntc_hot.over_temp);
    try std.testing.expect(ntc_hot.temp_c > 75.0);

    try std.testing.expect(evaluateBoardNtc(10, .{}).sensor_fault);
    try std.testing.expect(evaluateBoardNtc(4090, .{}).sensor_fault);
}

test "PressureFilter debounces wire-break and short-to-Vdd faults" {
    var pf = PressureFilter.init(.{});

    // Two transient low readings should not immediately latch fault (debounce = 3).
    try std.testing.expect(!pf.update(50).fault);
    try std.testing.expect(!pf.update(50).fault);
    try std.testing.expect(pf.update(50).fault);

    // Short to Vdd (4095) also trips fault.
    pf.reset();
    _ = pf.update(4095);
    _ = pf.update(4095);
    try std.testing.expect(pf.update(4095).fault);

    // Valid 0 bar reading (372 counts) clears fault cleanly.
    const ok = pf.update(372);
    try std.testing.expect(!ok.fault);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), ok.instant_bar, 0.05);
}
