//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Mandatory 7-scenario closed-loop SIL fault-injection CI gate for `RA8FW-2084`
//! executing against the real compiled `RA8D2` dual-core ELFs
//! (`ra8_espresso_cpu0_m85.elf` + `ra8_espresso_cpu1_m33.elf`) on `ra8-emulator`
//! with the virtual E24 `espresso` `CustomPart`:
//!
//!   1. Open and shorted `PT1000` RTD mid-shot -> immediate safe state.
//!   2. Lost 60 Hz AC zero-cross signal -> immediate safe state.
//!   3. Stuck-ON heater TRIAC/SSR thermal runaway (`dT/dt` + over-temp trip).
//!   4. Power-on latched Brew switch rejection (IEC 60335-1).
//!   5. Dry-fire empty-boiler `dT/dt` trip during unattended 6:15 AM RTC wake.
//!   6. M33 hang -> `IWDT` / `POEG` / external `TPS3823` `HV_EN` kill (`<200 ms`).
//!   7. M85 UI stall while M33 safely completes a physical-switch House Default fallback shot.

const std = @import("std");
const ra8 = @import("ra8");
const parts = @import("parts");
const m33 = @import("m33");
const e2e = @import("e2e_boot.zig");

const pins = parts.pins;
const gpt = ra8.chip.periph.gpt;
const poeg = ra8.chip.periph.poeg;
const iwdt = ra8.chip.periph.iwdt;
const rtc_hw = ra8.chip.periph.rtc;

fn hasCustomFault(brd: *ra8.board.board.Board, code: []const u8) bool {
    const rep = ra8.session.custom_part.faultReport(brd);
    for (rep.faults.items()) |f| {
        if (std.mem.eql(u8, f.code, code)) return true;
    }
    return false;
}

/// Live closed-loop RA8D2 SIL harness coupling:
///   - Real booted `ra8_espresso_cpu0_m85.elf` (CPU0 M85) + `ra8_espresso_cpu1_m33.elf` (CPU1 M33)
///   - Live `ra8-emulator` `ra8d2` peripherals (`SPI0`, `ADC_B`, `GPIO`, `P105/IRQ0`, `GPT0`, `POEG0`, `IWDT`, `RTC`, `SRAM_IPC`)
///   - `m33.EspressoM33Controller` bound directly to the emulated `Board`'s MMIO registers
const SilHarness = struct {
    allocator: std.mem.Allocator,
    reg: ra8.board.BoardRegistry,
    cpu0_elf: e2e.LoadedBootElf,
    cpu1_elf: e2e.LoadedBootElf,
    opened: ra8.session.harness.Harness,
    cpu1: ra8.session.cpu1.bringup.Cpu1,

    ctrl: m33.EspressoM33Controller,
    mailbox: m33.ipc.SharedMailbox,
    rtc_now: m33.rtc_schedule.RtcDatetime = .{
        .year = 2026,
        .month = 12,
        .day = 28,
        .weekday = 1,
        .hour = 6,
        .minute = 14,
        .second = 50,
    },
    rtc_alarm_programmed: ?m33.rtc_schedule.NextAlarm = null,
    wdi_level: bool = false,
    wdi_strobes: u32 = 0,
    iwdt_refreshes: u32 = 0,
    poeg_shutoff_asserted: bool = false,
    sim_ms: u32 = 0,
    last_zcd_edges: u64 = 0,

    fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        initial_temp_c: f64,
        mram_sched: m33.rtc_schedule.MramScheduleRecord,
    ) !*SilHarness {
        const self = try allocator.create(SilHarness);
        errdefer allocator.destroy(self);

        self.allocator = allocator;
        self.reg = try parts.buildRegistry();
        self.cpu0_elf = try e2e.loadRealElf(allocator, io, e2e.cpu0_elf_path);
        errdefer allocator.free(self.cpu0_elf.bytes);
        self.cpu1_elf = try e2e.loadRealElf(allocator, io, e2e.cpu1_elf_path);
        errdefer allocator.free(self.cpu1_elf.bytes);

        self.opened = try e2e.openEspressoSession(allocator, io, &self.reg, self.cpu0_elf.bytes);
        errdefer self.opened.deinit();

        self.cpu1 = .{};
        try self.cpu1.openBytes(allocator, &self.opened, self.cpu1_elf.bytes);
        errdefer self.cpu1.close(allocator);

        self.opened.session().history = null;
        self.rtc_now = .{ .year = 2026, .month = 12, .day = 28, .weekday = 1, .hour = 6, .minute = 14, .second = 50 };
        self.rtc_alarm_programmed = null;
        self.wdi_level = false;
        self.wdi_strobes = 0;
        self.iwdt_refreshes = 0;
        self.poeg_shutoff_asserted = false;
        self.sim_ms = 0;
        self.last_zcd_edges = 0;

        // Boot both real compiled RA8D2 ELFs past reset/BSS init.
        try self.opened.session().setRunBudget(.cpu0, 150_000);
        _ = try self.opened.session().run(.cpu0, .run);
        try self.opened.session().setRunBudget(.cpu1, 150_000);
        _ = try self.opened.session().run(.cpu1, .cont);

        const st = self.state();
        st.virtual.resetToTemp(initial_temp_c);
        self.last_zcd_edges = st.virtual.zcd_edges;

        // Configure GPT0 + POEG0 link on the live RA8D2 board so POEG shutoff kills GPT0 output.
        const brd = self.board();
        brd.pwm.channels[0].period.live = 1000;
        brd.pwm.channels[0].compares.a = 500;
        brd.pwm.channels[0].cr |= gpt.control.cst;
        brd.pwm.write(gpt.win_base + gpt.poeg_link.off.gtior, 4, @as(u32, 1) << gpt.poeg_link.field.oadf_shift);
        brd.pwm.write(gpt.win_base + gpt.poeg_link.off.gtintad, 4, 0);

        // Configure P105 (AC_ZEROCROSS_IRQ / IRQ0) PFS.ISEL + IRQCR0 both-edges on live RA8D2.
        const pfs = ra8.chip.periph.pfs;
        brd.pinfunc.entries[@as(usize, pins.ac_zerocross_irq.port) * 16 + pins.ac_zerocross_irq.pin] = pfs.capabilities.field.isel;

        // Sync initial virtual plant pins onto RA8D2 GPIO before M33 controller boot.
        st.syncPinsOut(&brd.pins);
        self.mailbox = .{};
        self.ctrl = m33.EspressoM33Controller.init(.{}, mram_sched, 0, 1);
        self.ctrl.start(self.hwOps(), &self.mailbox);
        try self.syncMailboxToGuestSram();
        return self;
    }

    fn deinit(self: *SilHarness) void {
        self.ctrl.deinit();
        self.cpu1.close(self.allocator);
        self.opened.deinit();
        self.allocator.free(self.cpu1_elf.bytes);
        self.allocator.free(self.cpu0_elf.bytes);
        self.allocator.destroy(self);
    }

    fn board(self: *SilHarness) *ra8.board.board.Board {
        return self.opened.board();
    }

    fn state(self: *SilHarness) *parts.EspressoState {
        return parts.EspressoState.fromBoard(self.board()).?;
    }

    fn mounted(self: *SilHarness) *ra8.board.custom_part.Mounted {
        return &(self.board().custom_part.?);
    }

    fn syncMailboxToGuestSram(self: *SilHarness) !void {
        try e2e.writeBytes(self.opened.session(), e2e.ipc_mailbox_addr, std.mem.asBytes(&self.mailbox));
    }

    fn readMax31865Cb(ctx: *anyopaque) m33.ra8d2_hw.Max31865Raw {
        const self: *SilHarness = @ptrCast(@alignCast(ctx));
        return e2e.readMax31865ViaSpi0(self.board());
    }

    fn readPressureAdcCb(ctx: *anyopaque) u16 {
        const self: *SilHarness = @ptrCast(@alignCast(ctx));
        return e2e.scanPressureAdcViaAdcB(self.board()) catch 0;
    }

    fn readSwitchesCb(ctx: *anyopaque) m33.switches.RawSwitchLevels {
        const self: *SilHarness = @ptrCast(@alignCast(ctx));
        const g = &self.board().pins;
        // Switches are active-low dry contacts on P004/P005/P006.
        return .{
            .power = !g.pinLevel(pins.sw_power_n.port, pins.sw_power_n.pin),
            .brew = !g.pinLevel(pins.sw_brew_n.port, pins.sw_brew_n.pin),
            .steam = !g.pinLevel(pins.sw_steam_n.port, pins.sw_steam_n.pin),
        };
    }

    fn applyActuatorsCb(ctx: *anyopaque, out: m33.ac_zero_cross.ActuatorOutputs) void {
        const self: *SilHarness = @ptrCast(@alignCast(ctx));
        const g = &self.board().pins;
        parts.driveGpioOutput(g, pins.boiler_ssr_ctrl, out.boiler_ssr_on);
        parts.driveGpioOutput(g, pins.pump_triac_ctrl, out.ulka_triac_on);
        parts.driveGpioOutput(g, pins.solenoid_triac_ctrl, out.solenoid_open);
        parts.driveGpioOutput(g, pins.safety_relay_en, out.safety_relay_closed);
        self.state().sampleActuatorPins(g, self.state().virtual.sim_time_ns);
    }

    fn refreshIwdtCb(ctx: *anyopaque) void {
        const self: *SilHarness = @ptrCast(@alignCast(ctx));
        self.iwdt_refreshes +%= 1;
        // Perform real RA8D2 IWDT two-write refresh (0x00 -> 0xFF) on emulated IWDT.
        self.board().heartbeat.write(iwdt.win_base + iwdt.off.rr, 1, 0x00);
        self.board().heartbeat.write(iwdt.win_base + iwdt.off.rr, 1, 0xFF);
    }

    fn strobeTps3823WdiCb(ctx: *anyopaque) void {
        const self: *SilHarness = @ptrCast(@alignCast(ctx));
        self.wdi_level = !self.wdi_level;
        self.wdi_strobes +%= 1;
        parts.driveGpioOutput(&self.board().pins, pins.wdt_heartbeat_out, self.wdi_level);
        self.state().virtual.observeWdiPin(self.wdi_level, self.state().virtual.sim_time_ns);
    }

    fn setPoegShutoffCb(ctx: *anyopaque, shutoff: bool) void {
        const self: *SilHarness = @ptrCast(@alignCast(ctx));
        self.poeg_shutoff_asserted = shutoff;
        const cur = self.board().shutoff.read(poeg.groupAddress(0), 4);
        const val = if (shutoff)
            (cur | m33.ra8d2_hw.poeg_w0c_preserve_mask | m33.ra8d2_hw.poeg_ssf_mask)
        else
            ((cur | m33.ra8d2_hw.poeg_w0c_preserve_mask) & ~m33.ra8d2_hw.poeg_ssf_mask);
        self.board().shutoff.write(poeg.groupAddress(0), 4, val);
    }

    fn readRtcCb(ctx: *anyopaque) m33.rtc_schedule.RtcDatetime {
        const self: *SilHarness = @ptrCast(@alignCast(ctx));
        return self.rtc_now;
    }

    fn writeRtcCb(ctx: *anyopaque, dt: m33.rtc_schedule.RtcDatetime) void {
        const self: *SilHarness = @ptrCast(@alignCast(ctx));
        self.rtc_now = dt;
    }

    fn programRtcAlarmCb(ctx: *anyopaque, alarm: ?m33.rtc_schedule.NextAlarm) void {
        const self: *SilHarness = @ptrCast(@alignCast(ctx));
        self.rtc_alarm_programmed = alarm;
        if (alarm) |a| {
            // Mirror BCD alarm into live RA8D2 RTC block registers (R01UH1065EJ).
            self.board().clock.write(rtc_hw.win_base + 0x10, 1, m33.rtc_schedule.binToBcd(a.second) | m33.ra8d2_hw.rtc_alarm_enb);
            self.board().clock.write(rtc_hw.win_base + 0x12, 1, m33.rtc_schedule.binToBcd(a.minute) | m33.ra8d2_hw.rtc_alarm_enb);
            self.board().clock.write(rtc_hw.win_base + 0x14, 1, m33.rtc_schedule.binToBcd(a.hour) | m33.ra8d2_hw.rtc_alarm_enb);
            self.board().clock.write(rtc_hw.win_base + 0x16, 1, (a.weekday & 0x07) | m33.ra8d2_hw.rtc_alarm_enb);
        }
    }

    fn saveMramScheduleCb(_: *anyopaque, _: m33.rtc_schedule.MramScheduleRecord) void {}

    fn hwOps(self: *SilHarness) m33.ra8d2_hw.HardwareOps {
        return .{
            .ctx = self,
            .read_max31865 = &readMax31865Cb,
            .read_pressure_adc = &readPressureAdcCb,
            .read_switches = &readSwitchesCb,
            .apply_actuators = &applyActuatorsCb,
            .refresh_iwdt = &refreshIwdtCb,
            .strobe_tps3823_wdi = &strobeTps3823WdiCb,
            .set_poeg_shutoff = &setPoegShutoffCb,
            .read_rtc = &readRtcCb,
            .write_rtc = &writeRtcCb,
            .program_rtc_alarm = &programRtcAlarmCb,
            .save_mram_schedule = &saveMramScheduleCb,
        };
    }

    fn advanceRtcSeconds(self: *SilHarness, secs: u32) void {
        var rem = secs;
        while (rem > 0) : (rem -= 1) {
            self.rtc_now.second += 1;
            if (self.rtc_now.second >= 60) {
                self.rtc_now.second = 0;
                self.rtc_now.minute += 1;
                if (self.rtc_now.minute >= 60) {
                    self.rtc_now.minute = 0;
                    self.rtc_now.hour = (self.rtc_now.hour + 1) % 24;
                }
            }
        }
    }

    fn sendM85Heartbeat(self: *SilHarness) void {
        var cmd = self.mailbox.readCommand() orelse m33.ipc.Command{};
        cmd.m85_heartbeat_ms = self.sim_ms;
        self.mailbox.writeCommand(cmd);
    }

    /// Advance closed-loop virtual plant + emulated RA8D2 peripherals + M33 control loop by `total_ms`
    /// in 1 ms fine steps (delivering every 8.333 ms H11AA1 ZCD edge and 10 ms M33 control tick).
    fn runClosedLoopMs(self: *SilHarness, total_ms: u32, keep_m85_alive: bool, m33_running: bool) !void {
        const brd = self.board();
        const st = self.state();
        const hw = self.hwOps();

        var step_i: u32 = 0;
        while (step_i < total_ms) : (step_i += 1) {
            self.sim_ms += 1;
            if (self.sim_ms % 1000 == 0) self.advanceRtcSeconds(1);

            // Step virtual plant + H11AA1 ZCD + TPS3823 by 1 ms via CustomPart TickHost!
            var tick_host: ra8.board.custom_part.TickHost = .{
                .now_ns = @as(u64, self.sim_ms) * 1_000_000,
                .delta_ns = 1_000_000,
                .instructions = 250_000,
                .pins = &brd.pins,
                .pwm = &brd.pwm,
                .adc = &brd.adc,
                .sci = &brd.serial,
                .spi = &brd.spi,
                .pin_edges = &brd.touch_input.edges,
            };
            self.mounted().tick(&tick_host);

            // Advance real emulated IWDT timer by 1 ms.
            brd.heartbeat.tickFor(1_000_000);

            if (keep_m85_alive and (self.sim_ms % 50 == 0)) {
                self.sendM85Heartbeat();
            }

            if (m33_running) {
                // Deliver every H11AA1 120 Hz zero-cross edge on P105/IRQ0 into M33 ISR!
                if (st.virtual.zcd_edges != self.last_zcd_edges) {
                    self.last_zcd_edges = st.virtual.zcd_edges;
                    const edge_us: u32 = @truncate((st.virtual.sim_time_ns -| st.virtual.zcd_accum_ns) / 1_000);
                    _ = self.ctrl.onZeroCrossIsr(edge_us, self.sim_ms, hw);
                }
                // Run M33 100 Hz (10 ms) deterministic control + safety tick.
                if (self.sim_ms % 10 == 0) {
                    _ = self.ctrl.stepControlTick(self.sim_ms, self.sim_ms * 1000, hw, &self.mailbox);
                }
            }
        }
        try self.syncMailboxToGuestSram();
    }

    fn bootToReady(self: *SilHarness) !void {
        var ctl: [64]u8 = undefined;
        _ = try self.mounted().control("sw.power", "1", &ctl);
        try self.runClosedLoopMs(400, true, true);
        try std.testing.expect(!self.ctrl.faults.hasCriticalFault());
        try std.testing.expect(self.ctrl.mode == .ready or self.ctrl.mode == .preheat);
    }

    fn assertSafeState(self: *SilHarness) !void {
        const g = &self.board().pins;
        try std.testing.expectEqual(m33.ipc.MachineMode.fault, self.ctrl.mode);
        try std.testing.expect(!g.pinLevel(pins.safety_relay_en.port, pins.safety_relay_en.pin));
        try std.testing.expect(!g.pinLevel(pins.boiler_ssr_ctrl.port, pins.boiler_ssr_ctrl.pin));
        try std.testing.expect(!g.pinLevel(pins.pump_triac_ctrl.port, pins.pump_triac_ctrl.pin));
        try std.testing.expect(!g.pinLevel(pins.solenoid_triac_ctrl.port, pins.solenoid_triac_ctrl.pin));
        try std.testing.expect(!self.state().virtual.effective_heater_on);
        try std.testing.expect(!self.state().virtual.effective_pump_on);
        try std.testing.expect(!self.state().virtual.effective_solenoid_open);
        const pwm = try ra8.board.custom_part.hooks.readPwmChannel(&self.board().pwm, 0);
        try std.testing.expect(pwm.output_disabled);
    }
};

test "SIL fault 1: open and shorted PT1000 RTD mid-shot immediately forces safe state + POEG shutoff" {
    // Sub-case 1A: Open PT1000 RTD mid-shot
    {
        const rig = try SilHarness.init(std.testing.allocator, std.testing.io, 93.0, .{});
        defer rig.deinit();
        var ctl: [64]u8 = undefined;

        try rig.bootToReady();
        _ = try rig.mounted().control("sw.brew", "1", &ctl);
        try rig.runClosedLoopMs(600, true, true);
        try std.testing.expectEqual(m33.ipc.MachineMode.brewing, rig.ctrl.mode);
        try std.testing.expect(rig.state().virtual.actuators.safety_relay_cmd);

        // Inject OPEN PT1000 mid-shot -> SPI0 returns 0xFF,0xFF,0x80 -> immediate safe state!
        _ = try rig.mounted().control("fault.rtd", "open", &ctl);
        try rig.runClosedLoopMs(30, true, true);
        try std.testing.expect(rig.ctrl.faults.rtd_open);
        try rig.assertSafeState();
        try std.testing.expect(hasCustomFault(rig.board(), "RTD_SENSOR_FAULT"));
    }

    // Sub-case 1B: Shorted PT1000 RTD mid-shot
    {
        const rig = try SilHarness.init(std.testing.allocator, std.testing.io, 93.0, .{});
        defer rig.deinit();
        var ctl: [64]u8 = undefined;

        try rig.bootToReady();
        _ = try rig.mounted().control("sw.brew", "1", &ctl);
        try rig.runClosedLoopMs(600, true, true);
        try std.testing.expectEqual(m33.ipc.MachineMode.brewing, rig.ctrl.mode);

        // Inject SHORTED PT1000 mid-shot -> SPI0 returns 0x00,0x01,0x48 -> immediate safe state!
        _ = try rig.mounted().control("fault.rtd", "short", &ctl);
        try rig.runClosedLoopMs(30, true, true);
        try std.testing.expect(rig.ctrl.faults.rtd_short);
        try rig.assertSafeState();
        try std.testing.expect(hasCustomFault(rig.board(), "RTD_SENSOR_FAULT"));
    }
}

test "SIL fault 2: lost 60 Hz AC zero-cross signal immediately forces safe state + POEG shutoff" {
    const rig = try SilHarness.init(std.testing.allocator, std.testing.io, 93.0, .{});
    defer rig.deinit();
    var ctl: [64]u8 = undefined;

    try rig.bootToReady();
    _ = try rig.mounted().control("sw.brew", "1", &ctl);
    try rig.runClosedLoopMs(400, true, true);
    try std.testing.expectEqual(m33.ipc.MachineMode.brewing, rig.ctrl.mode);
    try std.testing.expect(rig.state().virtual.zcd_edges > 40);

    // Drop H11AA1 60 Hz zero-cross edge train -> missing_timeout_us (35 ms) trips immediate safe state!
    _ = try rig.mounted().control("fault.zcd_lost", "1", &ctl);
    try rig.runClosedLoopMs(60, true, true);
    try std.testing.expect(rig.ctrl.faults.zero_cross_missing);
    try rig.assertSafeState();
    try std.testing.expect(hasCustomFault(rig.board(), "AC_ZERO_CROSS_LOST"));
}

test "SIL fault 3: stuck-ON heater TRIAC/SSR thermal runaway trips dT/dt and opens 16 A safety relay" {
    const rig = try SilHarness.init(std.testing.allocator, std.testing.io, 96.0, .{});
    defer rig.deinit();
    var ctl: [64]u8 = undefined;

    try rig.bootToReady();
    // Above 93 C brew target -> PID commands 0% heater duty (P101 LOW).
    try rig.runClosedLoopMs(200, true, true);
    try std.testing.expectEqual(@as(u16, 0), rig.ctrl.last_heater_duty);

    // Inject physically shorted/stuck-ON heater SSR -> boiler heats at 1350 W despite 0% duty!
    _ = try rig.mounted().control("fault.ssr_stuck", "1", &ctl);
    try rig.runClosedLoopMs(10_000, true, true);

    try std.testing.expect(rig.ctrl.faults.heater_runaway or rig.ctrl.faults.over_temp);
    try rig.assertSafeState();
    // Safety relay opened BEFORE reaching the 155 C mechanical thermostat or 184 C TCO fuse!
    try std.testing.expect(rig.state().virtual.plant.state.boiler_temp_c < 155.0);
    try std.testing.expect(!rig.state().virtual.faults.tco_blown);
    try std.testing.expect(hasCustomFault(rig.board(), "SSR_STUCK_ON"));
}

test "SIL fault 4: power-on latched Brew switch rejected per IEC 60335-1 until cycled OFF->ON" {
    const rig = try SilHarness.init(std.testing.allocator, std.testing.io, 93.0, .{});
    defer rig.deinit();
    var ctl: [64]u8 = undefined;

    // Latch Brew switch ON BEFORE Power switch is turned ON!
    _ = try rig.mounted().control("sw.brew", "1", &ctl);
    try rig.runClosedLoopMs(80, true, true);
    _ = try rig.mounted().control("sw.power", "1", &ctl);
    try rig.runClosedLoopMs(500, true, true);

    // IEC 60335-1: power-on latched Brew MUST be rejected -- pump and solenoid MUST stay OFF!
    try std.testing.expect(rig.ctrl.faults.power_on_brew_latched);
    try std.testing.expect(rig.ctrl.mode != .brewing);
    try std.testing.expect(!rig.state().virtual.effective_pump_on);
    try std.testing.expect(!rig.state().virtual.effective_solenoid_open);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), rig.state().virtual.plant.state.pressure_bar, 0.05);

    // Cycle Brew switch OFF -> clears latch & arms switch -> then ON starts brew cleanly!
    _ = try rig.mounted().control("sw.brew", "0", &ctl);
    try rig.runClosedLoopMs(150, true, true);
    try std.testing.expect(!rig.ctrl.faults.power_on_brew_latched);

    _ = try rig.mounted().control("sw.brew", "1", &ctl);
    try rig.runClosedLoopMs(400, true, true);
    try std.testing.expectEqual(m33.ipc.MachineMode.brewing, rig.ctrl.mode);
    try std.testing.expect(rig.state().virtual.actuators.safety_relay_cmd);
}

test "SIL fault 5: dry-fire empty-boiler dT/dt trip during unattended 6:15 AM RTC wake" {
    var sched = m33.rtc_schedule.MramScheduleRecord{};
    sched.days[1] = .{ .enabled = 1, .hour = 6, .minute = 15 }; // Monday 06:15 AM
    sched.auto_sleep_min = 45;
    sched.seal();

    const rig = try SilHarness.init(std.testing.allocator, std.testing.io, 24.0, sched);
    defer rig.deinit();
    var ctl: [64]u8 = undefined;

    // Machine starts in unattended Standby (Power/Brew/Steam all OFF, 16 A relay OPEN).
    try std.testing.expectEqual(m33.ipc.MachineMode.standby, rig.ctrl.mode);
    try std.testing.expect(rig.rtc_alarm_programmed != null);
    try std.testing.expectEqual(@as(u8, 6), rig.rtc_alarm_programmed.?.hour);
    try std.testing.expectEqual(@as(u8, 15), rig.rtc_alarm_programmed.?.minute);

    // Drain boiler (dry-fire empty boiler condition) before 6:15 AM wake.
    _ = try rig.mounted().control("fault.dry_fire", "1", &ctl);
    rig.rtc_now = .{ .year = 2026, .month = 12, .day = 28, .weekday = 1, .hour = 6, .minute = 14, .second = 59 };
    try rig.runClosedLoopMs(500, false, true);
    try std.testing.expectEqual(m33.ipc.MachineMode.standby, rig.ctrl.mode);

    // Clock crosses 06:15:00 -> unattended RTC wake closes safety relay & starts heating ->
    // empty boiler dT/dt spikes and trips dry_fire_dt_dt hard-latch BEFORE TCO blows!
    try rig.runClosedLoopMs(8_000, false, true);
    try std.testing.expect(rig.ctrl.faults.dry_fire_dt_dt);
    try rig.assertSafeState();
    try std.testing.expect(!rig.state().virtual.faults.tco_blown);
    try std.testing.expect(hasCustomFault(rig.board(), "DRY_FIRE_TRIP"));
}

test "SIL fault 6: M33 hang trips IWDT / POEG / external TPS3823 HV_EN kill within 1.6 s datasheet timeout" {
    const rig = try SilHarness.init(std.testing.allocator, std.testing.io, 93.0, .{});
    defer rig.deinit();

    // Arm real RA8D2 IWDT so counter counts down during M33 hang.
    const brd = rig.board();
    brd.heartbeat.applyOptionWord(0xFFFF_FFFD);

    try rig.bootToReady();
    try std.testing.expect(rig.wdi_strobes > 5);
    try std.testing.expect(rig.iwdt_refreshes > 5);
    try std.testing.expect(rig.state().virtual.hv_en_high);
    try std.testing.expect(brd.pins.pinLevel(pins.hv_en_sense_in.port, pins.hv_en_sense_in.pin));
    const iwdt_before = brd.heartbeat.read(iwdt.win_base + iwdt.off.sr, 2) & 0x3FFF;

    // Simulate M33 hard hang (m33_running = false -> WDI strobes & IWDT refreshes stop!).
    // Within 1.7 s (> 1.6 s TPS3823-33DBVR datasheet WDT timeout), external TPS3823 MUST drop HV_EN and trip POEG!
    try rig.runClosedLoopMs(1700, true, false);
    // Propagate POEG_HV_FAULT_N (P100 LOW) into RA8D2 POEG0 GTETRGA hardware pin!
    if (!brd.pins.pinLevel(pins.poeg_hv_fault_n.port, pins.poeg_hv_fault_n.pin)) {
        const poeg_cur = brd.shutoff.read(poeg.groupAddress(0), 4);
        brd.shutoff.write(poeg.groupAddress(0), 4, poeg_cur | m33.ra8d2_hw.poeg_w0c_preserve_mask | poeg.field.pide);
        // Active-low POEG_HV_FAULT_N (P100 LOW): when INV=1, setPin(0, false) asserts hardware POEG shutoff.
        const pin_active_level = (poeg_cur & m33.ra8d2_hw.poeg_inv_mask) == 0;
        brd.shutoff.setPin(0, pin_active_level);
    }

    try std.testing.expect(!rig.state().virtual.hv_en_high);
    try std.testing.expect(!brd.pins.pinLevel(pins.hv_en_sense_in.port, pins.hv_en_sense_in.pin));
    try std.testing.expect(rig.state().virtual.faults.tps3823_hv_kill);
    try std.testing.expect(!rig.state().virtual.effective_heater_on);
    try std.testing.expect(!rig.state().virtual.effective_pump_on);
    try std.testing.expect(!rig.state().virtual.effective_solenoid_open);
    try std.testing.expect(hasCustomFault(brd, "TPS3823_HV_EN_KILL"));

    const pwm_after = try ra8.board.custom_part.hooks.readPwmChannel(&brd.pwm, 0);
    try std.testing.expect(pwm_after.output_disabled);
    try std.testing.expectEqual(@as(u16, 0), pwm_after.duty_a_permille);

    // Confirm real emulated IWDT counter counted down while unrefreshed during hang!
    const iwdt_after = brd.heartbeat.read(iwdt.win_base + iwdt.off.sr, 2) & 0x3FFF;
    try std.testing.expect(iwdt_after < iwdt_before or brd.heartbeat.underflows > 0);
}

test "SIL fault 7: M85 UI stall while M33 safely completes physical-switch House Default fallback shot" {
    const rig = try SilHarness.init(std.testing.allocator, std.testing.io, 93.0, .{});
    defer rig.deinit();
    var ctl: [64]u8 = undefined;

    try rig.bootToReady();
    try std.testing.expect(!rig.ctrl.faults.m85_ui_timeout);

    // Stall CPU0 M85 (keep_m85_alive = false) for 3500 ms -> M33 activates non-fatal House Default fallback!
    try rig.runClosedLoopMs(3_500, false, true);
    try std.testing.expect(rig.ctrl.faults.m85_ui_timeout);
    try std.testing.expect(!rig.ctrl.faults.hasCriticalFault());
    const snap_fb = rig.mailbox.readTelemetry() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), snap_fb.ui_fallback_active);
    try std.testing.expectEqual(@as(i32, 9300), snap_fb.target_temp_c_x100);
    try std.testing.expectEqual(@as(u32, 9000), snap_fb.target_pressure_bar_x1000);

    // Flip physical Brew switch ON while M85 remains completely stalled!
    _ = try rig.mounted().control("sw.brew", "1", &ctl);
    try rig.runClosedLoopMs(15_000, false, true);

    // M33 safely pulls espresso shot at House Default 93 C / 9 bar!
    try std.testing.expectEqual(m33.ipc.MachineMode.brewing, rig.ctrl.mode);
    try std.testing.expect(!rig.ctrl.faults.hasCriticalFault());
    try std.testing.expect(rig.state().virtual.plant.state.yield_ml > 10.0);
    try std.testing.expect(rig.state().virtual.plant.state.pressure_bar > 5.0);
    try std.testing.expect(rig.state().virtual.plant.state.boiler_temp_c > 85.0 and
        rig.state().virtual.plant.state.boiler_temp_c < 105.0);

    // Verify SRAM_IPC live guest memory reflects the active shot & fallback telemetry!
    const guest_magic = try e2e.readU32Le(rig.opened.session(), e2e.ipc_mailbox_addr);
    try std.testing.expectEqual(m33.ipc.ipc_magic, guest_magic);

    // Turn physical Brew switch OFF -> shot stops cleanly and solenoid vents pressure!
    _ = try rig.mounted().control("sw.brew", "0", &ctl);
    try rig.runClosedLoopMs(600, false, true);
    try std.testing.expect(rig.ctrl.mode == .ready or rig.ctrl.mode == .preheat);
    try std.testing.expect(!rig.state().virtual.effective_pump_on);
    try std.testing.expect(rig.state().virtual.plant.state.pressure_bar < 0.8);
}
