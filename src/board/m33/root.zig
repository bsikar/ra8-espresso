//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Public module root and integrated zero-heap RA8D2 Cortex-M33 espresso safety
//! and real-time control core (RA8FW-2083).
//!
//! Physically isolated from Cortex-M85 UI/network core:
//!   - Owns all 120 V / 60 Hz (or 230 V / 50 Hz) mains actuators (H11AA1 zero-cross ISR,
//!     full-cycle Bresenham boiler SSR & ULKA PSM, 3-way solenoid, optional 24 V BLDC PWM)
//!   - Owns MAX31865 PT1000 RTD (4.02 kOhm R_REF) + ADC_B ratiometric 0-16 bar pressure
//!   - Enforces IEC 60335-1 OFF->ON edge-arming dry-contact switches, latching Power rocker
//!     edge transitions, bounded 15 min Steam auto-standby, configurable 60-90 s shot timeout,
//!     Brew toggle spam/energy guard, post-steam Cooldown, Brew+Steam Hot Water refill,
//!     Auto-Backflush & Descale interlocks, DreamSteam micro-pulse replenishment, ULKA/OPV
//!     flow estimation, thermal-slope dry-fire / detached-RTD / standby runaway latches,
//!     over-pressure & empty-tank guards, and UI-independent House Default fallback
//!   - Drives POEG + IWDT + WdtSupervisor feeding external TPS3823 HV_EN
//!   - Runs local VBATT Hardware RTC wake-on-schedule (MRAM, vacation/skip flags) and
//!     configurable auto-sleep opening the 16 A mechanical safety relay in Standby (<0.5 W)

const std = @import("std");

pub const ac_zero_cross = @import("ac_zero_cross.zig");
pub const sensors = @import("sensors.zig");
pub const switches = @import("switches.zig");
pub const pid = @import("pid.zig");
pub const profile_program = @import("profile_program.zig");
pub const safety = @import("safety.zig");
pub const rtc_schedule = @import("rtc_schedule.zig");
pub const ipc = @import("ipc.zig");
pub const ra8d2_hw = @import("ra8d2_hw.zig");

pub const ControllerConfig = struct {
    ac_cfg: ac_zero_cross.AcConfig = .{},
    rtd_cfg: sensors.Max31865Config = .{},
    pressure_cfg: sensors.PressureConfig = .{},
    boiler_pid_cfg: pid.BoilerPidConfig = .{},
    safety_cfg: safety.SafetyConfig = .{},
    switch_debounce_ticks: u8 = 2,
    /// Control loop tick period in milliseconds (default 10 ms = 100 Hz).
    control_tick_ms: u32 = 10,
    /// Enable WdtSupervisor integration (disable only if caller owns global supervisor).
    use_wdt_supervisor: bool = true,
    wdt_zc_deadline_ms: u32 = 80,
    wdt_ctrl_deadline_ms: u32 = 100,
    wdt_sensor_deadline_ms: u32 = 200,
    /// Backflush cycle parameters (5 cycles x 10 s pressurize / 5 s vent).
    backflush_cycles: u8 = 5,
    backflush_on_ms: u32 = 10_000,
    backflush_off_ms: u32 = 5_000,
    /// Tightened ready-band tolerance (<= 0.5 C sustained) and grouphead soak duration.
    ready_band_c: f32 = 0.5,
    ready_sustain_ms: u32 = 30,
    heat_soak_ms: u32 = 600_000,
    /// DreamSteam ULKA pump micro-pulse replenishment when steaming >= 135 C (~3.5% duty).
    dreamsteam_enabled: bool = true,
    dreamsteam_pump_duty_permille: u16 = 35,
    /// Brew+Steam simultaneous Hot Water / Boiler Refill open-loop pump duty (60%).
    hot_water_pump_duty_permille: u16 = 600,
    /// Safe 60 C descaling soak/rinse parameters.
    descale_temp_c: f32 = 60.0,
    descale_cycles: u8 = 4,
    descale_pump_ms: u32 = 5_000,
    descale_soak_ms: u32 = 30_000,
};

/// Complete zero-heap RA8D2 Cortex-M33 espresso safety & control core.
pub const EspressoM33Controller = struct {
    cfg: ControllerConfig = .{},
    ac: ac_zero_cross.AcActuatorEngine = .{},
    rtd: sensors.Max31865Decoder = .{},
    pressure: sensors.PressureFilter = .{},
    sw: switches.SwitchManager = .{},
    boiler_pid: pid.BoilerPid = .{},
    pressure_pid: pid.PressurePid = .{},
    flow_pid: pid.FlowPid = .{},
    active_program: profile_program.ProfileProgram = .{},
    has_custom_program: bool = false,
    profile_runner: profile_program.ProfileRunner = .{},
    last_stage_phase: ipc.ActivePhase = .idle,
    last_flow_limited: bool = false,
    profile_slot_ref: ?*const profile_program.ActiveProfileSlot = null,
    scale_live_ref: ?*const profile_program.ScaleLiveBridge = null,
    slope_mon: safety.ThermalSlopeMonitor = .{},
    m85_hb: safety.M85HeartbeatMonitor = .{},
    wake: rtc_schedule.WakeScheduleController = .{},

    mode: ipc.MachineMode = .standby,
    faults: safety.FaultFlags = .{},
    active_profile: pid.ProfileId = .flat_9bar,
    brew_temp_override_c: ?f32 = null,
    steam_temp_c: f32 = pid.default_steam_temp_c,
    pressure_override_bar: ?f32 = null,

    last_temp_c: f32 = 25.0,
    raw_boiler_temp_c: f32 = 25.0,
    last_pressure_bar: f32 = 0.0,
    last_target_temp_c: f32 = pid.house_default_temp_c,
    last_target_pressure_bar: f32 = pid.house_default_pressure_bar,
    last_flow_ml_s: f32 = 0.0,
    last_heater_duty: u16 = 0,
    last_pump_duty: u16 = 0,
    last_switches: switches.SwitchState = .{},
    last_rtc: rtc_schedule.RtcDatetime = .{},

    shot_start_ms: u32 = 0,
    shot_elapsed_ms: u32 = 0,
    shot_stop_requested: bool = false,
    backflush_start_ms: u32 = 0,
    backflush_cycle_num: u8 = 0,
    descale_start_ms: u32 = 0,
    last_telemetry_ms: u32 = 0,
    last_cmd_id: u32 = 0,
    boot_count: u32 = 1,
    wdt_handles: safety.WdtTaskHandles = .{},
    wdt_active: bool = false,

    rtd_transient_err: bool = false,
    power_boot_checked: bool = false,
    cooldown_peak_temp_c: f32 = 0.0,
    steam_active_since_ms: u32 = 0,
    steam_timer_active: bool = false,
    ready_in_band_ms: u32 = 0,
    heat_soak_ms_accum: u32 = 0,
    over_pressure_accum_ms: u32 = 0,
    empty_tank_accum_ms: u32 = 0,
    last_tick_ms: u32 = 0,
    has_prev_tick: bool = false,
    brew_rate_guard: safety.BrewRateGuard = .{},

    pub fn init(
        cfg: ControllerConfig,
        mram_record: rtc_schedule.MramScheduleRecord,
        now_ms: u32,
        boot_count: u32,
    ) EspressoM33Controller {
        var self = EspressoM33Controller{
            .cfg = cfg,
            .ac = ac_zero_cross.AcActuatorEngine.init(cfg.ac_cfg),
            .rtd = sensors.Max31865Decoder.init(cfg.rtd_cfg),
            .pressure = sensors.PressureFilter.init(cfg.pressure_cfg),
            .sw = switches.SwitchManager.init(cfg.switch_debounce_ticks),
            .boiler_pid = pid.BoilerPid.init(cfg.boiler_pid_cfg),
            .slope_mon = safety.ThermalSlopeMonitor.init(cfg.safety_cfg),
            .m85_hb = safety.M85HeartbeatMonitor.init(cfg.safety_cfg.m85_heartbeat_timeout_ms),
            .wake = rtc_schedule.WakeScheduleController.loadFromMram(mram_record, now_ms),
            .boot_count = boot_count,
            .last_telemetry_ms = now_ms,
            .last_tick_ms = now_ms,
        };
        if (cfg.use_wdt_supervisor) {
            if (safety.BareMetalWdtBridge.installAndInit(
                now_ms,
                cfg.wdt_zc_deadline_ms,
                cfg.wdt_ctrl_deadline_ms,
                cfg.wdt_sensor_deadline_ms,
            )) |handles| {
                self.wdt_handles = handles;
                self.wdt_active = true;
            } else |_| {
                self.wdt_active = false;
            }
        }
        return self;
    }

    pub fn deinit(self: *EspressoM33Controller) void {
        if (self.wdt_active) {
            safety.BareMetalWdtBridge.deinit();
            self.wdt_active = false;
        }
    }

    /// Attach shared-SRAM `ActiveProfileSlot` + `ScaleLiveBridge` view (`0x2218_0000`).
    pub fn attachSharedIpcMemory(self: *EspressoM33Controller, mem: *const profile_program.SharedIpcMemory) void {
        self.profile_slot_ref = &mem.profile_slot;
        self.scale_live_ref = &mem.scale_live;
    }

    /// Latch a validated multi-stage `ProfileProgram` directly (returns false on invalid bounds).
    pub fn loadProfileProgram(self: *EspressoM33Controller, prog: profile_program.ProfileProgram) bool {
        if (!prog.isValid()) return false;
        self.active_program = prog;
        self.has_custom_program = true;
        self.brew_temp_override_c = null;
        self.pressure_override_bar = null;
        return true;
    }

    /// Initialize shared-SRAM mailbox and arm initial RTC wake alarm.
    pub fn start(self: *EspressoM33Controller, hw: ra8d2_hw.HardwareOps, mb: *ipc.SharedMailbox) void {
        mb.initM33(self.boot_count);
        self.last_rtc = hw.read_rtc(hw.ctx);
        hw.program_rtc_alarm(hw.ctx, self.wake.nextAlarmAfter(self.last_rtc));
        const cs = safety.CriticalSection.enter();
        const safe_out = self.ac.forceSafeState();
        hw.apply_actuators(hw.ctx, safe_out);
        cs.exit();
    }

    /// H11AA1 zero-cross ISR entry point (O(1), zero heap).
    pub fn onZeroCrossIsr(
        self: *EspressoM33Controller,
        now_us: u32,
        now_ms: u32,
        hw: ra8d2_hw.HardwareOps,
    ) ac_zero_cross.ActuatorOutputs {
        const cs = safety.CriticalSection.enter();
        defer cs.exit();
        if (self.wdt_active) {
            safety.BareMetalWdtBridge.checkin(self.wdt_handles.zc_isr, now_ms);
        }
        const allow = !self.faults.hasCriticalFault() and self.mode != .standby and self.mode != .fault;
        const out = self.ac.onZeroCrossIsr(now_us, allow);
        hw.apply_actuators(hw.ctx, out);
        return out;
    }

    /// Optional BLDC tachometer pulse capture ISR (O(1), zero heap).
    pub fn onTachPulseIsr(self: *EspressoM33Controller, now_us: u32) void {
        self.ac.bldc.onTachPulseIsr(now_us, self.cfg.ac_cfg);
    }

    /// Force Standby (<0.5 W, 16 A safety relay OPEN) and arm next RTC wake alarm.
    /// Marks `power_boot_checked = true` so auto-sleep or remote Standby stays asleep
    /// even if a latching physical Power rocker remains ON.
    pub fn enterStandby(self: *EspressoM33Controller, hw: ra8d2_hw.HardwareOps) void {
        self.mode = .standby;
        self.power_boot_checked = true;
        self.shot_elapsed_ms = 0;
        self.shot_stop_requested = false;
        self.backflush_cycle_num = 0;
        self.last_heater_duty = 0;
        self.last_pump_duty = 0;
        self.last_flow_ml_s = 0.0;
        self.steam_timer_active = false;
        self.ready_in_band_ms = 0;
        self.over_pressure_accum_ms = 0;
        self.empty_tank_accum_ms = 0;
        self.boiler_pid.reset();
        self.pressure_pid.reset();
        self.flow_pid.reset();
        self.profile_runner.reset();
        self.last_stage_phase = .idle;
        self.last_flow_limited = false;
        self.slope_mon.reset();
        const cs = safety.CriticalSection.enter();
        const safe_out = self.ac.forceSafeState();
        hw.apply_actuators(hw.ctx, safe_out);
        cs.exit();
        hw.program_rtc_alarm(hw.ctx, self.wake.nextAlarmAfter(self.last_rtc));
    }

    /// Transition Standby -> Preheat (or Cooldown if boiler is hot > 105 C) while
    /// enforcing IEC 60335-1 switch re-arming.
    pub fn wakeFromStandby(self: *EspressoM33Controller, now_ms: u32) void {
        if (self.faults.hasCriticalFault()) {
            self.mode = .fault;
            return;
        }
        self.power_boot_checked = true;
        self.sw.requireEdgeRearm();
        self.wake.noteActivity(now_ms);
        self.slope_mon.reset();
        self.boiler_pid.reset();
        self.pressure_pid.reset();
        self.ready_in_band_ms = 0;
        self.steam_timer_active = false;
        if (self.raw_boiler_temp_c > self.cfg.safety_cfg.max_brew_boiler_c) {
            self.mode = .cooldown;
            self.cooldown_peak_temp_c = self.raw_boiler_temp_c;
        } else {
            self.mode = .preheat;
        }
    }

    fn syncRearmedSwitches(self: *EspressoM33Controller) void {
        self.faults.power_on_brew_latched = self.sw.power_on_brew_latched;
        self.faults.power_on_steam_latched = self.sw.power_on_steam_latched;
        self.last_switches.brew_armed = self.sw.brew_armed;
        self.last_switches.steam_armed = self.sw.steam_armed;
        self.last_switches.brew_active = self.sw.brew_db.stable and self.sw.brew_armed;
        self.last_switches.steam_active = self.sw.steam_db.stable and self.sw.steam_armed;
        self.last_switches.power_on_brew_latched = self.sw.power_on_brew_latched;
        self.last_switches.power_on_steam_latched = self.sw.power_on_steam_latched;
    }

    /// Deterministic control-loop tick (e.g., 100 Hz / 10 ms).
    pub fn stepControlTick(
        self: *EspressoM33Controller,
        now_ms: u32,
        now_us: u32,
        hw: ra8d2_hw.HardwareOps,
        mb: *ipc.SharedMailbox,
    ) ac_zero_cross.ActuatorOutputs {
        const step_dt_ms: u32 = if (self.has_prev_tick)
            @max(@as(u32, 1), @min(safety.elapsedSince(now_ms, self.last_tick_ms), 1_000))
        else
            self.cfg.control_tick_ms;
        self.last_tick_ms = now_ms;
        self.has_prev_tick = true;

        // 1. Sample RTC, MAX31865 PT1000 RTD, ADC_B pressure, and dry-contact switches.
        self.last_rtc = hw.read_rtc(hw.ctx);
        const rtd_raw = hw.read_max31865(hw.ctx);
        const rtd_sample = if (rtd_raw.spi_ok)
            self.rtd.decode(rtd_raw.rtd_msb, rtd_raw.rtd_lsb, rtd_raw.fault_reg)
        else
            self.rtd.recordSpiError();

        const press_sample = self.pressure.update(hw.read_pressure_adc(hw.ctx));
        const sw_state = self.sw.sample(hw.read_switches(hw.ctx));
        self.last_switches = sw_state;

        if (self.wdt_active) {
            safety.BareMetalWdtBridge.checkin(self.wdt_handles.sensor_poll, now_ms);
        }

        // 2. Process M85 IPC commands & heartbeat (runs even on stuck odd seqlock!).
        self.processIpc(now_ms, hw, mb);

        // 3. Latch sensor, switch, AC zero-cross, BLDC, pressure, and thermal faults.
        self.rtd_transient_err = rtd_sample.spi_transient_err;
        switch (rtd_sample.fault) {
            .none => {
                if (!rtd_sample.spi_transient_err) {
                    self.last_temp_c = rtd_sample.temp_c;
                    self.raw_boiler_temp_c = rtd_sample.boiler_temp_c;
                }
            },
            .open => self.faults.rtd_open = true,
            .short => self.faults.rtd_short = true,
            .out_of_range => self.faults.rtd_oor = true,
            .spi_fail => self.faults.rtd_spi_fail = true,
        }
        self.faults.pressure_fault = press_sample.fault;
        if (!press_sample.fault) {
            self.last_pressure_bar = press_sample.filtered_bar;
        }
        self.faults.power_on_brew_latched = sw_state.power_on_brew_latched;
        self.faults.power_on_steam_latched = sw_state.power_on_steam_latched;

        // Check AC zero-cross health whenever active (relay closed or attempting to heat).
        if (self.mode != .standby) {
            const zc = self.ac.pollHealth(now_us);
            if (zc.missing) self.faults.zero_cross_missing = true;
            if (zc.freq_oor) self.faults.zero_cross_freq_oor = true;
            if (self.cfg.ac_cfg.pump_mode == .bldc_pwm and self.ac.bldc.stalled) {
                self.faults.bldc_stall = true;
            }
        }

        // Over-pressure critical guard (>= 13.5 bar for >= 1.5 s).
        if (!press_sample.fault and self.last_pressure_bar >= self.cfg.safety_cfg.over_pressure_bar) {
            self.over_pressure_accum_ms = self.over_pressure_accum_ms +| step_dt_ms;
            if (self.over_pressure_accum_ms >= self.cfg.safety_cfg.over_pressure_ms) {
                self.faults.over_pressure = true;
            }
        } else {
            self.over_pressure_accum_ms = 0;
        }

        // Recoverable empty-tank guard (pump >= 70% & pressure < 0.8 bar for 5 s).
        const pumping_mode = self.mode == .brewing or self.mode == .backflush or
            self.mode == .hot_water or self.mode == .descale;
        if (pumping_mode and !press_sample.fault and
            self.last_pump_duty >= self.cfg.safety_cfg.empty_tank_min_pump_duty and
            self.last_pressure_bar < self.cfg.safety_cfg.empty_tank_max_pressure_bar)
        {
            self.empty_tank_accum_ms = self.empty_tank_accum_ms +| step_dt_ms;
            if (self.empty_tank_accum_ms >= self.cfg.safety_cfg.empty_tank_ms) {
                self.faults.empty_tank = true;
            }
        } else {
            self.empty_tank_accum_ms = 0;
        }

        // Thermal-slope dT/dt dry-fire, detached-RTD, and stuck-SSR runaway monitor.
        // Runs EVEN in `.standby` so a welded SSR + stuck relay triggers `heater_runaway`!
        var slope_verdict = safety.ThermalSlopeMonitor.SlopeVerdict{};
        if (rtd_sample.fault == .none and !rtd_sample.spi_transient_err) {
            const below_target_no_flow = (self.mode == .preheat or self.mode == .ready or self.mode == .steaming) and
                (self.raw_boiler_temp_c < self.last_target_temp_c - 2.0) and
                (self.last_pump_duty == 0);
            slope_verdict = self.slope_mon.updateWithContext(
                now_ms,
                self.raw_boiler_temp_c,
                self.last_heater_duty,
                below_target_no_flow,
            );
            if (slope_verdict.dry_fire) self.faults.dry_fire_dt_dt = true;
            if (slope_verdict.heater_runaway) self.faults.heater_runaway = true;
            if (slope_verdict.rtd_detached) self.faults.rtd_detached = true;
        }

        // Over-temperature ceilings using un-offset physical `raw_boiler_temp_c`:
        //   - >= 152.0 C (`abs_max_boiler_c` < 155 C thermostat): unconditional hard-latch `over_temp`
        //   - In `.cooldown`: heater is strictly 0; trip `over_temp` if temp rises above cooldown floor
        //   - In non-steam active modes above 105 C: trip `over_temp` if heating commanded, else `.cooldown`
        if (self.raw_boiler_temp_c >= self.cfg.safety_cfg.abs_max_boiler_c) {
            self.faults.over_temp = true;
        } else if (self.mode == .cooldown) {
            if (self.raw_boiler_temp_c > self.cfg.safety_cfg.max_brew_boiler_c) {
                if (self.raw_boiler_temp_c > self.cooldown_peak_temp_c + 1.5 or
                    (slope_verdict.window_closed and slope_verdict.rate_c_per_s >= self.cfg.safety_cfg.runaway_rate_c_per_s))
                {
                    self.faults.over_temp = true;
                } else if (self.raw_boiler_temp_c < self.cooldown_peak_temp_c) {
                    self.cooldown_peak_temp_c = self.raw_boiler_temp_c;
                }
            }
        } else if (self.mode != .standby and self.mode != .steaming and self.mode != .fault and !sw_state.steam_active) {
            if (self.raw_boiler_temp_c > self.cfg.safety_cfg.max_brew_boiler_c) {
                if (self.last_heater_duty > 0) {
                    self.faults.over_temp = true;
                } else {
                    self.mode = .cooldown;
                    self.cooldown_peak_temp_c = self.raw_boiler_temp_c;
                }
            }
        }

        // Clear recoverable brew latches once physical Brew switch is turned OFF.
        if (!sw_state.brew_raw_on) {
            self.faults.shot_timeout = false;
            self.faults.empty_tank = false;
            self.shot_stop_requested = false;
        }

        // 4. Activity tracking, latching Power rocker edges, Steam timeout & Standby transitions.
        // Note: Steam switch left ON does NOT continuously reset auto-sleep.
        if (sw_state.any_activity or sw_state.brew_active) {
            self.wake.noteActivity(now_ms);
        }

        // One-time cold-boot check if latching Power rocker was already ON at wall plug-in.
        if (!self.power_boot_checked) {
            self.power_boot_checked = true;
            if (!self.faults.hasCriticalFault() and self.mode == .standby and sw_state.power_on) {
                self.wakeFromStandby(now_ms);
                self.syncRearmedSwitches();
            }
        }

        if (self.faults.hasCriticalFault()) {
            self.mode = .fault;
        } else if (self.mode == .standby) {
            // Wake ONLY on local VBATT RTC schedule or physical Power OFF->ON rising edge!
            // Auto-sleep or remote IPC Standby stays asleep while Power rocker remains ON.
            if (self.wake.checkWakeMatch(self.last_rtc) or sw_state.power_rising_edge) {
                self.wakeFromStandby(now_ms);
                self.syncRearmedSwitches();
            }
        } else {
            // Physical Power rocker ON -> OFF immediately enters Standby (cancels shots/steam/backflush).
            if (sw_state.power_falling_edge) {
                self.enterStandby(hw);
            } else if (self.wake.isAutoSleepExpired(now_ms)) {
                self.enterStandby(hw);
            } else if (sw_state.steam_active and !sw_state.brew_active) {
                if (!self.steam_timer_active) {
                    self.steam_timer_active = true;
                    self.steam_active_since_ms = now_ms;
                } else if (safety.elapsedSince(now_ms, self.steam_active_since_ms) >= self.cfg.safety_cfg.max_continuous_steam_ms) {
                    // Bounded continuous steam inactivity guard -> auto-standby.
                    self.enterStandby(hw);
                }
            } else {
                self.steam_timer_active = false;
            }
        }

        // 5. Run control state machine and atomically apply actuator outputs under PRIMASK guard.
        const cs = safety.CriticalSection.enter();
        const out = self.runControlState(now_ms, now_us, step_dt_ms, self.last_switches);
        hw.apply_actuators(hw.ctx, out);
        cs.exit();

        // 6. Watchdog rail: check in control loop and evaluate POEG + IWDT + TPS3823.
        if (self.wdt_active) {
            safety.BareMetalWdtBridge.checkin(self.wdt_handles.control_loop, now_ms);
            const rail = safety.BareMetalWdtBridge.evaluateRail(now_ms, self.faults.hasCriticalFault());
            if (!rail.supervisor_healthy) {
                self.faults.wdt_missed = true;
                self.mode = .fault;
                const cs_wdt = safety.CriticalSection.enter();
                hw.apply_actuators(hw.ctx, self.ac.forceSafeState());
                cs_wdt.exit();
            }
            if (rail.assert_poeg_shutoff) {
                self.faults.poeg_tripped = true;
                hw.set_poeg_shutoff(hw.ctx, true);
            } else {
                hw.set_poeg_shutoff(hw.ctx, false);
            }
            if (rail.feed_iwdt) hw.refresh_iwdt(hw.ctx);
            if (rail.strobe_tps3823_wdi) hw.strobe_tps3823_wdi(hw.ctx);
        } else if (self.faults.hasCriticalFault()) {
            self.faults.poeg_tripped = true;
            hw.set_poeg_shutoff(hw.ctx, true);
        } else {
            hw.set_poeg_shutoff(hw.ctx, false);
            hw.refresh_iwdt(hw.ctx);
            hw.strobe_tps3823_wdi(hw.ctx);
        }

        // 7. Publish 20 Hz telemetry snapshot to shared-SRAM mailbox.
        if (safety.elapsedSince(now_ms, self.last_telemetry_ms) >= ipc.telemetry_period_ms or self.mode == .fault) {
            self.last_telemetry_ms = now_ms;
            self.publishTelemetry(now_ms, mb);
        }

        return self.ac.outputs;
    }

    fn effectiveProfile(self: *const EspressoM33Controller) pid.EspressoProfile {
        // UI-independent House Default fallback (93 C / 9 bar flat) if M85 UI stalled.
        if (self.m85_hb.fallback_active) {
            return pid.curated_profiles[@backingInt(pid.ProfileId.flat_9bar)];
        }
        var prof = pid.curated_profiles[@backingInt(self.active_profile)];
        if (self.brew_temp_override_c) |t| prof.brew_temp_c = t;
        if (self.pressure_override_bar) |p| {
            // Scale decline & preinfusion proportionally rather than smashing end_bar = peak_bar.
            const scale = if (prof.peak_bar > 0.1) p / prof.peak_bar else 1.0;
            prof.peak_bar = p;
            prof.end_bar = std.math.clamp(prof.end_bar * scale, pid.min_pressure_bar, p);
            if (prof.preinfusion_ms == 0) {
                prof.preinfusion_bar = p;
            } else {
                prof.preinfusion_bar = std.math.clamp(prof.preinfusion_bar * scale, 0.5, p);
            }
        }
        return prof;
    }

    pub fn effectiveProgram(self: *const EspressoM33Controller) profile_program.ProfileProgram {
        if (self.m85_hb.fallback_active) {
            return profile_program.fromEspressoProfile(pid.curated_profiles[@backingInt(pid.ProfileId.flat_9bar)]);
        }
        if (self.has_custom_program and self.active_program.isValid()) {
            var prog = self.active_program;
            if (self.brew_temp_override_c) |t| {
                prog.default_temp_c_x100 = pid.safeRoundToI32(t * 100.0, 8000.0, 10500.0);
            }
            return prog;
        }
        return profile_program.fromEspressoProfile(self.effectiveProfile());
    }

    fn heaterGated(self: *const EspressoM33Controller, duty: u16, ceiling_c: f32) u16 {
        // Withhold heater during 2-tick transient SPI read glitches or above ceiling.
        if (self.rtd_transient_err or !self.rtd.has_good_sample) return 0;
        if (self.raw_boiler_temp_c >= ceiling_c) return 0;
        return duty;
    }

    fn runControlState(
        self: *EspressoM33Controller,
        now_ms: u32,
        now_us: u32,
        step_dt_ms: u32,
        sw_state: switches.SwitchState,
    ) ac_zero_cross.ActuatorOutputs {
        if (self.faults.hasCriticalFault() or self.mode == .fault) {
            self.mode = .fault;
            self.backflush_cycle_num = 0;
            self.last_heater_duty = 0;
            self.last_pump_duty = 0;
            self.last_flow_ml_s = 0.0;
            return self.ac.forceSafeState();
        }
        if (self.mode == .standby) {
            self.backflush_cycle_num = 0;
            self.last_heater_duty = 0;
            self.last_pump_duty = 0;
            self.last_flow_ml_s = 0.0;
            if (self.raw_boiler_temp_c < 60.0) {
                self.heat_soak_ms_accum = 0;
            }
            return self.ac.forceSafeState();
        }

        const dt_s: f32 = @as(f32, @floatFromInt(self.cfg.control_tick_ms)) / 1000.0;
        const prof = self.effectiveProfile();
        const prog = self.effectiveProgram();
        const base_brew_temp_c = if (self.has_custom_program and !self.m85_hb.fallback_active)
            prog.defaultTempC()
        else
            prof.brew_temp_c;
        const max_shot = self.cfg.safety_cfg.effectiveMaxShotMs();

        // Update grouphead thermal soak accumulator when boiler is near or above brew temperature.
        if (self.raw_boiler_temp_c >= prof.brew_temp_c - 2.0) {
            self.heat_soak_ms_accum = @min(self.heat_soak_ms_accum +| step_dt_ms, self.cfg.heat_soak_ms);
        } else if (self.raw_boiler_temp_c < 60.0) {
            self.heat_soak_ms_accum = self.heat_soak_ms_accum -| step_dt_ms;
        }

        // 1. Brew + Steam simultaneous: Hot Water / Post-Steam Boiler Refill mode.
        // Solenoid stays STRICTLY CLOSED so hot steam never flashes into the grouphead.
        if (sw_state.brew_active and sw_state.steam_active and !self.faults.blocksBrew() and !self.shot_stop_requested) {
            if (self.mode != .hot_water) {
                self.mode = .hot_water;
                self.shot_start_ms = now_ms;
                self.shot_elapsed_ms = 0;
                self.backflush_cycle_num = 0;
            } else {
                self.shot_elapsed_ms = safety.elapsedSince(now_ms, self.shot_start_ms);
            }
            if (self.shot_elapsed_ms >= max_shot) {
                self.faults.shot_timeout = true;
                self.mode = if (self.raw_boiler_temp_c > prof.brew_temp_c + 2.0) .cooldown else .ready;
                self.cooldown_peak_temp_c = self.raw_boiler_temp_c;
                self.last_pump_duty = 0;
                self.last_heater_duty = 0;
                self.last_flow_ml_s = 0.0;
                return self.ac.setCommands(now_us, true, true, 0, 0, false);
            }
            const pump_duty = self.cfg.hot_water_pump_duty_permille;
            self.last_target_temp_c = prof.brew_temp_c;
            self.last_target_pressure_bar = 0.0;
            self.last_pump_duty = pump_duty;
            self.last_heater_duty = 0; // Heater strictly OFF during hot-water refill / cooldown
            self.last_flow_ml_s = pid.estimateFlowMlPerS(
                pump_duty,
                self.last_pressure_bar,
                true,
                self.faults.empty_tank,
                self.faults.pressure_fault,
                false,
            );
            return self.ac.setCommands(now_us, true, true, 0, pump_duty, false);
        }

        // 2. Physical Brew switch extraction (works identically even if M85 crashed).
        // Never allow normal brewing while boiler is above brew ceiling (> 105 C).
        if (sw_state.brew_active and !sw_state.steam_active and
            !self.faults.blocksBrew() and !self.shot_stop_requested and
            self.raw_boiler_temp_c <= self.cfg.safety_cfg.max_brew_boiler_c)
        {
            if (self.mode != .brewing) {
                if (!self.brew_rate_guard.recordStart(now_ms, self.cfg.safety_cfg.max_brew_toggles_per_min)) {
                    // Toggle spam rate limit tripped -> reject start cleanly.
                    self.faults.shot_timeout = true;
                    self.mode = .ready;
                    self.last_pump_duty = 0;
                    self.last_flow_ml_s = 0.0;
                    const h_duty = self.heaterGated(
                        self.boiler_pid.stepWithFlow(prof.brew_temp_c, self.last_temp_c, dt_s, 0.0),
                        self.cfg.safety_cfg.max_brew_boiler_c,
                    );
                    self.last_heater_duty = h_duty;
                    return self.ac.setCommands(now_us, true, true, h_duty, 0, false);
                }
                self.mode = .brewing;
                self.shot_start_ms = now_ms;
                self.shot_elapsed_ms = 0;
                self.backflush_cycle_num = 0;
                self.pressure_pid.reset();
                self.flow_pid.reset();
                self.profile_runner.reset();
                self.last_flow_limited = false;
            } else {
                self.shot_elapsed_ms = safety.elapsedSince(now_ms, self.shot_start_ms);
            }

            // Mid-shot pressure sensor fault -> cleanly abort and vent 3-way solenoid!
            if (self.faults.pressure_fault) {
                self.mode = .ready;
                self.shot_stop_requested = true;
                self.last_pump_duty = 0;
                self.last_flow_ml_s = 0.0;
                const h_duty = self.heaterGated(
                    self.boiler_pid.stepWithFlow(prof.brew_temp_c, self.last_temp_c, dt_s, 0.0),
                    self.cfg.safety_cfg.max_brew_boiler_c,
                );
                self.last_heater_duty = h_duty;
                return self.ac.setCommands(now_us, true, true, h_duty, 0, false);
            }

            const energy_exceeded = self.brew_rate_guard.updateEnergy(
                true,
                step_dt_ms,
                self.cfg.safety_cfg.max_cumulative_brew_ms,
            );
            if (self.shot_elapsed_ms >= max_shot or energy_exceeded) {
                // Hard shot timeout or cumulative energy cap: stop pump and vent solenoid immediately.
                self.faults.shot_timeout = true;
                self.mode = .ready;
                self.last_pump_duty = 0;
                self.last_flow_ml_s = 0.0;
                const h_duty = self.heaterGated(
                    self.boiler_pid.stepWithFlow(prof.brew_temp_c, self.last_temp_c, dt_s, 0.0),
                    self.cfg.safety_cfg.max_brew_boiler_c,
                );
                self.last_heater_duty = h_duty;
                return self.ac.setCommands(now_us, true, true, h_duty, 0, false);
            }

            var fb = profile_program.SensorFeedback{
                .pressure_bar = self.last_pressure_bar,
                .flow_ml_s = self.last_flow_ml_s,
                .volume_ml = self.profile_runner.shot_volume_ml,
            };
            if (self.scale_live_ref) |sref| {
                if (sref.read()) |s_snap| {
                    if (s_snap.valid != 0 and s_snap.connected != 0) {
                        fb.weight_g = @as(f32, @floatFromInt(s_snap.weight_g_x10)) / 10.0;
                        fb.scale_valid = true;
                    }
                }
            }
            const sp = self.profile_runner.step(&prog, step_dt_ms, fb);
            self.last_stage_phase = sp.phase;
            self.last_target_temp_c = sp.target_temp_c;
            self.last_target_pressure_bar = if (sp.mode == .pressure)
                sp.target_value
            else if (sp.limit_value > 0.0)
                sp.limit_value
            else
                prof.peak_bar;

            const dual = pid.stepDualLoop(
                &self.pressure_pid,
                &self.flow_pid,
                sp.mode == .flow,
                sp.target_value,
                sp.limit_value,
                self.last_pressure_bar,
                self.last_flow_ml_s,
                dt_s,
            );
            self.last_flow_limited = dual.limited_by_cross_loop;
            const est_flow = pid.estimateFlowMlPerS(
                dual.pump_duty,
                self.last_pressure_bar,
                sp.solenoid_open,
                self.faults.empty_tank,
                self.faults.pressure_fault,
                false,
            );
            self.profile_runner.addVolume(est_flow * dt_s);
            const heater_duty = self.heaterGated(
                self.boiler_pid.stepWithFlow(sp.target_temp_c, self.last_temp_c, dt_s, est_flow),
                self.cfg.safety_cfg.max_brew_boiler_c,
            );
            self.last_pump_duty = dual.pump_duty;
            self.last_flow_ml_s = est_flow;
            self.last_heater_duty = heater_duty;
            return self.ac.setCommands(now_us, true, true, heater_duty, dual.pump_duty, sp.solenoid_open);
        }

        // Decay cumulative brew energy while not actively brewing.
        _ = self.brew_rate_guard.updateEnergy(false, step_dt_ms, self.cfg.safety_cfg.max_cumulative_brew_ms);

        // 3. Active Auto-Backflush cycle with full safety interlocks.
        if (self.mode == .backflush) {
            const bf_elapsed = safety.elapsedSince(now_ms, self.backflush_start_ms);
            const cycle_ms = self.cfg.backflush_on_ms + self.cfg.backflush_off_ms;
            const total_ms = cycle_ms * @as(u32, self.cfg.backflush_cycles);
            const abort_bf = bf_elapsed >= total_ms or
                self.shot_stop_requested or
                self.faults.blocksBrew() or
                self.faults.pressure_fault or
                self.faults.over_pressure or
                self.raw_boiler_temp_c > 110.0 or
                sw_state.steam_active or
                sw_state.brew_active;
            if (abort_bf) {
                self.mode = .ready;
                self.backflush_cycle_num = 0;
                self.last_pump_duty = 0;
                self.last_flow_ml_s = 0.0;
            } else {
                const in_cycle = bf_elapsed % cycle_ms;
                const pressurize = in_cycle < self.cfg.backflush_on_ms;
                const pump_duty: u16 = if (pressurize) 1000 else 0;
                const cycle_idx: u32 = (bf_elapsed / @max(cycle_ms, 1)) + 1;
                self.backflush_cycle_num = @intCast(@min(cycle_idx, self.cfg.backflush_cycles));
                // Blind basket = strictly zero flow feedforward!
                const heater_duty = self.heaterGated(
                    self.boiler_pid.stepWithFlow(prof.brew_temp_c, self.last_temp_c, dt_s, 0.0),
                    self.cfg.safety_cfg.max_brew_boiler_c,
                );
                self.last_pump_duty = pump_duty;
                self.last_flow_ml_s = 0.0;
                self.last_heater_duty = heater_duty;
                self.shot_elapsed_ms = bf_elapsed;
                return self.ac.setCommands(now_us, true, true, heater_duty, pump_duty, pressurize);
            }
        }
        self.backflush_cycle_num = 0;

        // 4. Safe 60 C Descale soak/rinse mode (solenoid CLOSED; exits through steam wand).
        if (self.mode == .descale) {
            const ds_elapsed = safety.elapsedSince(now_ms, self.descale_start_ms);
            const cycle_ms = self.cfg.descale_pump_ms + self.cfg.descale_soak_ms;
            const total_ms = cycle_ms * @as(u32, self.cfg.descale_cycles);
            const abort_ds = ds_elapsed >= total_ms or
                self.shot_stop_requested or
                self.faults.blocksBrew() or
                self.faults.over_pressure or
                self.raw_boiler_temp_c > 110.0 or
                sw_state.steam_active or
                sw_state.brew_active;
            if (abort_ds) {
                self.mode = .preheat;
                self.last_pump_duty = 0;
                self.last_flow_ml_s = 0.0;
            } else {
                const in_cycle = ds_elapsed % @max(cycle_ms, 1);
                const pump_duty: u16 = if (in_cycle < self.cfg.descale_pump_ms) 500 else 0;
                self.last_target_temp_c = self.cfg.descale_temp_c;
                self.last_target_pressure_bar = 0.0;
                const heater_duty = self.heaterGated(
                    self.boiler_pid.stepWithFlow(self.cfg.descale_temp_c, self.raw_boiler_temp_c, dt_s, 0.0),
                    self.cfg.descale_temp_c + 2.0,
                );
                self.last_heater_duty = heater_duty;
                self.last_pump_duty = pump_duty;
                self.last_flow_ml_s = pid.estimateFlowMlPerS(
                    pump_duty,
                    self.last_pressure_bar,
                    pump_duty > 0,
                    self.faults.empty_tank,
                    self.faults.pressure_fault,
                    false,
                );
                self.shot_elapsed_ms = ds_elapsed;
                return self.ac.setCommands(now_us, true, true, heater_duty, pump_duty, false);
            }
        }

        // 5. Steam / DreamSteam mode when physical Steam switch is active.
        if (sw_state.steam_active and !sw_state.brew_active) {
            self.mode = .steaming;
            self.shot_elapsed_ms = 0;
            self.last_target_temp_c = self.steam_temp_c;
            self.last_target_pressure_bar = 0.0;
            // Steam PID regulates raw physical boiler temp so brew offset never pushes past 150 C.
            const heater_duty = self.heaterGated(
                self.boiler_pid.stepWithFlow(self.steam_temp_c, self.raw_boiler_temp_c, dt_s, 0.0),
                self.cfg.safety_cfg.max_steam_boiler_c,
            );
            // DreamSteam micro-pulse ULKA replenishment (~3.5% Bresenham duty at >= 135 C).
            const ds_pump_duty: u16 = if (self.cfg.dreamsteam_enabled and
                self.raw_boiler_temp_c >= 135.0 and
                !self.faults.empty_tank and
                !self.faults.bldc_stall and
                !self.faults.over_pressure)
                self.cfg.dreamsteam_pump_duty_permille
            else
                0;
            self.last_heater_duty = heater_duty;
            self.last_pump_duty = ds_pump_duty;
            self.last_flow_ml_s = 0.0;
            return self.ac.setCommands(now_us, true, true, heater_duty, ds_pump_duty, false);
        }

        // 6. Post-Steam or Hot-Boot Cooldown: heater strictly 0 until cooled near brew target!
        const cooldown_exit_c = @min(prof.brew_temp_c + 2.0, self.cfg.safety_cfg.max_brew_boiler_c);
        if ((self.mode == .steaming or self.mode == .cooldown) and self.raw_boiler_temp_c > cooldown_exit_c) {
            if (self.mode != .cooldown) {
                self.mode = .cooldown;
                self.cooldown_peak_temp_c = self.raw_boiler_temp_c;
                self.boiler_pid.reset();
            }
            self.shot_elapsed_ms = 0;
            self.ready_in_band_ms = 0;
            self.last_target_temp_c = prof.brew_temp_c;
            self.last_target_pressure_bar = 0.0;
            self.last_heater_duty = 0;
            self.last_pump_duty = 0;
            self.last_flow_ml_s = 0.0;
            return self.ac.setCommands(now_us, true, true, 0, 0, false);
        }

        // 7. Preheat / Ready thermal hold with tightened <= 0.5 C sustained ready band.
        self.shot_elapsed_ms = 0;
        self.last_target_temp_c = base_brew_temp_c;
        self.last_target_pressure_bar = if (self.has_custom_program and !self.m85_hb.fallback_active)
            prog.nominalPeakPressureBar()
        else
            prof.peak_bar;
        const temp_err = @abs(base_brew_temp_c - self.last_temp_c);
        if (temp_err <= self.cfg.ready_band_c) {
            self.ready_in_band_ms = self.ready_in_band_ms +| step_dt_ms;
            if (self.ready_in_band_ms >= self.cfg.ready_sustain_ms) {
                self.mode = .ready;
            } else if (self.mode != .ready) {
                self.mode = .preheat;
            }
        } else if (self.mode == .ready and temp_err <= self.cfg.ready_band_c + 0.3) {
            // Small hysteresis prevents jittering around the 0.5 C boundary.
            self.mode = .ready;
        } else {
            self.ready_in_band_ms = 0;
            self.mode = .preheat;
        }

        const heater_duty = self.heaterGated(
            self.boiler_pid.stepWithFlow(base_brew_temp_c, self.last_temp_c, dt_s, 0.0),
            self.cfg.safety_cfg.max_brew_boiler_c,
        );
        self.last_heater_duty = heater_duty;
        self.last_pump_duty = 0;
        self.last_flow_ml_s = 0.0;
        return self.ac.setCommands(now_us, true, true, heater_duty, 0, false);
    }

    fn processIpc(self: *EspressoM33Controller, now_ms: u32, hw: ra8d2_hw.HardwareOps, mb: *ipc.SharedMailbox) void {
        const maybe_cmd = mb.readCommand();
        // ALWAYS update M85 heartbeat monitor even when `readCommand()` returns null
        // (e.g. M85 crashed mid-seqlock write leaving `command.seq` stuck odd!).
        const remote_hb = if (maybe_cmd) |c| c.m85_heartbeat_ms else self.m85_hb.last_seen_hb;
        const stale = self.m85_hb.update(now_ms, remote_hb);
        self.faults.m85_ui_timeout = stale;

        const cmd = maybe_cmd orelse return;
        if (cmd.cmd_id == 0 or cmd.cmd_id == self.last_cmd_id) return;
        self.last_cmd_id = cmd.cmd_id;
        self.wake.noteActivity(now_ms);

        const ctype = std.enums.fromInt(ipc.CommandType, cmd.cmd_type) orelse {
            mb.writeAck(cmd.cmd_id, .unknown_cmd);
            return;
        };

        switch (ctype) {
            .none => mb.writeAck(cmd.cmd_id, .ok),
            .select_profile => {
                const pid_enum = std.enums.fromInt(pid.ProfileId, cmd.profile_id) orelse {
                    mb.writeAck(cmd.cmd_id, .rejected_range);
                    return;
                };
                self.active_profile = pid_enum;
                self.has_custom_program = false;
                self.brew_temp_override_c = null;
                self.pressure_override_bar = null;
                mb.writeAck(cmd.cmd_id, .ok);
            },
            .set_mode => {
                if (cmd.requested_mode == @backingInt(ipc.MachineMode.standby)) {
                    self.enterStandby(hw);
                    mb.writeAck(cmd.cmd_id, .ok);
                } else if (cmd.requested_mode == @backingInt(ipc.MachineMode.preheat)) {
                    if (self.faults.hasCriticalFault()) {
                        mb.writeAck(cmd.cmd_id, .rejected_fault);
                    } else {
                        if (self.mode == .standby) {
                            self.wakeFromStandby(now_ms);
                            self.syncRearmedSwitches();
                        }
                        mb.writeAck(cmd.cmd_id, .ok);
                    }
                } else {
                    mb.writeAck(cmd.cmd_id, .rejected_range);
                }
            },
            .set_targets => {
                // Validate all provided non-zero fields before mutating state (`0` = unchanged).
                var next_brew = self.brew_temp_override_c;
                var next_steam = self.steam_temp_c;
                var next_press = self.pressure_override_bar;

                if (cmd.target_brew_temp_c_x100 != 0) {
                    const t = @as(f32, @floatFromInt(cmd.target_brew_temp_c_x100)) / 100.0;
                    if (t < pid.min_brew_temp_c or t > pid.max_brew_temp_c) {
                        mb.writeAck(cmd.cmd_id, .rejected_range);
                        return;
                    }
                    next_brew = t;
                }
                if (cmd.target_steam_temp_c_x100 != 0) {
                    const st = @as(f32, @floatFromInt(cmd.target_steam_temp_c_x100)) / 100.0;
                    if (st < pid.min_steam_temp_c or st > pid.max_steam_temp_c) {
                        mb.writeAck(cmd.cmd_id, .rejected_range);
                        return;
                    }
                    next_steam = st;
                }
                if (cmd.target_pressure_bar_x1000 != 0) {
                    const p = @as(f32, @floatFromInt(cmd.target_pressure_bar_x1000)) / 1000.0;
                    if (p < pid.min_pressure_bar or p > pid.max_pressure_bar) {
                        mb.writeAck(cmd.cmd_id, .rejected_range);
                        return;
                    }
                    next_press = p;
                }
                self.brew_temp_override_c = next_brew;
                self.steam_temp_c = next_steam;
                self.pressure_override_bar = next_press;
                mb.writeAck(cmd.cmd_id, .ok);
            },
            .update_schedule => {
                if (!self.wake.updateSchedule(cmd.schedule_days, cmd.auto_sleep_min)) {
                    mb.writeAck(cmd.cmd_id, .rejected_range);
                    return;
                }
                hw.save_mram_schedule(hw.ctx, self.wake.record);
                hw.program_rtc_alarm(hw.ctx, self.wake.nextAlarmAfter(self.last_rtc));
                mb.writeAck(cmd.cmd_id, .ok);
            },
            .sync_rtc => {
                const dt = rtc_schedule.RtcDatetime{
                    .year = cmd.rtc_year,
                    .month = cmd.rtc_month,
                    .day = cmd.rtc_day,
                    .weekday = cmd.rtc_weekday,
                    .hour = cmd.rtc_hour,
                    .minute = cmd.rtc_minute,
                    .second = cmd.rtc_second,
                };
                if (!dt.isValid()) {
                    mb.writeAck(cmd.cmd_id, .rejected_range);
                    return;
                }
                hw.write_rtc(hw.ctx, dt);
                self.last_rtc = dt;
                hw.program_rtc_alarm(hw.ctx, self.wake.nextAlarmAfter(dt));
                mb.writeAck(cmd.cmd_id, .ok);
            },
            .clear_faults => {
                if (self.faults.hasHardLatchFault()) {
                    // Over-temp, dry-fire, heater runaway, and detached RTD require power cycle.
                    mb.writeAck(cmd.cmd_id, .rejected_interlock);
                    return;
                }
                const keep_ui = self.faults.m85_ui_timeout;
                const keep_brew_sw = self.faults.power_on_brew_latched;
                const keep_steam_sw = self.faults.power_on_steam_latched;
                self.faults = .{};
                self.faults.m85_ui_timeout = keep_ui;
                self.faults.power_on_brew_latched = keep_brew_sw;
                self.faults.power_on_steam_latched = keep_steam_sw;
                self.over_pressure_accum_ms = 0;
                self.empty_tank_accum_ms = 0;
                if (self.mode == .fault) self.mode = .standby;
                mb.writeAck(cmd.cmd_id, .ok);
            },
            .start_backflush => {
                const mode_ok = (self.mode == .ready or self.mode == .preheat);
                if (!mode_ok or
                    self.faults.blocksBrew() or
                    self.faults.pressure_fault or
                    self.faults.over_pressure or
                    self.raw_boiler_temp_c > 110.0)
                {
                    mb.writeAck(cmd.cmd_id, .rejected_interlock);
                    return;
                }
                self.mode = .backflush;
                self.backflush_start_ms = now_ms;
                self.backflush_cycle_num = 1;
                self.shot_stop_requested = false;
                mb.writeAck(cmd.cmd_id, .ok);
            },
            .stop_shot => {
                self.shot_stop_requested = true;
                if (self.mode == .brewing or self.mode == .backflush or self.mode == .descale or self.mode == .hot_water) {
                    self.mode = .ready;
                    self.backflush_cycle_num = 0;
                }
                mb.writeAck(cmd.cmd_id, .ok);
            },
            .start_descale => {
                const mode_ok = (self.mode == .ready or self.mode == .preheat or self.mode == .cooldown);
                if (!mode_ok or
                    self.faults.blocksBrew() or
                    self.faults.over_pressure or
                    self.raw_boiler_temp_c > 110.0)
                {
                    mb.writeAck(cmd.cmd_id, .rejected_interlock);
                    return;
                }
                self.mode = .descale;
                self.descale_start_ms = now_ms;
                self.shot_stop_requested = false;
                mb.writeAck(cmd.cmd_id, .ok);
            },
            .set_schedule_flags => {
                const vacation = (cmd.requested_mode & ipc.ScheduleFlagBits.vacation_mode) != 0;
                const skip_next = (cmd.requested_mode & ipc.ScheduleFlagBits.skip_next_wake) != 0;
                self.wake.setFlags(vacation, skip_next);
                hw.save_mram_schedule(hw.ctx, self.wake.record);
                hw.program_rtc_alarm(hw.ctx, self.wake.nextAlarmAfter(self.last_rtc));
                mb.writeAck(cmd.cmd_id, .ok);
            },
            .load_profile => {
                const slot = self.profile_slot_ref orelse {
                    mb.writeAck(cmd.cmd_id, .rejected_interlock);
                    return;
                };
                const latched = slot.latch() orelse {
                    mb.writeAck(cmd.cmd_id, .rejected_range);
                    return;
                };
                _ = self.loadProfileProgram(latched);
                mb.writeAck(cmd.cmd_id, .ok);
            },
        }
    }

    pub fn soakPercent(self: *const EspressoM33Controller) u8 {
        const denom: u64 = @max(@as(u64, self.cfg.heat_soak_ms), 1);
        const pct: u64 = (@as(u64, self.heat_soak_ms_accum) * 100) / denom;
        return @intCast(@min(pct, 100));
    }

    pub fn publishTelemetry(self: *const EspressoM33Controller, now_ms: u32, mb: *ipc.SharedMailbox) void {
        const phase: ipc.ActivePhase = if (self.mode == .brewing)
            self.last_stage_phase
        else if (self.shot_stop_requested)
            .complete
        else
            .idle;

        const soak_pct = self.soakPercent();
        var status_flags: u8 = 0;
        if (self.shot_stop_requested) status_flags |= ipc.TelemetryStatusBits.shot_stop_latched;
        if (self.mode == .steaming and self.raw_boiler_temp_c >= self.steam_temp_c - 3.0) {
            status_flags |= ipc.TelemetryStatusBits.steam_ready;
        }
        if (soak_pct >= 100) status_flags |= ipc.TelemetryStatusBits.heat_soaked;
        if (self.wake.isVacationMode()) status_flags |= ipc.TelemetryStatusBits.vacation_mode;
        if (self.wake.isSkipNextWake()) status_flags |= ipc.TelemetryStatusBits.skip_next_wake;
        if (self.cfg.dreamsteam_enabled) status_flags |= ipc.TelemetryStatusBits.dreamsteam_enabled;

        mb.writeTelemetry(.{
            .uptime_ms = now_ms,
            .temp_c_x100 = pid.safeRoundToI32(self.last_temp_c * 100.0, -5000.0, 30000.0),
            .target_temp_c_x100 = pid.safeRoundToI32(self.last_target_temp_c * 100.0, 0.0, 20000.0),
            .pressure_bar_x1000 = pid.safeRoundToU32(self.last_pressure_bar * 1000.0, 0.0, 25000.0),
            .target_pressure_bar_x1000 = pid.safeRoundToU32(self.last_target_pressure_bar * 1000.0, 0.0, 25000.0),
            .flow_ml_s_x100 = pid.safeRoundToU16(self.last_flow_ml_s * 100.0, 0.0, 65535.0),
            .heater_duty_permille = self.last_heater_duty,
            .pump_duty_permille = self.last_pump_duty,
            .shot_elapsed_ms = self.shot_elapsed_ms,
            .fault_flags = self.faults.toU32(),
            .bldc_rpm = self.ac.bldc.rpm,
            .ac_freq_hz_x10 = self.ac.freq_hz_x10,
            .auto_sleep_remaining_s = self.wake.autoSleepRemainingSec(now_ms),
            .rtc_year = self.last_rtc.year,
            .mode = @backingInt(self.mode),
            .active_profile_id = if (self.m85_hb.fallback_active) 0 else @backingInt(self.active_profile),
            .relay_closed = if (self.ac.outputs.safety_relay_closed) 1 else 0,
            .solenoid_open = if (self.ac.outputs.solenoid_open) 1 else 0,
            .switches_raw = self.last_switches.rawBits(),
            .switches_armed = self.last_switches.armedBits(),
            .ui_fallback_active = if (self.m85_hb.fallback_active) 1 else 0,
            .pump_mode = @backingInt(self.cfg.ac_cfg.pump_mode),
            .rtc_month = self.last_rtc.month,
            .rtc_day = self.last_rtc.day,
            .rtc_weekday = self.last_rtc.weekday,
            .rtc_hour = self.last_rtc.hour,
            .rtc_minute = self.last_rtc.minute,
            .rtc_second = self.last_rtc.second,
            .reserved = .{
                @backingInt(phase),
                status_flags,
                soak_pct,
                self.backflush_cycle_num,
            },
        });
    }
};

test {
    _ = ac_zero_cross;
    _ = sensors;
    _ = switches;
    _ = pid;
    _ = profile_program;
    _ = safety;
    _ = rtc_schedule;
    _ = ipc;
    _ = ra8d2_hw;
}

const FakeRig = struct {
    temp_c: f32 = 93.0,
    rtd_open: bool = false,
    rtd_short: bool = false,
    pressure_adc: u16 = 2253, // 9.0 bar
    sw: switches.RawSwitchLevels = .{ .power = true, .brew = false, .steam = false },
    rtc_now: rtc_schedule.RtcDatetime = .{ .year = 2026, .month = 12, .day = 29, .weekday = 2, .hour = 6, .minute = 14, .second = 0 },
    last_out: ac_zero_cross.ActuatorOutputs = .{},
    iwdt_feeds: u32 = 0,
    tps_strobes: u32 = 0,
    poeg_shutoff: bool = false,
    mram_saves: u32 = 0,
    last_alarm: ?rtc_schedule.NextAlarm = null,

    fn ops(self: *FakeRig) ra8d2_hw.HardwareOps {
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
        const self: *FakeRig = @ptrCast(@alignCast(ctx));
        if (self.rtd_open) return .{ .rtd_msb = 0xFF, .rtd_lsb = 0xFE, .fault_reg = sensors.Max31865FaultBits.rtd_high_thresh };
        if (self.rtd_short) return .{ .rtd_msb = 0x00, .rtd_lsb = 0x00, .fault_reg = 0x00 };
        const r = sensors.celsiusToRtdOhm(self.temp_c, 1000.0);
        const r_ref = (sensors.Max31865Config{}).r_ref_ohm;
        const adc15: u16 = @intFromFloat(@round((r / r_ref) * 32768.0));
        const word: u16 = adc15 << 1;
        return .{ .rtd_msb = @intCast(word >> 8), .rtd_lsb = @intCast(word & 0xFF), .fault_reg = 0 };
    }
    fn readPress(ctx: *anyopaque) u16 {
        const self: *FakeRig = @ptrCast(@alignCast(ctx));
        return self.pressure_adc;
    }
    fn readSw(ctx: *anyopaque) switches.RawSwitchLevels {
        const self: *FakeRig = @ptrCast(@alignCast(ctx));
        return self.sw;
    }
    fn applyAct(ctx: *anyopaque, out: ac_zero_cross.ActuatorOutputs) void {
        const self: *FakeRig = @ptrCast(@alignCast(ctx));
        self.last_out = out;
    }
    fn refreshIwdt(ctx: *anyopaque) void {
        const self: *FakeRig = @ptrCast(@alignCast(ctx));
        self.iwdt_feeds += 1;
    }
    fn strobeTps(ctx: *anyopaque) void {
        const self: *FakeRig = @ptrCast(@alignCast(ctx));
        self.tps_strobes += 1;
    }
    fn setPoeg(ctx: *anyopaque, shutoff: bool) void {
        const self: *FakeRig = @ptrCast(@alignCast(ctx));
        self.poeg_shutoff = shutoff;
    }
    fn readRtc(ctx: *anyopaque) rtc_schedule.RtcDatetime {
        const self: *FakeRig = @ptrCast(@alignCast(ctx));
        return self.rtc_now;
    }
    fn writeRtc(ctx: *anyopaque, dt: rtc_schedule.RtcDatetime) void {
        const self: *FakeRig = @ptrCast(@alignCast(ctx));
        self.rtc_now = dt;
    }
    fn progAlarm(ctx: *anyopaque, alarm: ?rtc_schedule.NextAlarm) void {
        const self: *FakeRig = @ptrCast(@alignCast(ctx));
        self.last_alarm = alarm;
    }
    fn saveMram(ctx: *anyopaque, _: rtc_schedule.MramScheduleRecord) void {
        const self: *FakeRig = @ptrCast(@alignCast(ctx));
        self.mram_saves += 1;
    }
};

fn pumpZeroCross(ctrl: *EspressoM33Controller, rig: *FakeRig, start_us: u32, now_ms: u32, edges: u32) u32 {
    var t = start_us;
    var i: u32 = 0;
    while (i < edges) : (i += 1) {
        _ = ctrl.onZeroCrossIsr(t, now_ms, rig.ops());
        t += 8333;
    }
    return t;
}

/// Deterministic real-time clock helper advancing both 120 Hz zero-cross ISR
/// edges (every 8333 us) and 100 Hz control ticks (every 10 ms) continuously.
const SimClock = struct {
    now_ms: u32 = 0,
    now_us: u32 = 0,
    next_zc_us: u32 = 0,

    fn stepMs(
        self: *SimClock,
        ctrl: *EspressoM33Controller,
        rig: *FakeRig,
        mb: *ipc.SharedMailbox,
        duration_ms: u32,
        feed_zc: bool,
    ) void {
        const ticks = duration_ms / 10;
        var i: u32 = 0;
        while (i < ticks) : (i += 1) {
            self.now_ms += 10;
            self.now_us += 10_000;
            if (feed_zc) {
                while (self.next_zc_us <= self.now_us) {
                    _ = ctrl.onZeroCrossIsr(self.next_zc_us, self.now_ms, rig.ops());
                    self.next_zc_us += 8333;
                }
            }
            _ = ctrl.stepControlTick(self.now_ms, self.now_us, rig.ops(), mb);
        }
    }
};

test "E2E: PT1000 open mid-shot forces safe state, trips POEG, withholds TPS3823" {
    var rig = FakeRig{};
    var mb = ipc.SharedMailbox{};
    var ctrl = EspressoM33Controller.init(.{ .switch_debounce_ticks = 1 }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = SimClock{};
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    try std.testing.expectEqual(ipc.MachineMode.ready, ctrl.mode);

    // Flip Brew ON -> active shot with relay closed and solenoid open.
    rig.sw.brew = true;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(ipc.MachineMode.brewing, ctrl.mode);
    try std.testing.expect(rig.last_out.safety_relay_closed);
    try std.testing.expect(rig.last_out.solenoid_open);

    // Inject open PT1000 mid-shot!
    rig.rtd_open = true;
    const prev_tps = rig.tps_strobes;
    clk.stepMs(&ctrl, &rig, &mb, 10, true);

    try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
    try std.testing.expect(ctrl.faults.rtd_open);
    try std.testing.expect(!rig.last_out.safety_relay_closed);
    try std.testing.expect(!rig.last_out.boiler_ssr_on);
    try std.testing.expect(!rig.last_out.ulka_triac_on);
    try std.testing.expect(!rig.last_out.solenoid_open);
    try std.testing.expect(rig.poeg_shutoff);
    try std.testing.expectEqual(prev_tps, rig.tps_strobes);
}

test "E2E: PT1000 short mid-shot forces safe state immediately" {
    var rig = FakeRig{};
    var mb = ipc.SharedMailbox{};
    var ctrl = EspressoM33Controller.init(.{ .switch_debounce_ticks = 1, .use_wdt_supervisor = false }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = SimClock{};
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    rig.sw.brew = true;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(ipc.MachineMode.brewing, ctrl.mode);

    rig.rtd_short = true;
    clk.stepMs(&ctrl, &rig, &mb, 10, true);
    try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
    try std.testing.expect(ctrl.faults.rtd_short);
    try std.testing.expect(!rig.last_out.safety_relay_closed);
    try std.testing.expect(!rig.last_out.solenoid_open);
}

test "E2E: 6:15 AM scheduled RTC wake with latched Brew switch rejects brew (IEC 60335-1)" {
    var rec = rtc_schedule.MramScheduleRecord{};
    rec.days[2] = .{ .enabled = 1, .hour = 6, .minute = 15 };
    rec.seal();

    var rig = FakeRig{
        .sw = .{ .power = false, .brew = true, .steam = false },
        .rtc_now = .{ .year = 2026, .month = 12, .day = 29, .weekday = 2, .hour = 6, .minute = 14, .second = 59 },
    };
    var mb = ipc.SharedMailbox{};
    var ctrl = EspressoM33Controller.init(.{ .switch_debounce_ticks = 1 }, rec, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = SimClock{};
    // Standby before 6:15 AM: 16 A safety relay is OPEN.
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(ipc.MachineMode.standby, ctrl.mode);
    try std.testing.expect(!rig.last_out.safety_relay_closed);

    // Clock hits 6:15:00 AM -> wakes to Ready/Preheat, Brew switch left ON is REJECTED!
    rig.rtc_now.minute = 15;
    rig.rtc_now.second = 0;
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    try std.testing.expect(ctrl.faults.power_on_brew_latched);
    try std.testing.expect(ctrl.mode != .brewing);
    try std.testing.expect(!rig.last_out.solenoid_open);
    try std.testing.expectEqual(@as(u16, 0), ctrl.last_pump_duty);

    // Turning Brew OFF clears latch and arms switch; subsequent OFF->ON starts shot.
    rig.sw.brew = false;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expect(!ctrl.faults.power_on_brew_latched);
    rig.sw.brew = true;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(ipc.MachineMode.brewing, ctrl.mode);
}

test "E2E: M85 UI crash activates House Default 93 C / 9 bar physical-switch fallback shot" {
    var rig = FakeRig{ .temp_c = 93.0, .pressure_adc = 820 }; // ~2.0 bar -> active PI & ramp to 9 bar
    var mb = ipc.SharedMailbox{};
    var ctrl = EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .safety_cfg = .{ .m85_heartbeat_timeout_ms = 500 },
        .use_wdt_supervisor = false,
    }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = SimClock{};
    // M85 selects Turbo profile (91.5 C / 6 bar) while alive.
    mb.writeCommand(.{
        .cmd_id = 1,
        .m85_heartbeat_ms = 100,
        .cmd_type = @backingInt(ipc.CommandType.select_profile),
        .profile_id = @backingInt(pid.ProfileId.turbo),
    });
    clk.stepMs(&ctrl, &rig, &mb, 100, true);
    try std.testing.expect(!ctrl.m85_hb.fallback_active);
    try std.testing.expectApproxEqAbs(@as(f32, 91.5), ctrl.last_target_temp_c, 0.05);

    // M85 hangs (heartbeat frozen at 100 ms past 500 ms timeout) -> House Default 93 C / flat_9bar!
    clk.stepMs(&ctrl, &rig, &mb, 600, true);
    rig.sw.brew = true;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expect(ctrl.m85_hb.fallback_active);
    try std.testing.expect(ctrl.faults.m85_ui_timeout);
    try std.testing.expect(!ctrl.faults.hasCriticalFault());
    try std.testing.expectEqual(ipc.MachineMode.brewing, ctrl.mode);
    try std.testing.expectApproxEqAbs(@as(f32, 93.0), ctrl.last_target_temp_c, 0.05);
    // Unified flat_9bar: 2.0 bar preinfusion for 4000 ms, then 9.0 bar extraction.
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), ctrl.last_target_pressure_bar, 0.05);
    try std.testing.expect(rig.last_out.safety_relay_closed);
    try std.testing.expect(rig.last_out.solenoid_open);
    try std.testing.expect(ctrl.last_pump_duty > 0);

    // Advance past 4000 ms preinfusion -> main 9.0 bar extraction!
    rig.pressure_adc = 1600; // ~5.8 bar -> drives pump toward 9.0 bar
    clk.stepMs(&ctrl, &rig, &mb, 4_000, true);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), ctrl.last_target_pressure_bar, 0.05);
    try std.testing.expect(ctrl.last_pump_duty > 0);
}

test "E2E: 60 s hard shot timeout stops pump and closes 3-way solenoid" {
    var rig = FakeRig{ .temp_c = 93.0, .pressure_adc = 2253 };
    var mb = ipc.SharedMailbox{};
    var ctrl = EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .use_wdt_supervisor = false,
    }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = SimClock{};
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    rig.sw.brew = true;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(ipc.MachineMode.brewing, ctrl.mode);

    // Run continuous 60 s shot with live 120 Hz zero-cross -> hard 60 s timeout!
    clk.stepMs(&ctrl, &rig, &mb, 60_000, true);
    try std.testing.expect(ctrl.faults.shot_timeout);
    try std.testing.expectEqual(ipc.MachineMode.ready, ctrl.mode);
    try std.testing.expect(!rig.last_out.solenoid_open);
    try std.testing.expectEqual(@as(u16, 0), ctrl.last_pump_duty);
}

test "E2E: Dry-fire dT/dt during unattended 6:15 AM wake trips hard fault latch" {
    var rec = rtc_schedule.MramScheduleRecord{};
    rec.days[2] = .{ .enabled = 1, .hour = 6, .minute = 15 };
    rec.seal();

    var rig = FakeRig{
        .temp_c = 25.0,
        .sw = .{ .power = false, .brew = false, .steam = false },
        .rtc_now = .{ .year = 2026, .month = 12, .day = 29, .weekday = 2, .hour = 6, .minute = 15, .second = 0 },
    };
    var mb = ipc.SharedMailbox{};
    var ctrl = EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .use_wdt_supervisor = false,
    }, rec, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = SimClock{};
    // Wakes to Preheat at 100% heater duty.
    clk.stepMs(&ctrl, &rig, &mb, 50, true);
    try std.testing.expectEqual(ipc.MachineMode.preheat, ctrl.mode);
    try std.testing.expectEqual(@as(u16, 1000), ctrl.last_heater_duty);

    // Simulate realistic 1.10 kg dry boiler rising +2.9 C/s across 2.2 s -> dry-fire hard fault latch!
    var step: u32 = 0;
    while (step < 22) : (step += 1) {
        rig.temp_c += 0.29; // +2.9 C/s over 100 ms steps
        clk.stepMs(&ctrl, &rig, &mb, 100, true);
    }
    try std.testing.expect(ctrl.faults.dry_fire_dt_dt);
    try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
    try std.testing.expect(!rig.last_out.safety_relay_closed);
    try std.testing.expect(rig.poeg_shutoff);

    // Remote M85 clear_faults MUST reject hard-latched dry-fire fault.
    mb.writeCommand(.{
        .cmd_id = 9,
        .m85_heartbeat_ms = clk.now_ms,
        .cmd_type = @backingInt(ipc.CommandType.clear_faults),
    });
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.AckStatus.rejected_interlock)), mb.ack.last_status);
    try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
}

test "E2E: Stuck-ON TRIAC thermal runaway while heater commanded OFF latches hard fault" {
    var rig = FakeRig{ .temp_c = 95.0 }; // Above 93 C target -> PID commands 0% heater duty
    var mb = ipc.SharedMailbox{};
    var ctrl = EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .use_wdt_supervisor = false,
    }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = SimClock{};
    clk.stepMs(&ctrl, &rig, &mb, 50, true);
    try std.testing.expectEqual(@as(u16, 0), ctrl.last_heater_duty);

    // Stuck-ON SSR keeps heating boiler +1.0 C/s for 3.2 s while commanded duty == 0.
    var step: u32 = 0;
    while (step < 32) : (step += 1) {
        rig.temp_c += 0.1;
        clk.stepMs(&ctrl, &rig, &mb, 100, true);
    }
    try std.testing.expect(ctrl.faults.heater_runaway);
    try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
    try std.testing.expect(!rig.last_out.safety_relay_closed);
}

test "E2E: Missing 60 Hz zero-cross and 45 min auto-sleep both open 16 A safety relay" {
    var rig = FakeRig{ .temp_c = 93.0 };
    var mb = ipc.SharedMailbox{};
    var ctrl = EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .use_wdt_supervisor = false,
    }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = SimClock{};
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    try std.testing.expect(rig.last_out.safety_relay_closed);

    // Lose AC zero-cross for 50 ms (>35 ms timeout) -> zero_cross_missing opens relay!
    clk.stepMs(&ctrl, &rig, &mb, 50, false);
    try std.testing.expect(ctrl.faults.zero_cross_missing);
    try std.testing.expectEqual(ipc.MachineMode.fault, ctrl.mode);
    try std.testing.expect(!rig.last_out.safety_relay_closed);

    // Fresh controller tests 45 min auto-sleep opening the 16 A safety relay AND staying asleep
    // even while latching Power rocker remains physically ON!
    var ctrl2 = EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .use_wdt_supervisor = false,
    }, .{}, 0, 1);
    defer ctrl2.deinit();
    ctrl2.start(rig.ops(), &mb);
    _ = pumpZeroCross(&ctrl2, &rig, 0, 10, 4);
    _ = ctrl2.stepControlTick(10, 30_000, rig.ops(), &mb);
    try std.testing.expect(rig.last_out.safety_relay_closed);

    // Advance inactivity timestamp to 45 min -> Standby with 16 A relay OPEN.
    const t_sleep_ms: u32 = 45 * 60_000 + 20;
    const t_sleep_us: u32 = 33_332;
    _ = ctrl2.onZeroCrossIsr(t_sleep_us, t_sleep_ms, rig.ops());
    _ = ctrl2.stepControlTick(t_sleep_ms, t_sleep_us + 2_000, rig.ops(), &mb);
    try std.testing.expectEqual(ipc.MachineMode.standby, ctrl2.mode);
    try std.testing.expect(!rig.last_out.safety_relay_closed);

    // Next ticks with latching Power rocker STILL ON must STAY in Standby!
    _ = ctrl2.stepControlTick(t_sleep_ms + 10, t_sleep_us + 12_000, rig.ops(), &mb);
    _ = ctrl2.stepControlTick(t_sleep_ms + 20, t_sleep_us + 22_000, rig.ops(), &mb);
    try std.testing.expectEqual(ipc.MachineMode.standby, ctrl2.mode);
    try std.testing.expect(!rig.last_out.safety_relay_closed);
}

test "E2E: M33 watchdog task hang stops feeding IWDT and TPS3823 and trips POEG" {
    var rig = FakeRig{ .temp_c = 93.0 };
    var mb = ipc.SharedMailbox{};
    var ctrl = EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .wdt_zc_deadline_ms = 40,
        .wdt_ctrl_deadline_ms = 100,
        .wdt_sensor_deadline_ms = 100,
    }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = SimClock{};
    clk.stepMs(&ctrl, &rig, &mb, 30, true);
    try std.testing.expect(rig.iwdt_feeds > 0);
    try std.testing.expect(rig.tps_strobes > 0);

    // Stop zero-cross ISR checkins for 60 ms -> zc_isr deadline (40 ms) expires!
    const iwdt_before = rig.iwdt_feeds;
    const tps_before = rig.tps_strobes;
    clk.stepMs(&ctrl, &rig, &mb, 60, false);
    try std.testing.expect(ctrl.faults.wdt_missed);
    try std.testing.expect(rig.poeg_shutoff);
    try std.testing.expect(!rig.last_out.safety_relay_closed);
    try std.testing.expect(rig.tps_strobes < tps_before + 6);
    try std.testing.expect(rig.iwdt_feeds < iwdt_before + 6);
}

test "E2E: DreamSteam 148 C mode and auto-backflush cycle via IPC" {
    var rig = FakeRig{ .temp_c = 93.0 };
    var mb = ipc.SharedMailbox{};
    var ctrl = EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .use_wdt_supervisor = false,
        .backflush_cycles = 2,
        .backflush_on_ms = 100,
        .backflush_off_ms = 50,
    }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = SimClock{};
    clk.stepMs(&ctrl, &rig, &mb, 40, true);

    // Physical Steam switch enters steaming mode targeting 148 C with solenoid CLOSED.
    rig.sw.steam = true;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(ipc.MachineMode.steaming, ctrl.mode);
    try std.testing.expectApproxEqAbs(@as(f32, 148.0), ctrl.last_target_temp_c, 0.05);
    try std.testing.expect(!rig.last_out.solenoid_open);
    try std.testing.expectEqual(@as(u16, 1000), ctrl.last_heater_duty);

    // At 145 C (>= 135 C), DreamSteam engages 3.5% ULKA pump micro-pulsing!
    rig.temp_c = 145.0;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(@as(u16, 35), ctrl.last_pump_duty);

    // Cool back to 93 C, exit steam, and trigger 1-click Auto-Backflush over IPC.
    rig.temp_c = 93.0;
    rig.sw.steam = false;
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    mb.writeCommand(.{
        .cmd_id = 1,
        .m85_heartbeat_ms = clk.now_ms,
        .cmd_type = @backingInt(ipc.CommandType.start_backflush),
    });
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(ipc.MachineMode.backflush, ctrl.mode);
    try std.testing.expect(rig.last_out.solenoid_open);
    try std.testing.expectEqual(@as(u16, 1000), ctrl.last_pump_duty);

    // Advance into vent phase (110 ms into 100/50 cycle) -> solenoid vents, pump OFF.
    clk.stepMs(&ctrl, &rig, &mb, 100, true);
    try std.testing.expect(!rig.last_out.solenoid_open);
    try std.testing.expectEqual(@as(u16, 0), ctrl.last_pump_duty);

    // Complete remaining cycles -> returns cleanly to ready.
    clk.stepMs(&ctrl, &rig, &mb, 250, true);
    try std.testing.expectEqual(ipc.MachineMode.ready, ctrl.mode);
}

test "E2E: IPC commands validate targets, update MRAM schedule, sync RTC, and reject invalid input" {
    var rig = FakeRig{ .temp_c = 93.0 };
    var mb = ipc.SharedMailbox{};
    var ctrl = EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .use_wdt_supervisor = false,
    }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = SimClock{};
    clk.stepMs(&ctrl, &rig, &mb, 30, true);

    // Out-of-range brew target (120 C) and steam target (155 C > 150 C) rejected cleanly.
    mb.writeCommand(.{
        .cmd_id = 1,
        .m85_heartbeat_ms = clk.now_ms,
        .cmd_type = @backingInt(ipc.CommandType.set_targets),
        .target_brew_temp_c_x100 = 12000,
    });
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.AckStatus.rejected_range)), mb.ack.last_status);

    // Valid target update accepted.
    mb.writeCommand(.{
        .cmd_id = 2,
        .m85_heartbeat_ms = clk.now_ms,
        .cmd_type = @backingInt(ipc.CommandType.set_targets),
        .target_brew_temp_c_x100 = 9450,
        .target_steam_temp_c_x100 = 15000,
        .target_pressure_bar_x1000 = 8500,
    });
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.AckStatus.ok)), mb.ack.last_status);
    try std.testing.expectApproxEqAbs(@as(f32, 94.5), ctrl.last_target_temp_c, 0.05);

    // Update 7-day wake schedule -> persists to MRAM and programs RTC alarm.
    var days: [7]rtc_schedule.DayWakeEntry = @splat(.{});
    days[3] = .{ .enabled = 1, .hour = 6, .minute = 30 };
    mb.writeCommand(.{
        .cmd_id = 3,
        .m85_heartbeat_ms = clk.now_ms,
        .cmd_type = @backingInt(ipc.CommandType.update_schedule),
        .auto_sleep_min = 55,
        .schedule_days = days,
    });
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.AckStatus.ok)), mb.ack.last_status);
    try std.testing.expectEqual(@as(u32, 1), rig.mram_saves);
    try std.testing.expectEqual(@as(u8, 3), rig.last_alarm.?.weekday);

    // Sync RTC over IPC from NTP/M85.
    mb.writeCommand(.{
        .cmd_id = 4,
        .m85_heartbeat_ms = clk.now_ms,
        .cmd_type = @backingInt(ipc.CommandType.sync_rtc),
        .rtc_year = 2026,
        .rtc_month = 12,
        .rtc_day = 30,
        .rtc_weekday = 3,
        .rtc_hour = 6,
        .rtc_minute = 0,
        .rtc_second = 0,
    });
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.AckStatus.ok)), mb.ack.last_status);
    try std.testing.expectEqual(@as(u8, 30), rig.rtc_now.day);

    // Unknown command returns unknown_cmd status without faulting M33.
    mb.writeCommand(.{
        .cmd_id = 5,
        .m85_heartbeat_ms = clk.now_ms,
        .cmd_type = 250,
    });
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(@as(u8, @backingInt(ipc.AckStatus.unknown_cmd)), mb.ack.last_status);
    try std.testing.expect(!ctrl.faults.hasCriticalFault());
}

test "E2E: BLDC pump mode detects tachometer stall mid-shot and halts brew" {
    var rig = FakeRig{ .temp_c = 93.0, .pressure_adc = 620 }; // ~1.0 bar -> drives BLDC toward 2.0 bar PI
    var mb = ipc.SharedMailbox{};
    var ctrl = EspressoM33Controller.init(.{
        .switch_debounce_ticks = 1,
        .use_wdt_supervisor = false,
        .ac_cfg = .{
            .pump_mode = .bldc_pwm,
            .bldc_tach_ppr = 2,
            .bldc_stall_duty_min = 150,
            .bldc_stall_timeout_us = 100_000,
        },
    }, .{}, 0, 1);
    defer ctrl.deinit();
    ctrl.start(rig.ops(), &mb);

    var clk = SimClock{};
    clk.stepMs(&ctrl, &rig, &mb, 40, true);
    rig.sw.brew = true;
    clk.stepMs(&ctrl, &rig, &mb, 20, true);
    try std.testing.expectEqual(ipc.MachineMode.brewing, ctrl.mode);
    try std.testing.expect(rig.last_out.bldc_pwm_permille >= 150);

    // With zero tach pulses for >100 ms, bldc_stall latches and stops brewing.
    clk.stepMs(&ctrl, &rig, &mb, 150, true);
    try std.testing.expect(ctrl.faults.bldc_stall);
    try std.testing.expect(ctrl.mode != .brewing);
    try std.testing.expectEqual(@as(u16, 0), ctrl.last_pump_duty);
}
