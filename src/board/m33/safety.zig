//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap deterministic safety supervisor and watchdog rail for RA8D2 M33:
//!   - Latched critical FaultFlags forcing safe state (relay OPEN, heater OFF,
//!     pump OFF, solenoid CLOSED, POEG shutoff, TPS3823 WDI withheld)
//!   - Configurable hard shot timeout (default 60 s, max 90 s) + Brew spam/energy guard
//!   - Thermal ceilings locked to `src/board/gaggia_e24.zig` (`105 C` brew, `150 C` steam,
//!     `152 C` hard cutoff < `155 C` series thermostat < `184 C` TCO)
//!   - Window-averaged thermal-slope dT/dt dry-fire detection (`2.4 C/s` for true
//!     `1.10 kg` brass boiler), detached-RTD guard (`>= 80%` duty, `< 0.15 C/s` for 12 s),
//!     and stuck-ON SSR/TRIAC thermal runaway detection (even in Standby)
//!   - Over-pressure critical fault (`>= 13.5 bar` for `>= 1.5 s`) and recoverable
//!     empty-tank guard (`pump >= 70%` & `pressure < 0.8 bar` for `5 s`)
//!   - Non-fatal M85 UI heartbeat timeout activating House Default 93 C / 9 bar
//!   - PRIMASK critical sections and signed wrap-safe elapsed-time helpers

const builtin = @import("builtin");
const std = @import("std");

/// Canonical Gaggia Classic E24 (`SIN035R`) thermal hierarchy matching `src/board/gaggia_e24.zig`.
pub const gaggia_e24_brew_temp_max_c: f32 = 105.0;
pub const gaggia_e24_steam_temp_max_c: f32 = 150.0;
pub const gaggia_e24_sw_hard_cutoff_c: f32 = 152.0;
pub const gaggia_e24_series_thermostat_c: f32 = 155.0;
pub const gaggia_e24_tco_fuse_c: f32 = 184.0;

comptime {
    std.debug.assert(gaggia_e24_brew_temp_max_c < gaggia_e24_steam_temp_max_c);
    std.debug.assert(gaggia_e24_steam_temp_max_c < gaggia_e24_sw_hard_cutoff_c);
    std.debug.assert(gaggia_e24_sw_hard_cutoff_c < gaggia_e24_series_thermostat_c);
    std.debug.assert(gaggia_e24_series_thermostat_c < gaggia_e24_tco_fuse_c);
}

/// Inline PRIMASK interrupt-masking critical section for Cortex-M33 ISR-vs-main
/// shared state protection (compiles to no-op on host targets).
pub const CriticalSection = struct {
    primask: u32 = 0,

    pub inline fn enter() CriticalSection {
        if (comptime builtin.target.os.tag == .freestanding and
            (builtin.target.cpu.arch.isArm() or builtin.target.cpu.arch.isThumb()))
        {
            var pm: u32 = 0;
            asm volatile (
                \\mrs %[pm], primask
                \\cpsid i
                : [pm] "=r" (pm),
                :
                : .{ .memory = true });
            return .{ .primask = pm };
        }
        return .{};
    }

    pub inline fn exit(self: CriticalSection) void {
        if (comptime builtin.target.os.tag == .freestanding and
            (builtin.target.cpu.arch.isArm() or builtin.target.cpu.arch.isThumb()))
        {
            if ((self.primask & 1) == 0) {
                asm volatile ("cpsie i" ::: .{ .memory = true });
            }
        }
    }
};

/// Signed wrap-safe elapsed time `now - then`.
/// If a preempting ISR stamped `then` slightly ahead of thread-mode `now`,
/// returns `0` instead of wrapping to `0xFFFF_FC18` / `0xFFFF_FFFF`.
pub inline fn elapsedSince(now: u32, then: u32) u32 {
    const diff: i32 = @bitCast(now -% then);
    return if (diff <= 0) 0 else @intCast(diff);
}

/// Zero-heap deterministic watchdog deadline registry for bare-metal Cortex-M33.
/// Mirrors `fw_wdt_supervisor` semantics without requiring an external RTOS or
/// static thread stack: every registered task must check in within its deadline
/// before IWDT and the external TPS3823 HV_EN watchdog rail may be fed.
pub const WdtSupervisor = struct {
    pub const handle_invalid: u8 = 0xFF;
    pub const max_tasks: usize = 8;

    pub const Error = error{
        NotInitialized,
        RegistryFull,
        InvalidHandle,
        InvalidDeadline,
    };

    const Slot = struct {
        active: bool = false,
        deadline_ms: u32 = 0,
        last_checkin_ms: u32 = 0,
    };

    initialized: bool = false,
    slots: [max_tasks]Slot = @splat(.{}),
    refresh_strobes: u32 = 0,

    pub fn init(self: *WdtSupervisor) void {
        const cs = CriticalSection.enter();
        defer cs.exit();
        self.* = .{ .initialized = true };
    }

    pub fn deinit(self: *WdtSupervisor) void {
        const cs = CriticalSection.enter();
        defer cs.exit();
        self.* = .{};
    }

    pub fn registerTask(self: *WdtSupervisor, now_ms: u32, deadline_ms: u32) Error!u8 {
        const cs = CriticalSection.enter();
        defer cs.exit();
        if (!self.initialized) return Error.NotInitialized;
        if (deadline_ms == 0) return Error.InvalidDeadline;
        for (&self.slots, 0..) |*slot, idx| {
            if (!slot.active) {
                slot.* = .{
                    .active = true,
                    .deadline_ms = deadline_ms,
                    .last_checkin_ms = now_ms,
                };
                return @intCast(idx);
            }
        }
        return Error.RegistryFull;
    }

    pub fn checkin(self: *WdtSupervisor, handle: u8, now_ms: u32) Error!void {
        const cs = CriticalSection.enter();
        defer cs.exit();
        if (!self.initialized) return Error.NotInitialized;
        if (handle >= max_tasks or !self.slots[handle].active) return Error.InvalidHandle;
        self.slots[handle].last_checkin_ms = now_ms;
    }

    pub fn tick(self: *WdtSupervisor, now_ms: u32) Error!bool {
        const cs = CriticalSection.enter();
        defer cs.exit();
        if (!self.initialized) return Error.NotInitialized;
        for (self.slots) |slot| {
            if (!slot.active) continue;
            if (elapsedSince(now_ms, slot.last_checkin_ms) > slot.deadline_ms) {
                return false;
            }
        }
        self.refresh_strobes +%= 1;
        return true;
    }
};

/// Bit-exact fault bitmask shared with M85 over ESP1 IPC (`Telemetry.fault_flags`).
pub const FaultFlags = packed struct(u32) {
    rtd_open: bool = false, // bit 0
    rtd_short: bool = false, // bit 1
    rtd_oor: bool = false, // bit 2
    rtd_spi_fail: bool = false, // bit 3
    pressure_fault: bool = false, // bit 4 (non-fatal: aborts shot & vents solenoid)
    zero_cross_missing: bool = false, // bit 5
    zero_cross_freq_oor: bool = false, // bit 6
    over_temp: bool = false, // bit 7 (hard latch)
    dry_fire_dt_dt: bool = false, // bit 8 (hard latch)
    heater_runaway: bool = false, // bit 9 (hard latch)
    shot_timeout: bool = false, // bit 10 (non-fatal: clears when Brew OFF)
    power_on_brew_latched: bool = false, // bit 11 (non-fatal interlock)
    bldc_stall: bool = false, // bit 12 (non-fatal: blocks brew/backflush)
    poeg_tripped: bool = false, // bit 13
    wdt_missed: bool = false, // bit 14
    m85_ui_timeout: bool = false, // bit 15 (non-fatal degraded fallback only)
    rtd_detached: bool = false, // bit 16 (hard latch)
    over_pressure: bool = false, // bit 17 (critical: >= 13.5 bar for >= 1.5 s)
    power_on_steam_latched: bool = false, // bit 18 (non-fatal interlock)
    empty_tank: bool = false, // bit 19 (non-fatal recoverable warning)
    _reserved: u12 = 0,

    /// Shared ABI critical fault mask: bits 0..3, 5..9, 13..14, 16..17.
    /// Excludes pressure_fault(4), shot_timeout(10), power_on_brew_latched(11),
    /// bldc_stall(12), m85_ui_timeout(15), power_on_steam_latched(18), empty_tank(19).
    pub const critical_mask: u32 = 0x0003_63EF;

    pub fn toU32(self: FaultFlags) u32 {
        return @bitCast(self);
    }

    pub fn fromU32(bits: u32) FaultFlags {
        return @bitCast(bits);
    }

    /// Critical faults that MUST immediately open the 16 A safety relay and
    /// kill heater, pump, and solenoid outputs.
    pub fn hasCriticalFault(self: FaultFlags) bool {
        return (self.toU32() & critical_mask) != 0;
    }

    /// Hardware-severe faults requiring power-cycle / manual service rather
    /// than a remote M85 clear command.
    pub fn hasHardLatchFault(self: FaultFlags) bool {
        return self.over_temp or self.dry_fire_dt_dt or self.heater_runaway or self.rtd_detached;
    }

    /// Faults that block starting or continuing an espresso extraction or backflush.
    pub fn blocksBrew(self: FaultFlags) bool {
        return self.hasCriticalFault() or
            self.shot_timeout or
            self.power_on_brew_latched or
            self.bldc_stall or
            self.empty_tank;
    }
};

pub const min_shot_ms: u32 = 10_000;
pub const max_allowed_shot_ms: u32 = 90_000;

pub const SafetyConfig = struct {
    /// Hard shot timeout in milliseconds (default 60 s, configurable up to 90 s).
    max_shot_ms: u32 = 60_000,
    /// Boiler over-temp limits in Celsius derived from `src/board/gaggia_e24.zig`.
    max_brew_boiler_c: f32 = gaggia_e24_brew_temp_max_c,
    max_steam_boiler_c: f32 = gaggia_e24_steam_temp_max_c,
    abs_max_boiler_c: f32 = gaggia_e24_sw_hard_cutoff_c,
    /// Dry-fire dT/dt threshold in C/s using window-averaged heater duty.
    /// True 1.10 kg E24 brass boiler at 1,350 W: full = 1.55 C/s vs dry = 3.1 C/s.
    dry_fire_rate_c_per_s: f32 = 2.4,
    /// Consecutive 1 s windows above dry_fire_rate_c_per_s to latch dry-fire.
    dry_fire_windows: u8 = 2,
    /// Minimum window-averaged heater duty permille during dry-fire check.
    dry_fire_min_duty: u16 = 250,
    /// Stuck-ON SSR/TRIAC thermal runaway: temp rising faster than +0.6 C/s
    /// for consecutive windows while window-averaged heater duty is zero.
    runaway_rate_c_per_s: f32 = 0.6,
    runaway_windows: u8 = 3,
    /// Detached/loose RTD guard: window-averaged heater duty >= 80% with
    /// < 0.15 C/s rise for 12 s while below target and no cold-water flow.
    detached_rtd_min_duty: u16 = 800,
    detached_rtd_max_rate_c_per_s: f32 = 0.15,
    detached_rtd_windows: u8 = 12,
    /// Over-pressure critical fault threshold (jammed OPV / blocked line).
    over_pressure_bar: f32 = 13.5,
    over_pressure_ms: u32 = 1_500,
    /// Recoverable empty-tank guard (pump >= 70% & pressure < 0.8 bar for 5 s).
    empty_tank_min_pump_duty: u16 = 700,
    empty_tank_max_pressure_bar: f32 = 0.8,
    empty_tank_ms: u32 = 5_000,
    /// Maximum continuous steaming duration before auto-standby (default 15 min).
    max_continuous_steam_ms: u32 = 15 * 60_000,
    /// Brew toggle spam rate limit (max starts per 60 s window) & cumulative energy cap.
    max_brew_toggles_per_min: u8 = 8,
    max_cumulative_brew_ms: u32 = 180_000,
    /// M85 UI heartbeat staleness timeout in ms before activating House Default fallback.
    m85_heartbeat_timeout_ms: u32 = 3_000,
    /// Window period in ms for computing thermal slope dT/dt.
    slope_window_ms: u32 = 1_000,

    pub fn effectiveMaxShotMs(self: SafetyConfig) u32 {
        return std.math.clamp(self.max_shot_ms, min_shot_ms, max_allowed_shot_ms);
    }
};

/// Thermal-slope dT/dt dry-fire, detached-RTD, and stuck-TRIAC thermal runaway monitor.
/// Computes window-averaged heater duty across all samples in each `slope_window_ms`
/// window so brief zero-duty ticks at a window edge cannot mask dry-fire or runaway.
pub const ThermalSlopeMonitor = struct {
    cfg: SafetyConfig = .{},
    window_start_ms: u32 = 0,
    window_start_temp_c: f32 = 0.0,
    initialized: bool = false,
    duty_sum: u64 = 0,
    duty_samples: u32 = 0,
    detached_eligible_in_window: bool = true,
    dry_fire_streak: u8 = 0,
    runaway_streak: u8 = 0,
    detached_streak: u8 = 0,
    last_rate_c_per_s: f32 = 0.0,
    last_avg_duty: u16 = 0,

    pub fn init(cfg: SafetyConfig) ThermalSlopeMonitor {
        return .{ .cfg = cfg };
    }

    pub fn reset(self: *ThermalSlopeMonitor) void {
        self.initialized = false;
        self.duty_sum = 0;
        self.duty_samples = 0;
        self.detached_eligible_in_window = true;
        self.dry_fire_streak = 0;
        self.runaway_streak = 0;
        self.detached_streak = 0;
        self.last_rate_c_per_s = 0.0;
        self.last_avg_duty = 0;
    }

    pub const SlopeVerdict = struct {
        dry_fire: bool = false,
        heater_runaway: bool = false,
        rtd_detached: bool = false,
        rate_c_per_s: f32 = 0.0,
        window_closed: bool = false,
    };

    /// Backward-compatible update (detached-RTD check disabled unless context provided).
    pub fn update(
        self: *ThermalSlopeMonitor,
        now_ms: u32,
        temp_c: f32,
        heater_duty_permille: u16,
    ) SlopeVerdict {
        return self.updateWithContext(now_ms, temp_c, heater_duty_permille, false);
    }

    /// Update monitor on control tick with boiler temperature, commanded heater duty,
    /// and whether the boiler is below target without cold-water inflow (for detached-RTD guard).
    pub fn updateWithContext(
        self: *ThermalSlopeMonitor,
        now_ms: u32,
        temp_c: f32,
        heater_duty_permille: u16,
        below_target_no_flow: bool,
    ) SlopeVerdict {
        if (!std.math.isFinite(temp_c)) {
            return .{ .rate_c_per_s = self.last_rate_c_per_s };
        }
        if (!self.initialized) {
            self.initialized = true;
            self.window_start_ms = now_ms;
            self.window_start_temp_c = temp_c;
            self.duty_sum = 0;
            self.duty_samples = 0;
            self.detached_eligible_in_window = below_target_no_flow;
            return .{};
        }

        self.duty_sum += @as(u64, @min(heater_duty_permille, 1000));
        self.duty_samples += 1;
        if (!below_target_no_flow) {
            self.detached_eligible_in_window = false;
        }

        const dt_ms = elapsedSince(now_ms, self.window_start_ms);
        if (dt_ms < self.cfg.slope_window_ms) {
            return .{ .rate_c_per_s = self.last_rate_c_per_s };
        }

        const avg_duty: u16 = @intCast(self.duty_sum / @max(self.duty_samples, 1));
        self.last_avg_duty = avg_duty;

        const dt_s = @as(f32, @floatFromInt(dt_ms)) / 1000.0;
        const rate = (temp_c - self.window_start_temp_c) / dt_s;
        self.last_rate_c_per_s = rate;

        const detached_ok = self.detached_eligible_in_window;

        // Reset accumulators for next window.
        self.window_start_ms = now_ms;
        self.window_start_temp_c = temp_c;
        self.duty_sum = 0;
        self.duty_samples = 0;
        self.detached_eligible_in_window = below_target_no_flow;

        if (avg_duty >= self.cfg.dry_fire_min_duty and rate >= self.cfg.dry_fire_rate_c_per_s) {
            if (self.dry_fire_streak < 255) self.dry_fire_streak += 1;
        } else {
            self.dry_fire_streak = 0;
        }

        if (avg_duty == 0 and rate >= self.cfg.runaway_rate_c_per_s) {
            if (self.runaway_streak < 255) self.runaway_streak += 1;
        } else {
            self.runaway_streak = 0;
        }

        if (detached_ok and avg_duty >= self.cfg.detached_rtd_min_duty and rate < self.cfg.detached_rtd_max_rate_c_per_s) {
            if (self.detached_streak < 255) self.detached_streak += 1;
        } else {
            self.detached_streak = 0;
        }

        return .{
            .dry_fire = self.dry_fire_streak >= self.cfg.dry_fire_windows,
            .heater_runaway = self.runaway_streak >= self.cfg.runaway_windows,
            .rtd_detached = self.detached_streak >= self.cfg.detached_rtd_windows,
            .rate_c_per_s = rate,
            .window_closed = true,
        };
    }
};

/// Brew toggle spam rate-limiter and cumulative extraction energy guard.
/// Prevents rapid OFF/ON rocker hammering from bypassing `max_shot_ms` or
/// overheating the ULKA pump / 3-way solenoid coils.
pub const BrewRateGuard = struct {
    pub const window_ms: u32 = 60_000;
    pub const max_ring: usize = 16;

    toggle_times: [max_ring]u32 = @splat(0),
    toggle_valid: [max_ring]bool = @splat(false),
    toggle_head: usize = 0,
    cumulative_brew_ms: u32 = 0,

    pub fn reset(self: *BrewRateGuard) void {
        self.* = .{};
    }

    /// Record a new brew start attempt. Returns `false` if toggle spam limit exceeded.
    pub fn recordStart(self: *BrewRateGuard, now_ms: u32, max_toggles_per_min: u8) bool {
        const limit: u8 = @max(max_toggles_per_min, 1);
        var recent: u8 = 0;
        for (self.toggle_times, self.toggle_valid) |ts, valid| {
            if (valid and elapsedSince(now_ms, ts) < window_ms) {
                if (recent < 255) recent += 1;
            }
        }
        self.toggle_times[self.toggle_head] = now_ms;
        self.toggle_valid[self.toggle_head] = true;
        self.toggle_head = (self.toggle_head + 1) % max_ring;
        return recent < limit;
    }

    /// Advance cumulative pump-on energy leaky bucket. Returns `true` if limit exceeded.
    pub fn updateEnergy(self: *BrewRateGuard, active: bool, dt_ms: u32, max_cumulative_ms: u32) bool {
        if (active) {
            self.cumulative_brew_ms = self.cumulative_brew_ms +| dt_ms;
        } else {
            const decay = dt_ms / 2;
            self.cumulative_brew_ms = self.cumulative_brew_ms -| decay;
        }
        return active and self.cumulative_brew_ms >= max_cumulative_ms;
    }
};

/// M85 heartbeat monitor implementing UI-independent House Default fallback.
/// When M85 stops updating `m85_heartbeat_ms` (hang, crash, or OTA reboot),
/// `fallback_active` turns true so M33 continues running 93 C / 9 bar via
/// physical Brew/Steam switches without tripping the safety relay.
pub const M85HeartbeatMonitor = struct {
    timeout_ms: u32 = 3_000,
    last_seen_hb: u32 = 0,
    last_change_local_ms: u32 = 0,
    ever_seen: bool = false,
    fallback_active: bool = true,

    pub fn init(timeout_ms: u32) M85HeartbeatMonitor {
        return .{ .timeout_ms = @max(timeout_ms, 100) };
    }

    pub fn update(self: *M85HeartbeatMonitor, local_now_ms: u32, remote_hb_ms: u32) bool {
        if (!self.ever_seen) {
            if (remote_hb_ms != 0) {
                self.ever_seen = true;
                self.last_seen_hb = remote_hb_ms;
                self.last_change_local_ms = local_now_ms;
                self.fallback_active = false;
            } else {
                // Until M85 sends its first heartbeat, M33 operates autonomously in House Default.
                self.fallback_active = true;
            }
            return self.fallback_active;
        }

        if (remote_hb_ms != self.last_seen_hb) {
            self.last_seen_hb = remote_hb_ms;
            self.last_change_local_ms = local_now_ms;
            self.fallback_active = false;
            return false;
        }

        const stale = elapsedSince(local_now_ms, self.last_change_local_ms) > self.timeout_ms;
        self.fallback_active = stale;
        return stale;
    }
};

/// Watchdog supervisor task handles registered with `WdtSupervisor`.
pub const WdtTaskHandles = struct {
    zc_isr: u8 = WdtSupervisor.handle_invalid,
    control_loop: u8 = WdtSupervisor.handle_invalid,
    sensor_poll: u8 = WdtSupervisor.handle_invalid,
};

/// Outcome of one watchdog rail tick (`POEG` + `IWDT` + `WdtSupervisor` -> `TPS3823`).
pub const WatchdogTickAction = struct {
    feed_iwdt: bool = false,
    strobe_tps3823_wdi: bool = false,
    assert_poeg_shutoff: bool = false,
    supervisor_healthy: bool = false,
};

/// Deterministic bare-metal M33 watchdog supervisor bridge.
/// Zero heap, zero RTOS dependency; enforces per-task deadlines identically on
/// bare-metal RA8D2 Cortex-M33 and host unit tests.
pub const BareMetalWdtBridge = struct {
    var sup: WdtSupervisor = .{};
    var current_ms: u32 = 0;

    pub fn installAndInit(
        now_ms: u32,
        zc_deadline_ms: u32,
        ctrl_deadline_ms: u32,
        sensor_deadline_ms: u32,
    ) WdtSupervisor.Error!WdtTaskHandles {
        const cs = CriticalSection.enter();
        defer cs.exit();
        sup.init();
        current_ms = now_ms;
        return .{
            .zc_isr = try sup.registerTask(now_ms, zc_deadline_ms),
            .control_loop = try sup.registerTask(now_ms, ctrl_deadline_ms),
            .sensor_poll = try sup.registerTask(now_ms, sensor_deadline_ms),
        };
    }

    pub fn setNow(now_ms: u32) void {
        const cs = CriticalSection.enter();
        defer cs.exit();
        current_ms = now_ms;
    }

    pub fn checkin(handle: u8, now_ms: u32) void {
        const cs = CriticalSection.enter();
        defer cs.exit();
        current_ms = now_ms;
        sup.checkin(handle, now_ms) catch {};
    }

    /// Evaluate `WdtSupervisor` + critical fault state to decide whether to
    /// refresh RA8D2 IWDT, strobe external TPS3823 WDI (holding HV_EN high),
    /// or assert POEG hardware output shutoff.
    pub fn evaluateRail(now_ms: u32, critical_fault: bool) WatchdogTickAction {
        const cs = CriticalSection.enter();
        defer cs.exit();
        current_ms = now_ms;
        const sup_ok = sup.tick(now_ms) catch false;
        if (!sup_ok) {
            // M33 task hung: stop feeding BOTH IWDT and TPS3823, and trip POEG.
            return .{
                .feed_iwdt = false,
                .strobe_tps3823_wdi = false,
                .assert_poeg_shutoff = true,
                .supervisor_healthy = false,
            };
        }
        if (critical_fault) {
            // M33 CPU is still alive and reporting faults to M85, so keep IWDT
            // alive for diagnostics, assert POEG shutoff, and WITHHOLD TPS3823
            // WDI so hardware HV_EN rail drops out unconditionally.
            return .{
                .feed_iwdt = true,
                .strobe_tps3823_wdi = false,
                .assert_poeg_shutoff = true,
                .supervisor_healthy = true,
            };
        }
        return .{
            .feed_iwdt = true,
            .strobe_tps3823_wdi = true,
            .assert_poeg_shutoff = false,
            .supervisor_healthy = true,
        };
    }

    pub fn deinit() void {
        const cs = CriticalSection.enter();
        defer cs.exit();
        sup.deinit();
    }
};

test "FaultFlags matches shared ABI critical mask 0x0003_63EF and hard-latch set" {
    var f = FaultFlags{};
    try std.testing.expect(!f.hasCriticalFault());
    try std.testing.expect(!f.hasHardLatchFault());
    try std.testing.expect(!f.blocksBrew());

    // Non-fatal bits must NOT trigger hasCriticalFault().
    const non_fatal = FaultFlags{
        .pressure_fault = true,
        .shot_timeout = true,
        .power_on_brew_latched = true,
        .bldc_stall = true,
        .m85_ui_timeout = true,
        .power_on_steam_latched = true,
        .empty_tank = true,
    };
    try std.testing.expect(!non_fatal.hasCriticalFault());
    try std.testing.expect(!non_fatal.hasHardLatchFault());

    // M85 UI crash/timeout MUST NOT trigger critical shutdown or block physical brew.
    f.m85_ui_timeout = true;
    try std.testing.expect(!f.hasCriticalFault());
    try std.testing.expect(!f.blocksBrew());

    // Check every bit 0..19 against 0x0003_63EF.
    var bit: u5 = 0;
    while (bit < 20) : (bit += 1) {
        const mask: u32 = @as(u32, 1) << bit;
        const single = FaultFlags.fromU32(mask);
        const expected_crit = (mask & 0x0003_63EF) != 0;
        try std.testing.expectEqual(expected_crit, single.hasCriticalFault());
    }

    // Hard-latch set: over_temp(7), dry_fire_dt_dt(8), heater_runaway(9), rtd_detached(16).
    try std.testing.expect((FaultFlags{ .over_temp = true }).hasHardLatchFault());
    try std.testing.expect((FaultFlags{ .dry_fire_dt_dt = true }).hasHardLatchFault());
    try std.testing.expect((FaultFlags{ .heater_runaway = true }).hasHardLatchFault());
    try std.testing.expect((FaultFlags{ .rtd_detached = true }).hasHardLatchFault());
    try std.testing.expect(!(FaultFlags{ .over_pressure = true }).hasHardLatchFault());
    try std.testing.expect((FaultFlags{ .over_pressure = true }).hasCriticalFault());
}

test "WdtSupervisor elapsedSince guards against ISR-newer timestamp wraparound" {
    var sup = WdtSupervisor{};
    sup.init();
    const h = try sup.registerTask(1000, 80);

    // Simulate ISR preemption stamping checkin at 1001 while main loop holds now_ms = 1000.
    try sup.checkin(h, 1001);
    try std.testing.expect(try sup.tick(1000));

    // Normal expiry past 80 ms deadline still trips reliably.
    try std.testing.expect(!(try sup.tick(1082)));
}

test "ThermalSlopeMonitor catches 1.10 kg dry-fire (2.4 C/s), detached RTD (12 s), and runaway" {
    var mon = ThermalSlopeMonitor.init(.{});

    // Full boiler at 1.55 C/s with 1000 duty MUST NOT trip dry-fire.
    _ = mon.updateWithContext(0, 25.0, 1000, true);
    try std.testing.expect(!mon.updateWithContext(1_000, 26.55, 1000, true).dry_fire);
    try std.testing.expect(!mon.updateWithContext(2_000, 28.10, 1000, true).dry_fire);

    // Empty 1.10 kg brass boiler at 2.8 C/s with window-averaged duty >= 250 trips on window 2.
    mon.reset();
    _ = mon.updateWithContext(0, 25.0, 1000, true);
    try std.testing.expect(!mon.updateWithContext(1_000, 27.8, 1000, true).dry_fire);
    try std.testing.expect(mon.updateWithContext(2_000, 30.6, 1000, true).dry_fire);

    // Detached RTD: >= 80% duty with < 0.15 C/s rise for 12 s while below target.
    mon.reset();
    _ = mon.updateWithContext(0, 25.0, 1000, true);
    var sec: u32 = 1;
    while (sec <= 11) : (sec += 1) {
        const v = mon.updateWithContext(sec * 1_000, 25.0 + 0.05 * @as(f32, @floatFromInt(sec)), 900, true);
        try std.testing.expect(!v.rtd_detached);
    }
    const v12 = mon.updateWithContext(12_000, 25.6, 900, true);
    try std.testing.expect(v12.rtd_detached);

    // Stuck-ON TRIAC: commanded duty == 0, temp climbs +1.0 C/s for 3 windows.
    mon.reset();
    _ = mon.update(10_000, 93.0, 0);
    try std.testing.expect(!mon.update(11_000, 94.0, 0).heater_runaway);
    try std.testing.expect(!mon.update(12_000, 95.0, 0).heater_runaway);
    try std.testing.expect(mon.update(13_000, 96.0, 0).heater_runaway);
}

test "M85HeartbeatMonitor activates House Default fallback on stall and recovers" {
    var hb = M85HeartbeatMonitor.init(3_000);
    try std.testing.expect(hb.update(100, 0));
    try std.testing.expect(!hb.update(200, 10));
    try std.testing.expect(!hb.update(1_000, 20));
    try std.testing.expect(!hb.update(3_900, 20));
    try std.testing.expect(hb.update(4_001, 20));
    try std.testing.expect(!hb.update(4_500, 21));
}

test "BareMetalWdtBridge integrates fw_wdt_supervisor with IWDT, POEG, and TPS3823" {
    defer BareMetalWdtBridge.deinit();
    const h = try BareMetalWdtBridge.installAndInit(100, 50, 100, 200);

    const ok = BareMetalWdtBridge.evaluateRail(140, false);
    try std.testing.expect(ok.supervisor_healthy);
    try std.testing.expect(ok.feed_iwdt);
    try std.testing.expect(ok.strobe_tps3823_wdi);
    try std.testing.expect(!ok.assert_poeg_shutoff);

    const faulted = BareMetalWdtBridge.evaluateRail(145, true);
    try std.testing.expect(faulted.supervisor_healthy);
    try std.testing.expect(!faulted.strobe_tps3823_wdi);
    try std.testing.expect(faulted.assert_poeg_shutoff);

    BareMetalWdtBridge.checkin(h.control_loop, 150);
    BareMetalWdtBridge.checkin(h.sensor_poll, 150);
    const hung = BareMetalWdtBridge.evaluateRail(160, false);
    try std.testing.expect(!hung.supervisor_healthy);
    try std.testing.expect(!hung.feed_iwdt);
    try std.testing.expect(!hung.strobe_tps3823_wdi);
    try std.testing.expect(hung.assert_poeg_shutoff);
}
