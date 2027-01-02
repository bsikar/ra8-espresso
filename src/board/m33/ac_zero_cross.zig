//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap deterministic AC zero-cross tracker and actuator modulators for
//! 120 V / 60 Hz (and configurable 230 V / 50 Hz) mains control on RA8D2 Cortex-M33.
//! Delegates core full-cycle Bresenham modulation and zero-cross primitives to
//! `fw_drv_ext.ac_zero_cross` while wrapping PRIMASK critical sections for M33 ISR safety.

const std = @import("std");
const fw_drv_ext = @import("fw_drv_ext");
const safety = @import("safety.zig");

const ext_ac = fw_drv_ext.ac_zero_cross;

pub const max_duty_permille: u16 = ext_ac.max_duty_permille;

/// Integer full-cycle Bresenham / sigma-delta modulator (`fw_drv_ext.ac_zero_cross`).
pub const FullCycleBresenham = ext_ac.FullCycleBresenham;

/// Snapshot of zero-cross health returned by polling / ISR checks (`fw_drv_ext.ac_zero_cross`).
pub const ZeroCrossStatus = ext_ac.ZeroCrossStatus;

/// Pump drive mode: stock ULKA vibratory PSM or optional 24 V BLDC PWM.
pub const PumpMode = enum(u8) {
    ulka_psm = 0,
    bldc_pwm = 1,
};

/// Configuration for H11AA1 zero-cross tracking and optional BLDC tachometer.
pub const AcConfig = struct {
    nominal_hz: u16 = 60,
    min_half_cycle_us: u32 = 5_000,
    max_half_cycle_us: u32 = 12_500,
    missing_timeout_us: u32 = 35_000,
    min_freq_hz_x10: u16 = 450,
    max_freq_hz_x10: u16 = 650,
    pump_mode: PumpMode = .ulka_psm,
    bldc_tach_ppr: u16 = 2,
    bldc_stall_duty_min: u16 = 150,
    bldc_stall_timeout_us: u32 = 500_000,

    pub fn forMainsHz(hz: u16) AcConfig {
        const base = ext_ac.AcConfig.forMainsHz(hz);
        return .{
            .nominal_hz = base.nominal_hz,
            .min_half_cycle_us = base.min_half_cycle_us,
            .max_half_cycle_us = base.max_half_cycle_us,
            .missing_timeout_us = base.missing_timeout_us,
            .min_freq_hz_x10 = base.min_freq_hz_x10,
            .max_freq_hz_x10 = base.max_freq_hz_x10,
        };
    }

    pub fn toExtConfig(self: AcConfig) ext_ac.AcConfig {
        return .{
            .nominal_hz = self.nominal_hz,
            .min_half_cycle_us = self.min_half_cycle_us,
            .max_half_cycle_us = self.max_half_cycle_us,
            .missing_timeout_us = self.missing_timeout_us,
            .min_freq_hz_x10 = self.min_freq_hz_x10,
            .max_freq_hz_x10 = self.max_freq_hz_x10,
            .pump_mode = if (self.pump_mode == .bldc_pwm) .bldc_pwm else .triac_psm,
            .bldc_tach_ppr = self.bldc_tach_ppr,
            .bldc_stall_duty_min = self.bldc_stall_duty_min,
            .bldc_stall_timeout_us = self.bldc_stall_timeout_us,
        };
    }

    pub fn effectiveMissingTimeoutUs(self: AcConfig) u32 {
        return self.toExtConfig().effectiveMissingTimeoutUs();
    }
};

/// Immediate actuator command outputs applied on every zero-cross or control tick.
pub const ActuatorOutputs = struct {
    safety_relay_closed: bool = false,
    boiler_ssr_on: bool = false,
    ulka_triac_on: bool = false,
    solenoid_open: bool = false,
    bldc_pwm_permille: u16 = 0,
};

/// Optional 24 V BLDC PWM + tachometer stall detector backed by `fw_drv_ext.ac_zero_cross.BldcController`.
pub const BldcController = struct {
    inner: ext_ac.BldcController = .{},
    commanded_permille: u16 = 0,
    rpm: u16 = 0,
    stalled: bool = false,

    pub fn reset(self: *BldcController) void {
        self.inner.reset();
        self.commanded_permille = 0;
        self.rpm = 0;
        self.stalled = false;
    }

    pub fn setDuty(self: *BldcController, duty_permille: u16, now_us: u32, cfg: AcConfig) void {
        self.inner.setDuty(duty_permille, now_us, cfg.toExtConfig());
        self.commanded_permille = self.inner.commanded_permille;
        self.rpm = self.inner.rpm;
        self.stalled = self.inner.stalled;
    }

    pub fn onTachPulseIsr(self: *BldcController, now_us: u32, cfg: AcConfig) void {
        const cs = safety.CriticalSection.enter();
        defer cs.exit();
        self.inner.onTachPulseIsr(now_us, cfg.toExtConfig());
        self.rpm = self.inner.rpm;
        self.stalled = self.inner.stalled;
    }

    pub fn poll(self: *BldcController, now_us: u32, cfg: AcConfig) bool {
        const cs = safety.CriticalSection.enter();
        defer cs.exit();
        const stalled = self.inner.poll(now_us, cfg.toExtConfig());
        self.rpm = self.inner.rpm;
        self.stalled = stalled;
        return stalled;
    }
};

/// Combined zero-cross ISR handler and deterministic actuator engine wrapping `fw_drv_ext.ac_zero_cross.AcActuatorEngine`.
pub const AcActuatorEngine = struct {
    cfg: AcConfig = .{},
    inner: ext_ac.AcActuatorEngine = .{},
    bldc: BldcController = .{},
    freq_hz_x10: u16 = 0,
    outputs: ActuatorOutputs = .{},

    pub fn init(cfg: AcConfig) AcActuatorEngine {
        return .{
            .cfg = cfg,
            .inner = ext_ac.AcActuatorEngine.init(cfg.toExtConfig()),
        };
    }

    fn syncOutputs(self: *AcActuatorEngine, ext_out: ext_ac.ActuatorOutputs) ActuatorOutputs {
        self.outputs = .{
            .safety_relay_closed = ext_out.safety_relay_closed,
            .boiler_ssr_on = ext_out.primary_ssr_on,
            .ulka_triac_on = ext_out.aux_triac_on,
            .solenoid_open = ext_out.solenoid_open,
            .bldc_pwm_permille = ext_out.bldc_pwm_permille,
        };
        self.bldc.inner = self.inner.bldc;
        self.bldc.commanded_permille = self.inner.bldc.commanded_permille;
        self.bldc.rpm = self.inner.bldc.rpm;
        self.bldc.stalled = self.inner.bldc.stalled;
        self.freq_hz_x10 = self.inner.freq_hz_x10;
        return self.outputs;
    }

    pub fn forceSafeState(self: *AcActuatorEngine) ActuatorOutputs {
        const cs = safety.CriticalSection.enter();
        defer cs.exit();
        return self.syncOutputs(self.inner.forceSafeState());
    }

    pub fn setCommands(
        self: *AcActuatorEngine,
        now_us: u32,
        safe_allow: bool,
        relay_closed: bool,
        boiler_duty_permille: u16,
        pump_duty_permille: u16,
        solenoid_open: bool,
    ) ActuatorOutputs {
        const cs = safety.CriticalSection.enter();
        defer cs.exit();
        self.inner.cfg = self.cfg.toExtConfig();
        return self.syncOutputs(self.inner.setCommands(
            now_us,
            safe_allow,
            relay_closed,
            boiler_duty_permille,
            pump_duty_permille,
            solenoid_open,
        ));
    }

    pub fn onZeroCrossIsr(self: *AcActuatorEngine, now_us: u32, safe_allow: bool) ActuatorOutputs {
        const cs = safety.CriticalSection.enter();
        defer cs.exit();
        self.inner.cfg = self.cfg.toExtConfig();
        return self.syncOutputs(self.inner.onZeroCrossIsr(now_us, safe_allow));
    }

    pub fn pollHealth(self: *AcActuatorEngine, now_us: u32) ZeroCrossStatus {
        const cs = safety.CriticalSection.enter();
        defer cs.exit();
        self.inner.cfg = self.cfg.toExtConfig();
        const st = self.inner.pollHealth(now_us);
        _ = self.syncOutputs(self.inner.outputs);
        return st;
    }

    pub fn onBldcTachIsr(self: *AcActuatorEngine, now_us: u32) void {
        const cs = safety.CriticalSection.enter();
        defer cs.exit();
        self.inner.cfg = self.cfg.toExtConfig();
        self.inner.bldc.onTachPulseIsr(now_us, self.cfg.toExtConfig());
        _ = self.syncOutputs(self.inner.outputs);
    }

    pub fn isBldcStalled(self: *AcActuatorEngine, now_us: u32) bool {
        const cs = safety.CriticalSection.enter();
        defer cs.exit();
        self.inner.cfg = self.cfg.toExtConfig();
        const stalled = self.inner.bldc.poll(now_us, self.cfg.toExtConfig());
        _ = self.syncOutputs(self.inner.outputs);
        return stalled;
    }
};

test "FullCycleBresenham produces exact average duty with zero DC bias" {
    var mod = FullCycleBresenham{};
    mod.setDuty(250);
    var on_count: u32 = 0;
    for (0..60) |_| {
        if (mod.stepFullCycle()) on_count += 1;
    }
    try std.testing.expectEqual(@as(u32, 15), on_count);

    mod.reset();
    mod.setDuty(1000);
    try std.testing.expect(mod.stepFullCycle());
    mod.setDuty(0);
    try std.testing.expect(!mod.stepFullCycle());
}

test "AcActuatorEngine locks 60Hz ZCD, detects mains loss, and forces safe state on fault" {
    var eng = AcActuatorEngine.init(AcConfig.forMainsHz(60));
    _ = eng.setCommands(0, true, true, 500, 1000, true);

    var t_us: u32 = 0;
    var on_cycles: u32 = 0;
    for (0..20) |_| {
        t_us += 8_333;
        const out = eng.onZeroCrossIsr(t_us, true);
        if (out.boiler_ssr_on) on_cycles += 1;
    }
    const st = eng.pollHealth(t_us + 2_000);
    try std.testing.expect(st.locked);
    try std.testing.expect(!st.missing);
    try std.testing.expect(!st.freq_oor);
    try std.testing.expect(on_cycles > 0);

    // Drop ZCD past missing timeout -> safe state forced.
    const lost = eng.pollHealth(t_us + 50_000);
    try std.testing.expect(lost.missing);
    try std.testing.expect(!eng.outputs.boiler_ssr_on);
    try std.testing.expect(!eng.outputs.safety_relay_closed);
}

test "AcActuatorEngine supports 50Hz mains and BLDC stall detection" {
    var cfg = AcConfig.forMainsHz(50);
    cfg.pump_mode = .bldc_pwm;
    var eng = AcActuatorEngine.init(cfg);
    _ = eng.setCommands(0, true, true, 0, 500, false);

    var t_us: u32 = 0;
    for (0..6) |_| {
        t_us += 10_000;
        _ = eng.onZeroCrossIsr(t_us, true);
    }
    const st = eng.pollHealth(t_us + 40_000);
    try std.testing.expect(!st.missing);
    try std.testing.expect(st.locked);

    try std.testing.expect(!eng.isBldcStalled(200_000));
    try std.testing.expect(eng.isBldcStalled(700_000));
    eng.onBldcTachIsr(710_000);
    eng.onBldcTachIsr(725_000);
    try std.testing.expect(!eng.isBldcStalled(730_000));
    try std.testing.expect(eng.bldc.rpm > 0);
}
