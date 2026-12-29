//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! End-to-end safety verification suite for RA8D2 Cortex-M33 espresso safety core
//! (`RA8FW-2083`). Covers all mandatory fault paths and hardware safety invariants:
//!   - PT1000 RTD open, short, and SPI faults
//!   - Missing 60 Hz zero-cross
//!   - Thermal-slope dT/dt dry-fire hard fault latch (non-clearable over IPC)
//!   - IEC 60335-1 power-on latched Brew switch rejection (6:00 AM scheduled wake)
//!   - M85 UI hang / reboot fallback to House Default 93 C / 9 bar shot
//!   - Standby 16 A mechanical safety relay physically OPEN + 45 min auto-sleep
//!   - Zero-DC-bias full-cycle Bresenham modulation across heater SSR and ULKA PSM

const std = @import("std");
const m33 = @import("m33");

const ac_zero_cross = m33.ac_zero_cross;
const sensors = m33.sensors;
const switches = m33.switches;
const pid = m33.pid;
const rtc_schedule = m33.rtc_schedule;
const ipc = m33.ipc;
const ra8d2_hw = m33.ra8d2_hw;

const TestRig = struct {
    temp_c: f32 = 93.0,
    rtd_open: bool = false,
    rtd_short: bool = false,
    rtd_spi_err: bool = false,
    pressure_adc: u16 = 2253, // ~9.0 bar ratiometric
    sw: switches.RawSwitchLevels = .{ .power = true, .brew = false, .steam = false },
    rtc_now: rtc_schedule.RtcDatetime = .{
        .year = 2026,
        .month = 12,
        .day = 29,
        .weekday = 2,
        .hour = 5,
        .minute = 59,
        .second = 0,
    },
    last_out: ac_zero_cross.ActuatorOutputs = .{},
    iwdt_feeds: u32 = 0,
    tps_strobes: u32 = 0,
    poeg_shutoff: bool = false,
    mram_saves: u32 = 0,

    fn ops(self: *TestRig) ra8d2_hw.HardwareOps {
        return .{
            .ctx = self,
            .read_max31865 = &readMax,
            .read_pressure_adc = &readPress,
            .read_switches = &readSw,
            .apply_actuators = &applyAct,
            .refresh_iwdt = &refreshIwdt,
            .strobe_tps3823_wdi = &strobeTps,
            .set_poeg_shutoff = &setPoeg,
            .read_rtc = &readRtc,
            .write_rtc = &writeRtc,
            .program_rtc_alarm = &progAlarm,
            .save_mram_schedule = &saveMram,
        };
    }

    fn readMax(ctx: *anyopaque) ra8d2_hw.Max31865Raw {
        const self: *TestRig = @ptrCast(@alignCast(ctx));
        if (self.rtd_spi_err) return .{ .rtd_msb = 0, .rtd_lsb = 0, .fault_reg = 0, .spi_ok = false };
        if (self.rtd_open) return .{ .rtd_msb = 0xFF, .rtd_lsb = 0xFE, .fault_reg = sensors.Max31865FaultBits.rtd_high_thresh };
        if (self.rtd_short) return .{ .rtd_msb = 0x00, .rtd_lsb = 0x00, .fault_reg = 0x00 };
        const r = sensors.celsiusToRtdOhm(self.temp_c, 1000.0);
        const adc15: u16 = @intFromFloat(@round((r / 4300.0) * 32768.0));
        const word: u16 = adc15 << 1;
        return .{ .rtd_msb = @intCast(word >> 8), .rtd_lsb = @intCast(word & 0xFF), .fault_reg = 0 };
    }

    fn readPress(ctx: *anyopaque) u16 {
        const self: *TestRig = @ptrCast(@alignCast(ctx));
        return self.pressure_adc;
    }

    fn readSw(ctx: *anyopaque) switches.RawSwitchLevels {
        const self: *TestRig = @ptrCast(@alignCast(ctx));
        return self.sw;
    }

    fn applyAct(ctx: *anyopaque, out: ac_zero_cross.ActuatorOutputs) void {
        const self: *TestRig = @ptrCast(@alignCast(ctx));
        self.last_out = out;
    }

    fn refreshIwdt(ctx: *anyopaque) void {
        const self: *TestRig = @ptrCast(@alignCast(ctx));
        self.iwdt_feeds += 1;
    }

    fn strobeTps(ctx: *anyopaque) void {
        const self: *TestRig = @ptrCast(@alignCast(ctx));
        self.tps_strobes += 1;
    }

    fn setPoeg(ctx: *anyopaque, shutoff: bool) void {
        const self: *TestRig = @ptrCast(@alignCast(ctx));
        self.poeg_shutoff = shutoff;
    }

    fn readRtc(ctx: *anyopaque) rtc_schedule.RtcDatetime {
        const self: *TestRig = @ptrCast(@alignCast(ctx));
        return self.rtc_now;
    }

    fn writeRtc(ctx: *anyopaque, dt: rtc_schedule.RtcDatetime) void {
        const self: *TestRig = @ptrCast(@alignCast(ctx));
        self.rtc_now = dt;
    }

    fn progAlarm(_: *anyopaque, _: ?rtc_schedule.NextAlarm) void {}

    fn saveMram(ctx: *anyopaque, _: rtc_schedule.MramScheduleRecord) void {
        const self: *TestRig = @ptrCast(@alignCast(ctx));
        self.mram_saves += 1;
    }
};

fn pumpZeroCross(ctrl: *m33.EspressoM33Controller, hw: ra8d2_hw.HardwareOps, start_us: u32, count: usize) u32 {
    var t_us = start_us;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = ctrl.onZeroCrossIsr(t_us, t_us / 1000, hw);
        t_us +%= 8_333;
    }
    return t_us;
}

fn step10ms(ctrl: *m33.EspressoM33Controller, hw: ra8d2_hw.HardwareOps, mb: *ipc.SharedMailbox, t_us: *u32) void {
    _ = ctrl.onZeroCrossIsr(t_us.*, t_us.* / 1000, hw);
    t_us.* +%= 8_333;
    _ = ctrl.stepControlTick(t_us.* / 1000, t_us.*, hw, mb);
}

fn expectSafeState(out: ac_zero_cross.ActuatorOutputs) !void {
    try std.testing.expect(!out.safety_relay_closed);
    try std.testing.expect(!out.boiler_ssr_on);
    try std.testing.expect(!out.ulka_triac_on);
    try std.testing.expect(!out.solenoid_open);
    try std.testing.expectEqual(@as(u16, 0), out.bldc_pwm_permille);
}

test "Safety E2E: PT1000 open, short, and SPI fault each force safe state and withhold TPS3823" {
    const FaultCase = enum { open, short, spi_err };
    inline for (.{ FaultCase.open, FaultCase.short, FaultCase.spi_err }) |fc| {
        var rig = TestRig{ .temp_c = 93.0, .sw = .{ .power = true } };
        var mb = ipc.SharedMailbox{};
        var ctrl = m33.EspressoM33Controller.init(.{}, rtc_schedule.MramScheduleRecord{}, 0, 1);
        defer ctrl.deinit();
        const hw = rig.ops();
        ctrl.start(hw, &mb);

        var t_us = pumpZeroCross(&ctrl, hw, 8_333, 6);
        step10ms(&ctrl, hw, &mb, &t_us);
        step10ms(&ctrl, hw, &mb, &t_us);
        rig.sw.brew = true;
        step10ms(&ctrl, hw, &mb, &t_us);
        step10ms(&ctrl, hw, &mb, &t_us);
        try std.testing.expectEqual(ipc.MachineMode.brewing, ctrl.mode);
        try std.testing.expect(rig.last_out.safety_relay_closed);

        switch (fc) {
            .open => rig.rtd_open = true,
            .short => rig.rtd_short = true,
            .spi_err => rig.rtd_spi_err = true,
        }
        // Step up to 4 ticks to clear consecutive SPI-error debounce (open/short trip on tick 1).
        var k: usize = 0;
        while (k < 4 and ctrl.mode != .fault) : (k += 1) {
            step10ms(&ctrl, hw, &mb, &t_us);
        }
        const strobes_at_fault = rig.tps_strobes;
        step10ms(&ctrl, hw, &mb, &t_us);

        try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
        try expectSafeState(rig.last_out);
        try std.testing.expect(rig.poeg_shutoff);
        try std.testing.expectEqual(strobes_at_fault, rig.tps_strobes);
    }
}

test "Safety E2E: Missing 60 Hz zero-cross opens 16 A safety relay" {
    var rig = TestRig{ .temp_c = 93.0, .sw = .{ .power = true } };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{}, rtc_schedule.MramScheduleRecord{}, 0, 1);
    defer ctrl.deinit();
    const hw = rig.ops();
    ctrl.start(hw, &mb);

    const t_us = pumpZeroCross(&ctrl, hw, 10_000, 10);
    const now_ms = t_us / 1000;
    _ = ctrl.stepControlTick(now_ms, t_us, hw, &mb);
    _ = ctrl.stepControlTick(now_ms + 10, t_us + 10_000, hw, &mb);
    try std.testing.expect(rig.last_out.safety_relay_closed);

    // Silence ZCD for >50 ms -> zero_cross_missing -> safe state.
    _ = ctrl.stepControlTick(now_ms + 80, t_us + 80_000, hw, &mb);
    try std.testing.expect(ctrl.faults.zero_cross_missing);
    try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
    try expectSafeState(rig.last_out);
    try std.testing.expect(rig.poeg_shutoff);
}

test "Safety E2E: Dry-fire dT/dt latches hard fault that cannot be cleared remotely over IPC" {
    var rig = TestRig{ .temp_c = 25.0, .sw = .{ .power = true } };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{ .use_wdt_supervisor = false }, rtc_schedule.MramScheduleRecord{}, 0, 1);
    const hw = rig.ops();
    ctrl.start(hw, &mb);

    var t_us: u32 = 10_000;
    var step: u32 = 0;
    while (step < 25) : (step += 1) {
        t_us = pumpZeroCross(&ctrl, hw, t_us, 12);
        rig.temp_c += 0.65; // ~6.5 C/s empty boiler thermal spike
        _ = ctrl.stepControlTick(t_us / 1000, t_us, hw, &mb);
        if (ctrl.faults.dry_fire_dt_dt) break;
    }

    try std.testing.expect(ctrl.faults.dry_fire_dt_dt);
    try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
    try expectSafeState(rig.last_out);

    // Remote M85 clear_faults MUST be rejected for hard-latched dry-fire.
    mb.writeCommand(.{
        .cmd_id = 1,
        .m85_heartbeat_ms = t_us / 1000,
        .cmd_type = @backingInt(ipc.CommandType.clear_faults),
    });
    t_us = pumpZeroCross(&ctrl, hw, t_us, 4);
    _ = ctrl.stepControlTick(t_us / 1000, t_us, hw, &mb);
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.AckStatus.rejected_interlock)), mb.ack.last_status);
    try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
}

test "Safety E2E: IEC 60335-1 rejects latched Brew switch on 6:00 AM scheduled wake until OFF->ON cycle" {
    var sched = rtc_schedule.MramScheduleRecord{};
    sched.days[2] = .{ .enabled = 1, .hour = 6, .minute = 0 }; // Tuesday 06:00
    sched.seal();

    var rig = TestRig{
        .temp_c = 93.0,
        .sw = .{ .power = false, .brew = true, .steam = false }, // Brew accidentally left ON overnight
        .rtc_now = .{ .year = 2026, .month = 12, .day = 29, .weekday = 2, .hour = 5, .minute = 59, .second = 50 },
    };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{ .use_wdt_supervisor = false }, sched, 0, 1);
    const hw = rig.ops();
    ctrl.start(hw, &mb);

    // In Standby before 06:00: 16 A safety relay MUST be physically OPEN.
    var t_us = pumpZeroCross(&ctrl, hw, 10_000, 10);
    _ = ctrl.stepControlTick(t_us / 1000, t_us, hw, &mb);
    try std.testing.expectEqual(ipc.MachineMode.standby, ctrl.mode);
    try expectSafeState(rig.last_out);

    // 06:00 scheduled wake fires with Brew still latched ON -> brew MUST be rejected.
    rig.rtc_now.hour = 6;
    rig.rtc_now.minute = 0;
    rig.rtc_now.second = 0;
    step10ms(&ctrl, hw, &mb, &t_us);
    step10ms(&ctrl, hw, &mb, &t_us);
    step10ms(&ctrl, hw, &mb, &t_us);

    try std.testing.expect(ctrl.faults.power_on_brew_latched);
    try std.testing.expect(ctrl.mode != .brewing);
    try std.testing.expect(!rig.last_out.ulka_triac_on);
    try std.testing.expect(!rig.last_out.solenoid_open);

    // User flips Brew OFF then ON -> clean edge arming permits shot.
    rig.sw.brew = false;
    step10ms(&ctrl, hw, &mb, &t_us);
    step10ms(&ctrl, hw, &mb, &t_us);
    try std.testing.expect(!ctrl.faults.power_on_brew_latched);

    rig.sw.brew = true;
    step10ms(&ctrl, hw, &mb, &t_us);
    step10ms(&ctrl, hw, &mb, &t_us);
    try std.testing.expectEqual(ipc.MachineMode.brewing, ctrl.mode);
}

test "Safety E2E: M85 UI hang falls back to House Default 93 C / 9 bar shot via physical switch" {
    var rig = TestRig{ .temp_c = 93.0, .sw = .{ .power = true } };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{ .use_wdt_supervisor = false }, rtc_schedule.MramScheduleRecord{}, 0, 1);
    const hw = rig.ops();
    ctrl.start(hw, &mb);

    // M85 boots and selects a custom profile (turbo), then hangs (stops updating heartbeat).
    mb.writeCommand(.{
        .cmd_id = 1,
        .m85_heartbeat_ms = 50,
        .cmd_type = @backingInt(ipc.CommandType.select_profile),
        .profile_id = @backingInt(pid.ProfileId.turbo),
    });
    var t_us = pumpZeroCross(&ctrl, hw, 10_000, 12);
    _ = ctrl.stepControlTick(100, t_us, hw, &mb);
    _ = ctrl.stepControlTick(110, t_us + 10_000, hw, &mb);
    try std.testing.expect(!ctrl.m85_hb.fallback_active);

    // Advance past 3000 ms M85 heartbeat timeout with frozen heartbeat.
    t_us = pumpZeroCross(&ctrl, hw, 3_500_000, 8);
    _ = ctrl.stepControlTick(3_600, t_us, hw, &mb);
    try std.testing.expect(ctrl.faults.m85_ui_timeout);
    try std.testing.expect(!ctrl.faults.hasCriticalFault());
    try std.testing.expect(ctrl.m85_hb.fallback_active);

    // Physical Brew switch still pulls a 93 C / 9 bar House Default shot.
    rig.sw.brew = true;
    _ = ctrl.stepControlTick(3_610, t_us + 10_000, hw, &mb);
    _ = ctrl.stepControlTick(3_620, t_us + 20_000, hw, &mb);
    try std.testing.expectEqual(ipc.MachineMode.brewing, ctrl.mode);
    try std.testing.expectApproxEqAbs(@as(f32, 93.0), ctrl.last_target_temp_c, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), ctrl.last_target_pressure_bar, 0.01);
    try std.testing.expect(rig.last_out.safety_relay_closed);
}

test "Safety E2E: Standby opens 16 A safety relay and auto-sleep enforces 45 min timeout" {
    var rig = TestRig{ .temp_c = 93.0, .sw = .{ .power = true } };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{ .use_wdt_supervisor = false }, rtc_schedule.MramScheduleRecord{}, 0, 1);
    const hw = rig.ops();
    ctrl.start(hw, &mb);

    var t_us = pumpZeroCross(&ctrl, hw, 10_000, 10);
    _ = ctrl.stepControlTick(100, t_us, hw, &mb);
    _ = ctrl.stepControlTick(110, t_us + 10_000, hw, &mb);
    try std.testing.expect(rig.last_out.safety_relay_closed);

    // After 45 minutes (2,700,000 ms) of idle -> auto-sleep forces Standby and opens 16 A relay.
    const after_45m_ms: u32 = 2_701_000;
    t_us = pumpZeroCross(&ctrl, hw, after_45m_ms * 1000, 6);
    _ = ctrl.stepControlTick(after_45m_ms + 60, t_us, hw, &mb);
    try std.testing.expectEqual(ipc.MachineMode.standby, ctrl.mode);
    try expectSafeState(rig.last_out);
}

test "Safety E2E: Full-cycle Bresenham boiler SSR and ULKA PSM maintain zero DC bias" {
    var eng = ac_zero_cross.AcActuatorEngine.init(.{});
    _ = eng.setCommands(0, true, true, 333, 617, true);

    var boiler_pos: i32 = 0;
    var boiler_neg: i32 = 0;
    var ulka_pos: i32 = 0;
    var ulka_neg: i32 = 0;
    var t_us: u32 = 10_000;

    // Warm up ZCD lock (first 4 half-cycles)
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        _ = eng.onZeroCrossIsr(t_us, true);
        t_us +%= 8_333;
    }

    var hc: usize = 0;
    while (hc < 600) : (hc += 1) {
        const out = eng.onZeroCrossIsr(t_us, true);
        t_us +%= 8_333;
        if ((hc & 1) == 0) {
            if (out.boiler_ssr_on) boiler_pos += 1;
            if (out.ulka_triac_on) ulka_pos += 1;
        } else {
            if (out.boiler_ssr_on) boiler_neg += 1;
            if (out.ulka_triac_on) ulka_neg += 1;
        }
    }
    try std.testing.expectEqual(boiler_pos, boiler_neg);
    try std.testing.expectEqual(ulka_pos, ulka_neg);
    try std.testing.expect(boiler_pos > 90 and boiler_pos < 110);
    try std.testing.expect(ulka_pos > 175 and ulka_pos < 195);
}
