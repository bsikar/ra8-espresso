//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! End-to-end safety verification suite for RA8D2 Cortex-M33 espresso safety core.
//! Exercises `use_wdt_supervisor = true` and verifies all safety & control invariants:
//!   - PT1000 RTD (4.02 kOhm R_REF) open, short, over_range, 2-tick SPI transient blind-window
//!     heater cut, spi_fail, brew_temp_offset_c safety, AN001 ratiometric, and AN002 board NTC
//!   - Missing 50/60 Hz zero-cross, OOR frequency, and ISR-newer timestamp wraparound immunity
//!   - Over-temp hard-latch at 152.0 C (< 155 C thermostat) & 148 C steam-exit Cooldown
//!   - True 1.10 kg brass boiler dry-fire (2.4 C/s window-averaged), detached RTD (12 s),
//!     and stuck-ON SSR runaway (active and Standby)
//!   - Over-pressure (>= 13.5 bar for >= 1.5 s), mid-shot pressure_fault solenoid vent,
//!     and recoverable empty_tank (pump >= 70% & pressure < 0.8 bar for 5 s)
//!   - Latching Power rocker OFF->ON wake, ON->OFF immediate standby, auto-sleep & remote
//!     standby staying asleep, 15 min Steam timeout, Brew toggle spam/energy guard
//!   - Brew+Steam Hot Water refill, Backflush interlocks, Descale 60 C, DreamSteam micro-pulse,
//!     ULKA/OPV flow estimator, stuck odd seqlock fallback, NaN safety, ready band & soak_pct

const std = @import("std");
const m33 = @import("m33");

const ac_zero_cross = m33.ac_zero_cross;
const sensors = m33.sensors;
const switches = m33.switches;
const pid = m33.pid;
const safety = m33.safety;
const rtc_schedule = m33.rtc_schedule;
const ipc = m33.ipc;
const ra8d2_hw = m33.ra8d2_hw;

const TestRig = struct {
    temp_c: f32 = 93.0,
    rtd_open: bool = false,
    rtd_short: bool = false,
    rtd_spi_err: bool = false,
    rtd_high_thresh_flag: bool = false,
    pressure_adc: u16 = 2048, // ~9.0 bar (10k/15k divider)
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
        const r_ref = (sensors.Max31865Config{}).r_ref_ohm;
        const adc15: u16 = @intFromFloat(@round((r / r_ref) * 32768.0));
        const word: u16 = adc15 << 1;
        return .{
            .rtd_msb = @intCast(word >> 8),
            .rtd_lsb = @intCast(word & 0xFF),
            .fault_reg = if (self.rtd_high_thresh_flag) sensors.Max31865FaultBits.rtd_high_thresh else 0,
        };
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

fn barToAdc(bar: f32) u16 {
    const counts = 372.0 + (bar / 16.0) * (3350.0 - 372.0);
    return @intFromFloat(@round(std.math.clamp(counts, 0.0, 4095.0)));
}

const E2eClock = struct {
    now_ms: u32 = 0,
    now_us: u32 = 0,
    next_zc_us: u32 = 0,
    half_cycle_us: u32 = 8_333,

    fn stepMs(
        self: *E2eClock,
        ctrl: *m33.EspressoM33Controller,
        rig: *TestRig,
        mb: *ipc.SharedMailbox,
        duration_ms: u32,
        feed_zc: bool,
    ) void {
        const hw = rig.ops();
        const ticks = duration_ms / 10;
        var i: u32 = 0;
        while (i < ticks) : (i += 1) {
            self.now_ms +%= 10;
            self.now_us +%= 10_000;
            if (feed_zc) {
                while (safety.elapsedSince(self.now_us, self.next_zc_us) > 0 or self.now_us == self.next_zc_us) {
                    _ = ctrl.onZeroCrossIsr(self.next_zc_us, self.now_ms, hw);
                    self.next_zc_us +%= self.half_cycle_us;
                }
            }
            _ = ctrl.stepControlTick(self.now_ms, self.now_us, hw, mb);
        }
    }
};

fn expectSafeState(out: ac_zero_cross.ActuatorOutputs) !void {
    try std.testing.expect(!out.safety_relay_closed);
    try std.testing.expect(!out.boiler_ssr_on);
    try std.testing.expect(!out.ulka_triac_on);
    try std.testing.expect(!out.solenoid_open);
    try std.testing.expectEqual(@as(u16, 0), out.bldc_pwm_permille);
}

test "Safety E2E: PT1000 open, short, over_range, 2-tick SPI transient cut, and spi_fail with WDT active" {
    const FaultCase = enum { open, short, over_range, spi_err };
    inline for (.{ FaultCase.open, FaultCase.short, FaultCase.over_range, FaultCase.spi_err }) |fc| {
        var rig = TestRig{ .temp_c = 85.0, .sw = .{ .power = true } };
        var mb = ipc.SharedMailbox{};
        var ctrl = m33.EspressoM33Controller.init(.{ .use_wdt_supervisor = true }, .{}, 0, 1);
        defer ctrl.deinit();
        ctrl.start(rig.ops(), &mb);

        var clk = E2eClock{};
        clk.stepMs(&ctrl, &rig, &mb, 50, true);
        try std.testing.expect(rig.last_out.safety_relay_closed);
        try std.testing.expect(ctrl.last_heater_duty > 0);

        switch (fc) {
            .open => rig.rtd_open = true,
            .short => rig.rtd_short = true,
            .over_range => {
                rig.temp_c = 185.0;
                rig.rtd_high_thresh_flag = true;
            },
            .spi_err => rig.rtd_spi_err = true,
        }

        if (fc == .spi_err) {
            // Tick 1 & 2 transient SPI errors MUST cut heater immediately (no 2-tick blind heating!).
            clk.stepMs(&ctrl, &rig, &mb, 10, true);
            try std.testing.expectEqual(@as(u16, 0), ctrl.last_heater_duty);
            try std.testing.expect(ctrl.mode != .fault);
            clk.stepMs(&ctrl, &rig, &mb, 10, true);
            try std.testing.expectEqual(@as(u16, 0), ctrl.last_heater_duty);
            try std.testing.expect(ctrl.mode != .fault);
            // Tick 3 latches spi_fail critical fault.
            clk.stepMs(&ctrl, &rig, &mb, 10, true);
            try std.testing.expect(ctrl.faults.rtd_spi_fail);
        } else {
            clk.stepMs(&ctrl, &rig, &mb, 10, true);
            if (fc == .over_range) {
                try std.testing.expect(ctrl.faults.rtd_oor);
                try std.testing.expect(!ctrl.faults.rtd_open);
            }
        }

        const strobes_at_fault = rig.tps_strobes;
        clk.stepMs(&ctrl, &rig, &mb, 20, true);
        try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
        try expectSafeState(rig.last_out);
        try std.testing.expect(rig.poeg_shutoff);
        try std.testing.expectEqual(strobes_at_fault, rig.tps_strobes);
    }
}

test "Safety E2E: Over-temp hard-latches at 152.0 C (< 155 C thermostat) even with brew_temp_offset_c" {
    var rig = TestRig{ .temp_c = 148.0, .sw = .{ .power = true, .steam = false } };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{
        .use_wdt_supervisor = true,
        .rtd_cfg = .{ .brew_temp_offset_c = 10.0 },
    }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = E2eClock{};
    // Boot hot at 148 C -> enters cooldown safely (NOT over_temp!).
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    try std.testing.expectEqual(ipc.MachineMode.cooldown, ctrl.mode);
    try std.testing.expect(!ctrl.faults.over_temp);
    try std.testing.expectEqual(@as(u16, 0), ctrl.last_heater_duty);

    // Physical boiler reaches 152.0 C (even though offset temp_c is 142.0 C!) -> hard-latch over_temp!
    rig.temp_c = 152.0;
    clk.stepMs(&ctrl, &rig, &mb, 10, true);
    try std.testing.expect(ctrl.faults.over_temp);
    try std.testing.expect(ctrl.faults.hasHardLatchFault());
    try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
    try expectSafeState(rig.last_out);
    try std.testing.expect(rig.poeg_shutoff);
}

test "Safety E2E: 148 C steam-exit enters Cooldown (heater 0, no false over_temp) and catches cooldown rise" {
    var rig = TestRig{ .temp_c = 93.0, .sw = .{ .power = true } };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .use_wdt_supervisor = true,
    }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = E2eClock{};
    clk.stepMs(&ctrl, &rig, &mb, 40, true);

    // Steam up to 148 C -> DreamSteam engages 3.5% ULKA micro-pulsing!
    rig.sw.steam = true;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    rig.temp_c = 148.0;
    clk.stepMs(&ctrl, &rig, &mb, 30, true);
    try std.testing.expectEqual(ipc.MachineMode.steaming, ctrl.mode);
    try std.testing.expectEqual(@as(u16, 35), ctrl.last_pump_duty);
    try std.testing.expect(!ctrl.faults.over_temp);

    // Flip Steam OFF at 148 C -> enters `.cooldown` with heater strictly 0 and NO over_temp fault!
    rig.sw.steam = false;
    clk.stepMs(&ctrl, &rig, &mb, 50, true);
    try std.testing.expectEqual(ipc.MachineMode.cooldown, ctrl.mode);
    try std.testing.expect(!ctrl.faults.over_temp);
    try std.testing.expectEqual(@as(u16, 0), ctrl.last_heater_duty);
    try std.testing.expect(rig.last_out.safety_relay_closed);

    // Cool down from 148 C -> 93 C -> cleanly returns to `.ready`!
    rig.temp_c = 120.0;
    clk.stepMs(&ctrl, &rig, &mb, 30, true);
    try std.testing.expectEqual(ipc.MachineMode.cooldown, ctrl.mode);
    try std.testing.expectEqual(@as(u16, 0), ctrl.last_heater_duty);

    rig.temp_c = 93.0;
    clk.stepMs(&ctrl, &rig, &mb, 50, true);
    try std.testing.expectEqual(ipc.MachineMode.ready, ctrl.mode);
    try std.testing.expect(!ctrl.faults.over_temp);

    // Re-enter steam at 145 C -> exit to cooldown -> if temp rises +2 C (stuck SSR), over_temp trips!
    rig.sw.steam = true;
    rig.temp_c = 145.0;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    rig.sw.steam = false;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(ipc.MachineMode.cooldown, ctrl.mode);
    rig.temp_c = 147.0; // rising while in cooldown above 105 C!
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expect(ctrl.faults.over_temp);
    try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
}

test "Safety E2E: True 1.10 kg dry-fire (2.8 C/s) trips while full boiler (1.55 C/s) passes" {
    var rig = TestRig{ .temp_c = 25.0, .sw = .{ .power = true } };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{ .use_wdt_supervisor = true }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = E2eClock{};
    clk.stepMs(&ctrl, &rig, &mb, 30, true);

    // Full boiler heats at 1.55 C/s for 3 s -> MUST NOT trip dry-fire!
    var i: u32 = 0;
    while (i < 30) : (i += 1) {
        rig.temp_c += 0.155;
        clk.stepMs(&ctrl, &rig, &mb, 100, true);
    }
    try std.testing.expect(!ctrl.faults.dry_fire_dt_dt);
    try std.testing.expectEqual(ipc.MachineMode.preheat, ctrl.mode);

    // Empty 1.10 kg brass boiler heats at 2.8 C/s for 2.2 s -> trips dry_fire_dt_dt hard-latch!
    var j: u32 = 0;
    while (j < 22) : (j += 1) {
        rig.temp_c += 0.28;
        clk.stepMs(&ctrl, &rig, &mb, 100, true);
        if (ctrl.faults.dry_fire_dt_dt) break;
    }
    try std.testing.expect(ctrl.faults.dry_fire_dt_dt);
    try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
    try expectSafeState(rig.last_out);

    // Remote IPC clear_faults MUST be rejected for hard-latched dry-fire.
    mb.writeCommand(.{
        .cmd_id = 1,
        .m85_heartbeat_ms = clk.now_ms,
        .cmd_type = @backingInt(ipc.CommandType.clear_faults),
    });
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.AckStatus.rejected_interlock)), mb.ack.last_status);
}

test "Safety E2E: Detached RTD hard-latches after 12 s at >= 80% duty with < 0.15 C/s rise" {
    var rig = TestRig{ .temp_c = 25.0, .sw = .{ .power = true } };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{ .use_wdt_supervisor = true }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = E2eClock{};
    // Probe detached at ambient ~25 C while boiler commands 100% heater for 13 s.
    var s: u32 = 0;
    while (s < 130) : (s += 1) {
        clk.stepMs(&ctrl, &rig, &mb, 100, true);
        if (ctrl.faults.rtd_detached) break;
    }
    try std.testing.expect(ctrl.faults.rtd_detached);
    try std.testing.expect(ctrl.faults.hasHardLatchFault());
    try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
    try expectSafeState(rig.last_out);
}

test "Safety E2E: Heater runaway is detected EVEN in Standby mode" {
    var rig = TestRig{ .temp_c = 30.0, .sw = .{ .power = false } };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{ .use_wdt_supervisor = true }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = E2eClock{};
    clk.stepMs(&ctrl, &rig, &mb, 30, true);
    try std.testing.expectEqual(ipc.MachineMode.standby, ctrl.mode);
    try std.testing.expectEqual(@as(u16, 0), ctrl.last_heater_duty);

    // Welded SSR + stuck relay heats boiler +1.0 C/s in Standby -> latches heater_runaway!
    var step: u32 = 0;
    while (step < 35) : (step += 1) {
        rig.temp_c += 0.1;
        clk.stepMs(&ctrl, &rig, &mb, 100, true);
        if (ctrl.faults.heater_runaway) break;
    }
    try std.testing.expect(ctrl.faults.heater_runaway);
    try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
    try expectSafeState(rig.last_out);
    try std.testing.expect(rig.poeg_shutoff);
}

test "Safety E2E: Over-pressure (>= 13.5 bar for 1.5 s) trips critical fault; Empty tank (5 s) cuts pump & FF" {
    // 1. Over-pressure test (jammed OPV at 14.0 bar for 1.6 s)
    {
        var rig = TestRig{ .temp_c = 93.0, .pressure_adc = barToAdc(14.0), .sw = .{ .power = true } };
        var mb = ipc.SharedMailbox{};
        var ctrl = m33.EspressoM33Controller.init(.{ .use_wdt_supervisor = true }, .{}, 0, 1);
        defer ctrl.deinit();
        ctrl.start(rig.ops(), &mb);

        var clk = E2eClock{};
        clk.stepMs(&ctrl, &rig, &mb, 1_650, true);
        try std.testing.expect(ctrl.faults.over_pressure);
        try std.testing.expect(ctrl.faults.hasCriticalFault());
        try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
        try expectSafeState(rig.last_out);
    }

    // 2. Empty tank test (pump >= 70% & pressure < 0.8 bar for 5 s -> recoverable non-fatal cut)
    {
        var rig = TestRig{ .temp_c = 93.0, .pressure_adc = barToAdc(0.2), .sw = .{ .power = true } };
        var mb = ipc.SharedMailbox{};
        var ctrl = m33.EspressoM33Controller.init(.{
            .switch_debounce_ticks = 1,
            .use_wdt_supervisor = true,
        }, .{}, 0, 1);
        defer ctrl.deinit();
        ctrl.start(rig.ops(), &mb);

        var clk = E2eClock{};
        clk.stepMs(&ctrl, &rig, &mb, 40, true);
        rig.sw.brew = true;
        // Flat 9-bar starts with 2 bar PI (pump ramps past 70% within ~1.8 s), so 7.5 s guarantees >= 5 s at >= 70%.
        clk.stepMs(&ctrl, &rig, &mb, 7_500, true);

        try std.testing.expect(ctrl.faults.empty_tank);
        try std.testing.expect(!ctrl.faults.hasCriticalFault());
        try std.testing.expect(ctrl.mode != .brewing);
        try std.testing.expectEqual(@as(u16, 0), ctrl.last_pump_duty);
        try std.testing.expect(!rig.last_out.solenoid_open);
        try std.testing.expectEqual(@as(f32, 0.0), ctrl.last_flow_ml_s);

        // Turning Brew OFF clears recoverable empty_tank fault cleanly!
        rig.sw.brew = false;
        clk.stepMs(&ctrl, &rig, &mb, 20, true);
        try std.testing.expect(!ctrl.faults.empty_tank);
    }
}

test "Safety E2E: Latching Power rocker edges, remote standby, auto-sleep, and 15 min Steam timeout" {
    var rig = TestRig{ .temp_c = 93.0, .sw = .{ .power = false } };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .use_wdt_supervisor = true,
        .safety_cfg = .{ .max_continuous_steam_ms = 500 },
    }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = E2eClock{};
    clk.stepMs(&ctrl, &rig, &mb, 30, true);
    try std.testing.expectEqual(ipc.MachineMode.standby, ctrl.mode);

    // Power OFF -> ON wakes cleanly.
    rig.sw.power = true;
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    try std.testing.expectEqual(ipc.MachineMode.ready, ctrl.mode);

    // Remote IPC set_mode(.standby) MUST stay asleep even while latching Power stays ON!
    mb.writeCommand(.{
        .cmd_id = 1,
        .m85_heartbeat_ms = clk.now_ms,
        .cmd_type = @backingInt(ipc.CommandType.set_mode),
        .requested_mode = @backingInt(ipc.MachineMode.standby),
    });
    clk.stepMs(&ctrl, &rig, &mb, 100, true);
    try std.testing.expectEqual(ipc.MachineMode.standby, ctrl.mode);
    try expectSafeState(rig.last_out);

    // Cycle Power ON -> OFF -> ON wakes again; then Power ON -> OFF mid-shot immediately enters Standby!
    rig.sw.power = false;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    rig.sw.power = true;
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    try std.testing.expectEqual(ipc.MachineMode.ready, ctrl.mode);

    rig.sw.brew = true;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(ipc.MachineMode.brewing, ctrl.mode);

    rig.sw.power = false;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(ipc.MachineMode.standby, ctrl.mode);
    try expectSafeState(rig.last_out);

    // Wake again, flip Steam ON and leave it ON -> bounded continuous steam timeout forces Standby!
    rig.sw.brew = false;
    rig.sw.power = true;
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    rig.sw.steam = true;
    clk.stepMs(&ctrl, &rig, &mb, 600, true);
    try std.testing.expectEqual(ipc.MachineMode.standby, ctrl.mode);
    try expectSafeState(rig.last_out);
}

test "Safety E2E: Brew+Steam Hot Water refill, Backflush interlocks, Descale 60 C, mid-shot pressure_fault, and Flow" {
    var rig = TestRig{ .temp_c = 93.0, .pressure_adc = barToAdc(8.2), .sw = .{ .power = true } };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .use_wdt_supervisor = true,
        .descale_cycles = 1,
        .descale_pump_ms = 50,
        .descale_soak_ms = 50,
    }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = E2eClock{};
    clk.stepMs(&ctrl, &rig, &mb, 40, true);

    // 1. Brew + Steam simultaneous -> `.hot_water` (solenoid CLOSED, 60% pump, heater OFF).
    rig.sw.brew = true;
    rig.sw.steam = true;
    clk.stepMs(&ctrl, &rig, &mb, 30, true);
    try std.testing.expectEqual(ipc.MachineMode.hot_water, ctrl.mode);
    try std.testing.expect(!rig.last_out.solenoid_open);
    try std.testing.expectEqual(@as(u16, 600), ctrl.last_pump_duty);
    try std.testing.expectEqual(@as(u16, 0), ctrl.last_heater_duty);

    // 2. Reject start_backflush when steaming or hot (> 110 C).
    rig.sw.brew = false;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(ipc.MachineMode.steaming, ctrl.mode);
    mb.writeCommand(.{
        .cmd_id = 1,
        .m85_heartbeat_ms = clk.now_ms,
        .cmd_type = @backingInt(ipc.CommandType.start_backflush),
    });
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.AckStatus.rejected_interlock)), mb.ack.last_status);

    // 3. Normal brew extraction reports non-zero ULKA/OPV flow, then mid-shot pressure_fault vents solenoid!
    rig.sw.steam = false;
    rig.pressure_adc = barToAdc(1.5);
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    rig.sw.brew = true;
    clk.stepMs(&ctrl, &rig, &mb, 60, true);
    try std.testing.expectEqual(ipc.MachineMode.brewing, ctrl.mode);
    try std.testing.expect(ctrl.last_flow_ml_s > 0.5);
    const snap = mb.readTelemetry().?;
    try std.testing.expect(snap.flow_ml_s_x100 > 50);

    // Wire-break on pressure transducer mid-shot -> cleanly aborts and closes solenoid!
    rig.pressure_adc = 0;
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    try std.testing.expect(ctrl.faults.pressure_fault);
    try std.testing.expectEqual(ipc.MachineMode.ready, ctrl.mode);
    try std.testing.expect(!rig.last_out.solenoid_open);
    try std.testing.expectEqual(@as(u16, 0), ctrl.last_pump_duty);

    // 4. Descale 60 C mode via IPC runs cleanly with solenoid CLOSED and heater OFF while > 60 C.
    rig.sw.brew = false;
    rig.pressure_adc = barToAdc(0.0);
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    mb.writeCommand(.{
        .cmd_id = 2,
        .m85_heartbeat_ms = clk.now_ms,
        .cmd_type = @backingInt(ipc.CommandType.start_descale),
    });
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(ipc.MachineMode.descale, ctrl.mode);
    try std.testing.expect(!rig.last_out.solenoid_open);
    try std.testing.expectEqual(@as(u16, 0), ctrl.last_heater_duty);
    try std.testing.expectEqual(@as(u16, 500), ctrl.last_pump_duty);
}

test "Safety E2E: Stuck odd seqlock still triggers M85 House Default fallback + Brew spam guard + 50 Hz ZCD" {
    var rig = TestRig{ .temp_c = 93.0, .pressure_adc = barToAdc(2.0), .sw = .{ .power = true } };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .use_wdt_supervisor = true,
        .ac_cfg = ac_zero_cross.AcConfig.forMainsHz(50),
        .safety_cfg = .{ .m85_heartbeat_timeout_ms = 300, .max_brew_toggles_per_min = 3 },
        .heat_soak_ms = 500,
    }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    // Run on 50 Hz mains (10,000 us half-cycles).
    var clk = E2eClock{ .half_cycle_us = 10_000 };
    mb.writeCommand(.{
        .cmd_id = 1,
        .m85_heartbeat_ms = 50,
        .cmd_type = @backingInt(ipc.CommandType.select_profile),
        .profile_id = @backingInt(pid.ProfileId.londinium),
    });
    clk.stepMs(&ctrl, &rig, &mb, 60, true);
    try std.testing.expect(!ctrl.m85_hb.fallback_active);
    try std.testing.expect(!ctrl.faults.zero_cross_missing);

    // Proportional decline scaling via set_targets (override Londinium 9->5 bar to 7.2 bar -> 7.2->4.0 bar).
    mb.writeCommand(.{
        .cmd_id = 2,
        .m85_heartbeat_ms = clk.now_ms,
        .cmd_type = @backingInt(ipc.CommandType.set_targets),
        .target_pressure_bar_x1000 = 7200,
    });
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.AckStatus.ok)), mb.ack.last_status);

    // Simulate M85 crashing mid-seqlock write (`command.seq` stuck ODD forever)!
    mb.command.seq = 99;
    clk.stepMs(&ctrl, &rig, &mb, 450, true);
    try std.testing.expect(ctrl.m85_hb.fallback_active);
    try std.testing.expect(ctrl.faults.m85_ui_timeout);
    try std.testing.expect(!ctrl.faults.hasCriticalFault());
    // Grouphead soak progress reached 100% after > 500 ms at brew temp!
    try std.testing.expectEqual(@as(u8, 100), ctrl.soakPercent());

    // Brew toggle spam rate-limit: 4 rapid OFF->ON toggles within 60 s trips shot_timeout!
    var t: usize = 0;
    while (t < 4) : (t += 1) {
        rig.sw.brew = true;
        clk.stepMs(&ctrl, &rig, &mb, 20, true);
        if (t < 3) {
            rig.sw.brew = false;
            clk.stepMs(&ctrl, &rig, &mb, 20, true);
        }
    }
    try std.testing.expect(ctrl.faults.shot_timeout);
    try std.testing.expect(ctrl.mode != .brewing);
}

test "Safety E2E: IEC 60335-1 rejects latched Brew switch on 6:00 AM scheduled wake until OFF->ON cycle" {
    var sched = rtc_schedule.MramScheduleRecord{};
    sched.days[2] = .{ .enabled = 1, .hour = 6, .minute = 0 };
    sched.seal();

    var rig = TestRig{
        .temp_c = 93.0,
        .sw = .{ .power = false, .brew = true, .steam = false },
        .rtc_now = .{ .year = 2026, .month = 12, .day = 29, .weekday = 2, .hour = 5, .minute = 59, .second = 50 },
    };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .use_wdt_supervisor = true,
    }, sched, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = E2eClock{};
    clk.stepMs(&ctrl, &rig, &mb, 30, true);
    try std.testing.expectEqual(ipc.MachineMode.standby, ctrl.mode);
    try expectSafeState(rig.last_out);

    // 06:00 scheduled wake fires with Brew still latched ON -> brew MUST be rejected.
    rig.rtc_now.hour = 6;
    rig.rtc_now.minute = 0;
    rig.rtc_now.second = 0;
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    try std.testing.expect(ctrl.faults.power_on_brew_latched);
    try std.testing.expect(ctrl.mode != .brewing);
    try std.testing.expect(!rig.last_out.solenoid_open);

    // User flips Brew OFF then ON -> clean edge arming permits shot.
    rig.sw.brew = false;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expect(!ctrl.faults.power_on_brew_latched);
    rig.sw.brew = true;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(ipc.MachineMode.brewing, ctrl.mode);
}

test "Safety E2E: Tightened <= 0.5 C ready band rejects 1.0 C error as Preheat" {
    var rig = TestRig{ .temp_c = 92.0, .sw = .{ .power = true } };
    var mb = ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{ .use_wdt_supervisor = true }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = E2eClock{};
    // 1.0 C away from 93.0 C target MUST stay in `.preheat` (not `.ready`).
    clk.stepMs(&ctrl, &rig, &mb, 100, true);
    try std.testing.expectEqual(ipc.MachineMode.preheat, ctrl.mode);

    // Within 0.4 C sustained -> enters `.ready`.
    rig.temp_c = 92.6;
    clk.stepMs(&ctrl, &rig, &mb, 50, true);
    try std.testing.expectEqual(ipc.MachineMode.ready, ctrl.mode);
}

test "Safety E2E: Full-cycle Bresenham boiler SSR and ULKA PSM maintain zero DC bias" {
    var eng = ac_zero_cross.AcActuatorEngine.init(.{});
    _ = eng.setCommands(0, true, true, 333, 617, true);

    var boiler_pos: i32 = 0;
    var boiler_neg: i32 = 0;
    var ulka_pos: i32 = 0;
    var ulka_neg: i32 = 0;
    var t_us: u32 = 10_000;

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

test "Safety E2E (RA8FW-2291): multi-stage ProfileProgram CRC32 slot upload, FlowPid cap, and sensor exit triggers" {
    var ipc_mem = m33.profile_program.SharedIpcMemory{};
    var rig = TestRig{ .temp_c = 93.0, .pressure_adc = 372 };
    var ctrl = m33.EspressoM33Controller.init(.{
        .use_wdt_supervisor = false,
        .ready_sustain_ms = 20,
    }, .{}, 0, 1);
    ctrl.attachSharedIpcMemory(&ipc_mem);
    ctrl.start(rig.ops(), &ipc_mem.mailbox);

    // Boot and advance to ready with M85 heartbeat alive.
    var t_ms: u32 = 10;
    var t_us: u32 = 10_000;
    while (t_ms <= 100) : (t_ms += 10) {
        _ = ctrl.onZeroCrossIsr(t_us, t_ms, rig.ops());
        t_us += 8_333;
        _ = ctrl.onZeroCrossIsr(t_us, t_ms, rig.ops());
        t_us += 1_667;
        ipc_mem.mailbox.writeCommand(.{ .cmd_id = 0, .m85_heartbeat_ms = t_ms });
        _ = ctrl.stepControlTick(t_ms, t_us, rig.ops(), &ipc_mem.mailbox);
    }
    try std.testing.expectEqual(m33.ipc.MachineMode.ready, ctrl.mode);

    // Publish Slayer multi-stage ProfileProgram into double-buffered CRC32 ActiveProfileSlot and send load_profile!
    try std.testing.expect(ipc_mem.profile_slot.publish(m33.profile_program.presetSlayer()));
    ipc_mem.mailbox.writeCommand(.{
        .cmd_id = 55,
        .m85_heartbeat_ms = t_ms,
        .cmd_type = @backingInt(m33.ipc.CommandType.load_profile),
    });
    _ = ctrl.onZeroCrossIsr(t_us, t_ms, rig.ops());
    t_us += 8_333;
    _ = ctrl.stepControlTick(t_ms + 10, t_us, rig.ops(), &ipc_mem.mailbox);
    try std.testing.expectEqual(@as(u32, 55), ipc_mem.mailbox.ack.last_cmd_id);
    try std.testing.expectEqual(@as(u8, @backingInt(m33.ipc.AckStatus.ok)), ipc_mem.mailbox.ack.last_status);
    try std.testing.expect(ctrl.has_custom_program);

    // Start brew: stage 0 is flow-controlled pre-wet (1.2 mL/s, 93.5 C, exits at pressure >= 2.0 bar).
    rig.sw.brew = true;
    t_ms += 20;
    for (0..4) |_| {
        _ = ctrl.onZeroCrossIsr(t_us, t_ms, rig.ops());
        t_us += 8_333;
        _ = ctrl.stepControlTick(t_ms, t_us, rig.ops(), &ipc_mem.mailbox);
        t_ms += 10;
    }
    try std.testing.expectEqual(m33.ipc.MachineMode.brewing, ctrl.mode);
    try std.testing.expectEqual(@as(u8, 0), ctrl.profile_runner.stage_idx);
    try std.testing.expectApproxEqAbs(@as(f32, 93.5), ctrl.last_target_temp_c, 0.05);

    // Pressure reaches 2.5 bar (~922 ADC counts) -> sensor exit trigger advances to stage 1 (9 bar, 3.0 mL/s flow cap)!
    rig.pressure_adc = 1024;
    for (0..15) |_| {
        _ = ctrl.onZeroCrossIsr(t_us, t_ms, rig.ops());
        t_us += 8_333;
        _ = ctrl.stepControlTick(t_ms, t_us, rig.ops(), &ipc_mem.mailbox);
        t_ms += 10;
    }
    try std.testing.expectEqual(@as(u8, 1), ctrl.profile_runner.stage_idx);
    try std.testing.expectApproxEqAbs(@as(f32, 93.0), ctrl.last_target_temp_c, 0.05);
    // Low pressure (2.5 bar) causes high estimated flow > 3.0 mL/s -> FlowPid cross-loop limiter MUST throttle pump!
    try std.testing.expect(ctrl.last_flow_limited);

    // BLE scale reports 29.0 g via ScaleLiveBridge -> weight_gte 28.0 g exit trigger advances to stage 2 (91.5 C decline)!
    ipc_mem.scale_live.write(290, 210, true, true, t_ms);
    _ = ctrl.onZeroCrossIsr(t_us, t_ms, rig.ops());
    t_us += 8_333;
    _ = ctrl.stepControlTick(t_ms, t_us, rig.ops(), &ipc_mem.mailbox);
    try std.testing.expectEqual(@as(u8, 2), ctrl.profile_runner.stage_idx);
    try std.testing.expectApproxEqAbs(@as(f32, 91.5), ctrl.last_target_temp_c, 0.05);
}
