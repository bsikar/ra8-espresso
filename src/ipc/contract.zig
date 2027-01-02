//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Canonical zero-heap, freestanding shared-SRAM IPC wire contract (`ESP1`, version 1)
//! between RA8D2 Cortex-M33 safety core and Cortex-M85 UI/network core at `0x2218_0000`.
//!
//! Concurrency model:
//!   - Lock-free seqlock (`seq` odd = write in progress, even = stable snapshot)
//!   - Explicit ARM `dmb sy` memory barriers + acquire/release atomic ordering
//!     around seqlock transitions so payload loads/stores cannot reorder across `seq`.
//!   - Single-writer ownership per region:
//!       * `header`, `telemetry`, `ack`: written ONLY by M33, read by M85
//!       * `command`, `scale_live`, `profile_slot`: written ONLY by M85, read by M33
//!   - Fixed 4-byte aligned `extern struct`s with zero implicit padding.

const builtin = @import("builtin");
const std = @import("std");
const root = @This();

pub const shared_sram_base_addr: usize = 0x2218_0000;
pub const ipc_magic: u32 = 0x4553_5031; // "ESP1"
pub const ipc_version: u16 = 1;
pub const telemetry_period_ms: u32 = 50; // 20 Hz

pub const max_stages: usize = 12;
pub const profile_program_magic: u32 = 0x5052_4F47; // "PROG"
pub const profile_program_version: u16 = 1;

pub const scale_live_offset: usize = 0x0100;
pub const profile_slot_offset: usize = 0x0200;
pub const scale_live_addr: usize = shared_sram_base_addr + scale_live_offset;
pub const active_profile_slot_addr: usize = shared_sram_base_addr + profile_slot_offset;

pub const max_flow_ml_s_x1000: u32 = 12_000;
pub const max_pressure_mbar: u32 = 12_000;
pub const min_brew_temp_c: f32 = 80.0;
pub const max_brew_temp_c: f32 = 105.0;
pub const house_default_pressure_bar: f32 = 9.0;

/// Full data memory barrier on freestanding ARM/Thumb; compiler memory fence on host.
pub inline fn memoryBarrier() void {
    if (comptime builtin.target.os.tag == .freestanding and
        (builtin.target.cpu.arch.isArm() or builtin.target.cpu.arch.isThumb()))
    {
        asm volatile ("dmb sy" ::: .{ .memory = true });
    } else {
        asm volatile ("" ::: .{ .memory = true });
    }
}

pub inline fn copyPayloadAfterSeqWrite(comptime T: type, dst: *T, src: *const T) void {
    comptime {
        std.debug.assert(@offsetOf(T, "seq") == 0);
        std.debug.assert(@sizeOf(T) > @sizeOf(u32));
        std.debug.assert((@sizeOf(T) % 4) == 0);
    }
    const dst_words: [*]volatile u32 = @ptrCast(dst);
    const src_words: [*]const u32 = @ptrCast(src);
    const word_count = @sizeOf(T) / @sizeOf(u32);
    var i: usize = 1;
    while (i < word_count) : (i += 1) {
        dst_words[i] = src_words[i];
    }
}

pub inline fn copyPayloadAfterSeqRead(comptime T: type, src: *const T, seq: u32) T {
    comptime {
        std.debug.assert(@offsetOf(T, "seq") == 0);
        std.debug.assert(@sizeOf(T) > @sizeOf(u32));
        std.debug.assert((@sizeOf(T) % 4) == 0);
    }
    var out: T = undefined;
    const dst_words: [*]u32 = @ptrCast(&out);
    const src_words: [*]const volatile u32 = @ptrCast(src);
    const word_count = @sizeOf(T) / @sizeOf(u32);
    dst_words[0] = seq;
    var i: usize = 1;
    while (i < word_count) : (i += 1) {
        dst_words[i] = src_words[i];
    }
    return out;
}

pub const MachineMode = enum(u8) {
    standby = 0,
    preheat = 1,
    ready = 2,
    brewing = 3,
    steaming = 4,
    backflush = 5,
    fault = 6,
    cooldown = 7,
    hot_water = 8,
    descale = 9,

    pub fn fromRaw(raw: u8) MachineMode {
        return std.enums.fromInt(MachineMode, raw) orelse .fault;
    }

    pub fn label(self: MachineMode) []const u8 {
        return switch (self) {
            .standby => "STANDBY",
            .preheat => "PREHEAT",
            .ready => "READY",
            .brewing => "BREWING",
            .steaming => "STEAMING",
            .backflush => "BACKFLUSH",
            .fault => "FAULT",
            .cooldown => "COOLING",
            .hot_water => "HOT WATER",
            .descale => "DESCALE",
        };
    }

    pub fn asStr(self: MachineMode) []const u8 {
        return switch (self) {
            .standby => "standby",
            .preheat => "preheat",
            .ready => "ready",
            .brewing => "brewing",
            .steaming => "steaming",
            .backflush => "backflush",
            .fault => "fault",
            .cooldown => "cooldown",
            .hot_water => "hot_water",
            .descale => "descale",
        };
    }

    pub fn isPoweredOn(self: MachineMode) bool {
        return self != .standby;
    }
};

pub const CommandType = enum(u8) {
    none = 0,
    select_profile = 1,
    set_mode = 2,
    set_targets = 3,
    update_schedule = 4,
    sync_rtc = 5,
    clear_faults = 6,
    start_backflush = 7,
    stop_shot = 8,
    start_descale = 9,
    set_schedule_flags = 10,
    load_profile = 11,
};

/// Bitmask carried in `Command.requested_mode` for `CommandType.set_schedule_flags`.
pub const ScheduleFlags = struct {
    pub const vacation: u8 = 1 << 0;
    pub const vacation_mode: u8 = 1 << 0;
    pub const skip_next_wake: u8 = 1 << 1;
};

/// Active shot phase reported in `Telemetry.reserved[0]`.
pub const ActivePhase = enum(u8) {
    idle = 0,
    preinfuse = 1,
    bloom = 2,
    extract = 3,
    decline = 4,
    complete = 5,
};

/// Status flag bitmask reported in `Telemetry.reserved[1]`.
pub const TelemetryStatusFlags = struct {
    pub const shot_stop_latched: u8 = 1 << 0;
    pub const steam_ready: u8 = 1 << 1;
    pub const heat_soaked: u8 = 1 << 2;
    pub const vacation_mode: u8 = 1 << 3;
    pub const skip_next_wake: u8 = 1 << 4;
    pub const dreamsteam_enabled: u8 = 1 << 5;
};

pub const AckStatus = enum(u8) {
    ok = 0,
    rejected_fault = 1,
    rejected_range = 2,
    rejected_interlock = 3,
    unknown_cmd = 4,

    pub fn fromRaw(raw: u8) AckStatus {
        return std.enums.fromInt(AckStatus, raw) orelse .unknown_cmd;
    }

    pub fn userMessage(self: AckStatus) []const u8 {
        return switch (self) {
            .ok => "Saved!",
            .rejected_fault => "Blocked: active safety fault",
            .rejected_range => "Value out of safe range",
            .rejected_interlock => "Action blocked: check switch or power cycle",
            .unknown_cmd => "Unsupported command",
        };
    }
};

pub const FaultRecovery = enum(u8) {
    none = 0,
    power_cycle = 1,
    flip_switch = 2,
    refill_water = 3,
    clearable_reset = 4,
    auto_recover = 5,
};

/// Shared ABI critical fault mask: bits 0..3, 5..9, 13..14, 16..17.
/// Excludes pressure_fault(4), shot_timeout(10), power_on_brew_latched(11),
/// bldc_stall(12), m85_ui_timeout(15), power_on_steam_latched(18), empty_tank(19).
pub const fatal_mask: u32 = 0x0003_63EF;

/// Bit-exact packed fault register shared between M33 safety supervisor and M85 (`Telemetry.fault_flags`).
pub const FaultBits = packed struct(u32) {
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

    pub const critical_mask: u32 = fatal_mask;

    pub fn toU32(self: FaultBits) u32 {
        return @bitCast(self);
    }

    pub fn fromU32(bits: u32) FaultBits {
        return @bitCast(bits);
    }

    /// Critical faults that MUST immediately open the 16 A safety relay and
    /// kill heater, pump, and solenoid outputs.
    pub fn hasCriticalFault(self: FaultBits) bool {
        return (self.toU32() & critical_mask) != 0;
    }

    /// Hardware-severe faults requiring power-cycle / manual service rather
    /// than a remote M85 clear command.
    pub fn hasHardLatchFault(self: FaultBits) bool {
        return self.over_temp or self.dry_fire_dt_dt or self.heater_runaway or self.rtd_detached;
    }

    /// Faults that block starting or continuing an espresso extraction or backflush.
    pub fn blocksBrew(self: FaultBits) bool {
        return self.hasCriticalFault() or
            self.shot_timeout or
            self.power_on_brew_latched or
            self.bldc_stall or
            self.empty_tank;
    }
};

/// Canonical u32 bitmask constants and presentation helpers derived directly from `FaultBits`.
pub const FaultFlags = struct {
    pub const rtd_open: u32 = (FaultBits{ .rtd_open = true }).toU32();
    pub const rtd_short: u32 = (FaultBits{ .rtd_short = true }).toU32();
    pub const rtd_oor: u32 = (FaultBits{ .rtd_oor = true }).toU32();
    pub const rtd_spi_fail: u32 = (FaultBits{ .rtd_spi_fail = true }).toU32();
    pub const pressure_fault: u32 = (FaultBits{ .pressure_fault = true }).toU32();
    pub const zc_missing: u32 = (FaultBits{ .zero_cross_missing = true }).toU32();
    pub const zc_freq_oor: u32 = (FaultBits{ .zero_cross_freq_oor = true }).toU32();
    pub const over_temp: u32 = (FaultBits{ .over_temp = true }).toU32();
    pub const dry_fire_dt_dt: u32 = (FaultBits{ .dry_fire_dt_dt = true }).toU32();
    pub const heater_runaway: u32 = (FaultBits{ .heater_runaway = true }).toU32();
    pub const shot_timeout: u32 = (FaultBits{ .shot_timeout = true }).toU32();
    pub const power_on_brew_latched: u32 = (FaultBits{ .power_on_brew_latched = true }).toU32();
    pub const bldc_stall: u32 = (FaultBits{ .bldc_stall = true }).toU32();
    pub const poeg_tripped: u32 = (FaultBits{ .poeg_tripped = true }).toU32();
    pub const wdt_missed: u32 = (FaultBits{ .wdt_missed = true }).toU32();
    pub const m85_ui_timeout: u32 = (FaultBits{ .m85_ui_timeout = true }).toU32();
    pub const rtd_detached: u32 = (FaultBits{ .rtd_detached = true }).toU32();
    pub const over_pressure: u32 = (FaultBits{ .over_pressure = true }).toU32();
    pub const power_on_steam_latched: u32 = (FaultBits{ .power_on_steam_latched = true }).toU32();
    pub const empty_tank: u32 = (FaultBits{ .empty_tank = true }).toU32();

    pub const fatal_mask: u32 = root.fatal_mask;
    pub const hard_latch_mask: u32 = over_temp | dry_fire_dt_dt | heater_runaway | rtd_detached;
    pub const interlock_mask: u32 = power_on_brew_latched | power_on_steam_latched | shot_timeout;
    pub const known_mask: u32 = 0x000F_FFFF;

    pub fn hasFatal(flags: u32) bool {
        return (flags & FaultFlags.fatal_mask) != 0;
    }

    pub fn isHardLatched(flags: u32) bool {
        return (flags & hard_latch_mask) != 0;
    }

    pub fn activeCount(flags: u32) u32 {
        return @popCount(flags & known_mask);
    }

    pub fn recoveryKind(flags: u32) FaultRecovery {
        if (flags == 0) return .none;
        if ((flags & hard_latch_mask) != 0) return .power_cycle;
        if (!hasFatal(flags)) {
            if ((flags & interlock_mask) != 0) return .flip_switch;
            if ((flags & empty_tank) != 0) return .refill_water;
            if (flags == m85_ui_timeout) return .auto_recover;
        }
        return .clearable_reset;
    }

    pub fn recoveryButtonLabel(flags: u32) []const u8 {
        return switch (recoveryKind(flags)) {
            .none => "",
            .power_cycle => "POWER CYCLE",
            .flip_switch => "FLIP SWITCH",
            .refill_water => "REFILL/RESET",
            .clearable_reset => "RESET",
            .auto_recover => "RECONNECTING",
        };
    }

    pub fn primarySummary(flags: u32) []const u8 {
        if ((flags & dry_fire_dt_dt) != 0) return "Boiler dry: refill tank & power cycle";
        if ((flags & heater_runaway) != 0) return "Heater overheat: power cycle required";
        if ((flags & over_temp) != 0) return "Boiler too hot: cool & power cycle";
        if ((flags & rtd_detached) != 0) return "Temp sensor detached: power cycle";
        if ((flags & over_pressure) != 0) return "Over-pressure shutoff: check valve";
        if ((flags & rtd_open) != 0) return "Temp sensor disconnected: check wiring";
        if ((flags & rtd_short) != 0) return "Temp sensor short: check wiring";
        if ((flags & rtd_oor) != 0) return "Temp sensor error: out of range";
        if ((flags & rtd_spi_fail) != 0) return "Temp sensor error: check board cable";
        if ((flags & poeg_tripped) != 0) return "Safety shutoff triggered: power off";
        if ((flags & wdt_missed) != 0) return "Controller reset required";
        if ((flags & zc_missing) != 0) return "AC power signal lost: check outlet";
        if ((flags & zc_freq_oor) != 0) return "AC line frequency out of range";
        if ((flags & pressure_fault) != 0) return "Pressure sensor lost: 9-bar safe mode";
        if ((flags & bldc_stall) != 0) return "Pump stall detected: check water";
        if ((flags & empty_tank) != 0) return "Water tank empty: refill and prime";
        if ((flags & shot_timeout) != 0) return "60s shot limit: flip BREW switch OFF";
        if ((flags & power_on_brew_latched) != 0) return "Flip BREW switch OFF to arm";
        if ((flags & power_on_steam_latched) != 0) return "Flip STEAM switch OFF to arm";
        if ((flags & m85_ui_timeout) != 0) return "Backup mode active (safe 93 C)";
        return "OK";
    }

    pub fn primaryCode(flags: u32) []const u8 {
        if ((flags & dry_fire_dt_dt) != 0) return "dry_fire";
        if ((flags & over_temp) != 0) return "over_temp";
        if ((flags & heater_runaway) != 0) return "heater_runaway";
        if ((flags & rtd_detached) != 0) return "rtd_detached";
        if ((flags & over_pressure) != 0) return "over_pressure";
        if ((flags & rtd_open) != 0) return "rtd_open";
        if ((flags & rtd_short) != 0) return "rtd_short";
        if ((flags & rtd_oor) != 0) return "rtd_oor";
        if ((flags & rtd_spi_fail) != 0) return "rtd_spi_fail";
        if ((flags & zc_missing) != 0) return "zc_missing";
        if ((flags & zc_freq_oor) != 0) return "zc_freq_oor";
        if ((flags & poeg_tripped) != 0) return "poeg_tripped";
        if ((flags & wdt_missed) != 0) return "wdt_missed";
        if ((flags & pressure_fault) != 0) return "pressure_fault";
        if ((flags & bldc_stall) != 0) return "bldc_stall";
        if ((flags & empty_tank) != 0) return "empty_tank";
        if ((flags & shot_timeout) != 0) return "shot_timeout";
        if ((flags & power_on_brew_latched) != 0) return "power_on_brew_latched";
        if ((flags & power_on_steam_latched) != 0) return "power_on_steam_latched";
        if ((flags & m85_ui_timeout) != 0) return "m85_ui_timeout";
        return "none";
    }
};

/// Single weekday wake alarm entry (0 = Sunday .. 6 = Saturday, 4 bytes).
pub const ScheduleDay = extern struct {
    enabled: u8 = 0,
    hour: u8 = 6,
    minute: u8 = 15,
    reserved: u8 = 0,

    pub fn isValid(self: ScheduleDay) bool {
        return (self.enabled == 0 or self.enabled == 1) and
            self.hour <= 23 and
            self.minute <= 59;
    }
};

pub const Header = extern struct {
    magic: u32 = ipc_magic,
    version: u16 = ipc_version,
    size_bytes: u16 = @sizeOf(SharedMailbox),
    m33_boot_count: u32 = 0,
    reserved: u32 = 0,
};

/// 20 Hz telemetry snapshot published by Cortex-M33 for Cortex-M85 UI & MQTT.
/// `reserved[4]` layout (shared ABI):
///   [0] = active_phase (0=idle,1=preinfuse,2=bloom,3=extract,4=decline,5=complete)
///   [1] = status_flags (bit0=shot_stop_latched, bit1=steam_ready, bit2=heat_soaked,
///                       bit3=vacation_mode, bit4=skip_next_wake, bit5=dreamsteam_enabled)
///   [2] = soak_pct (0..100)
///   [3] = backflush_cycle (0..5)
pub const Telemetry = extern struct {
    seq: u32 = 0,
    uptime_ms: u32 = 0,
    temp_c_x100: i32 = 0,
    target_temp_c_x100: i32 = 9300,
    pressure_bar_x1000: u32 = 0,
    target_pressure_bar_x1000: u32 = 9000,
    shot_elapsed_ms: u32 = 0,
    fault_flags: u32 = 0,
    flow_ml_s_x100: u16 = 0,
    heater_duty_permille: u16 = 0,
    pump_duty_permille: u16 = 0,
    bldc_rpm: u16 = 0,
    ac_freq_hz_x10: u16 = 0,
    auto_sleep_remaining_s: u16 = 0,
    rtc_year: u16 = 2026,
    mode: u8 = @backingInt(MachineMode.standby),
    active_profile_id: u8 = 0,
    relay_closed: u8 = 0,
    solenoid_open: u8 = 0,
    switches_raw: u8 = 0,
    switches_armed: u8 = 0,
    ui_fallback_active: u8 = 1,
    pump_mode: u8 = 0,
    rtc_month: u8 = 1,
    rtc_day: u8 = 1,
    rtc_weekday: u8 = 0,
    rtc_hour: u8 = 0,
    rtc_minute: u8 = 0,
    rtc_second: u8 = 0,
    reserved: [4]u8 = .{ 0, 0, 0, 0 },

    pub fn activePhaseRaw(self: Telemetry) u8 {
        return self.reserved[0];
    }

    pub fn statusFlags(self: Telemetry) u8 {
        return self.reserved[1];
    }

    pub fn soakPct(self: Telemetry) u8 {
        return @min(self.reserved[2], 100);
    }

    pub fn backflushCycle(self: Telemetry) u8 {
        return self.reserved[3];
    }

    pub fn isShotStopLatched(self: Telemetry) bool {
        if ((self.reserved[1] & TelemetryStatusFlags.shot_stop_latched) != 0) return true;
        return MachineMode.fromRaw(self.mode) == .ready and (self.switches_raw & 0b010) != 0;
    }

    pub fn isSteamReady(self: Telemetry) bool {
        return (self.reserved[1] & TelemetryStatusFlags.steam_ready) != 0;
    }

    pub fn isHeatSoaked(self: Telemetry) bool {
        return (self.reserved[1] & TelemetryStatusFlags.heat_soaked) != 0;
    }

    pub fn isVacationMode(self: Telemetry) bool {
        return (self.reserved[1] & TelemetryStatusFlags.vacation_mode) != 0;
    }

    pub fn isSkipNextWake(self: Telemetry) bool {
        return (self.reserved[1] & TelemetryStatusFlags.skip_next_wake) != 0;
    }

    pub fn isDreamSteamEnabled(self: Telemetry) bool {
        return (self.reserved[1] & TelemetryStatusFlags.dreamsteam_enabled) != 0;
    }
};

/// Command and heartbeat slot written by Cortex-M85 and consumed by Cortex-M33.
pub const Command = extern struct {
    seq: u32 = 0,
    cmd_id: u32 = 0,
    m85_heartbeat_ms: u32 = 0,
    target_brew_temp_c_x100: i32 = 0,
    target_steam_temp_c_x100: i32 = 0,
    target_pressure_bar_x1000: u32 = 0,
    rtc_year: u16 = 2026,
    cmd_type: u8 = @backingInt(CommandType.none),
    profile_id: u8 = 0,
    requested_mode: u8 = 0,
    auto_sleep_min: u8 = 0,
    rtc_month: u8 = 1,
    rtc_day: u8 = 1,
    rtc_weekday: u8 = 0,
    rtc_hour: u8 = 0,
    rtc_minute: u8 = 0,
    rtc_second: u8 = 0,
    schedule_days: [7]ScheduleDay = @splat(.{}),
};

/// Command acknowledgement written by Cortex-M33 after executing `cmd_id`.
pub const Ack = extern struct {
    last_cmd_id: u32 = 0,
    last_status: u8 = @backingInt(AckStatus.ok),
    reserved: [3]u8 = .{ 0, 0, 0 },
};

/// Complete shared-SRAM mailbox at `0x2218_0000` (152 bytes).
pub const SharedMailbox = extern struct {
    header: Header = .{},
    telemetry: Telemetry = .{},
    command: Command = .{},
    ack: Ack = .{},

    /// Initialize ONLY M33-owned regions (`header`, `telemetry`, `ack`).
    /// Never wipes M85-owned `command` so an M33 reboot does not race M85 writes.
    pub fn initM33(self: *SharedMailbox, boot_count: u32) void {
        @atomicStore(u32, &self.header.magic, 0, .release);
        memoryBarrier();
        const tel_dst: *volatile Telemetry = &self.telemetry;
        tel_dst.* = .{};
        const ack_dst: *volatile Ack = &self.ack;
        ack_dst.* = .{};
        const ver_dst: *volatile u16 = &self.header.version;
        ver_dst.* = ipc_version;
        const sz_dst: *volatile u16 = &self.header.size_bytes;
        sz_dst.* = @sizeOf(SharedMailbox);
        const bc_dst: *volatile u32 = &self.header.m33_boot_count;
        bc_dst.* = boot_count;
        const res_dst: *volatile u32 = &self.header.reserved;
        res_dst.* = 0;
        memoryBarrier();
        @atomicStore(u32, &self.header.magic, ipc_magic, .release);
        memoryBarrier();
    }

    /// M33 publishes telemetry via seqlock (odd seq -> volatile payload words -> barrier -> even seq).
    pub fn writeTelemetry(self: *SharedMailbox, snapshot: Telemetry) void {
        const start_seq = @atomicLoad(u32, &self.telemetry.seq, .monotonic);
        const odd_seq = if ((start_seq & 1) == 0) start_seq +% 1 else start_seq;
        const even_seq = odd_seq +% 1;
        @atomicStore(u32, &self.telemetry.seq, odd_seq, .release);
        memoryBarrier();
        copyPayloadAfterSeqWrite(Telemetry, &self.telemetry, &snapshot);
        memoryBarrier();
        @atomicStore(u32, &self.telemetry.seq, even_seq, .release);
        memoryBarrier();
    }

    /// M85 reads a consistent telemetry snapshot via seqlock; returns null on torn read.
    pub fn readTelemetry(self: *const SharedMailbox) ?Telemetry {
        var tries: u8 = 0;
        while (tries < 4) : (tries += 1) {
            const s1 = @atomicLoad(u32, &self.telemetry.seq, .acquire);
            if ((s1 & 1) != 0) continue;
            memoryBarrier();
            const snap = copyPayloadAfterSeqRead(Telemetry, &self.telemetry, s1);
            memoryBarrier();
            const s2 = @atomicLoad(u32, &self.telemetry.seq, .acquire);
            if (s1 == s2) return snap;
        }
        return null;
    }

    /// M85 writes command via seqlock (odd seq -> volatile payload words -> barrier -> even seq).
    pub fn writeCommand(self: *SharedMailbox, cmd: Command) void {
        const start_seq = @atomicLoad(u32, &self.command.seq, .monotonic);
        const odd_seq = if ((start_seq & 1) == 0) start_seq +% 1 else start_seq;
        const even_seq = odd_seq +% 1;
        @atomicStore(u32, &self.command.seq, odd_seq, .release);
        memoryBarrier();
        copyPayloadAfterSeqWrite(Command, &self.command, &cmd);
        memoryBarrier();
        @atomicStore(u32, &self.command.seq, even_seq, .release);
        memoryBarrier();
    }

    /// M33 reads a consistent command snapshot via seqlock; returns null on torn read.
    pub fn readCommand(self: *const SharedMailbox) ?Command {
        var tries: u8 = 0;
        while (tries < 4) : (tries += 1) {
            const s1 = @atomicLoad(u32, &self.command.seq, .acquire);
            if ((s1 & 1) != 0) continue;
            memoryBarrier();
            const cmd = copyPayloadAfterSeqRead(Command, &self.command, s1);
            memoryBarrier();
            const s2 = @atomicLoad(u32, &self.command.seq, .acquire);
            if (s1 == s2) return cmd;
        }
        return null;
    }

    pub fn writeAck(self: *SharedMailbox, cmd_id: u32, status: AckStatus) void {
        const status_dst: *volatile u8 = &self.ack.last_status;
        status_dst.* = @backingInt(status);
        const r_dst: *volatile [3]u8 = &self.ack.reserved;
        r_dst.* = .{ 0, 0, 0 };
        memoryBarrier();
        @atomicStore(u32, &self.ack.last_cmd_id, cmd_id, .release);
        memoryBarrier();
    }
};

pub fn readTelemetryStable(block: *const SharedMailbox, max_retries: u32) ?Telemetry {
    const magic = @atomicLoad(u32, &block.header.magic, .acquire);
    memoryBarrier();
    const version = @as(*const volatile u16, &block.header.version).*;
    if (magic != ipc_magic or version != ipc_version) {
        return null;
    }
    var attempt: u32 = 0;
    while (attempt < max_retries) : (attempt += 1) {
        const s1 = @atomicLoad(u32, &block.telemetry.seq, .acquire);
        if ((s1 & 1) != 0) continue;
        memoryBarrier();
        const snap = copyPayloadAfterSeqRead(Telemetry, &block.telemetry, s1);
        memoryBarrier();
        const s2 = @atomicLoad(u32, &block.telemetry.seq, .acquire);
        if (s1 == s2) return snap;
    }
    return null;
}

pub fn readAck(block: *const SharedMailbox) Ack {
    const cmd_id = @atomicLoad(u32, &block.ack.last_cmd_id, .acquire);
    memoryBarrier();
    const status = @as(*const volatile u8, &block.ack.last_status).*;
    memoryBarrier();
    return .{
        .last_cmd_id = cmd_id,
        .last_status = status,
    };
}

pub fn writeCommandSeqlock(block: *SharedMailbox, next_cmd: Command) void {
    block.writeCommand(next_cmd);
}

pub const ControlMode = enum(u8) {
    pressure = 0,
    flow = 1,
};

pub const CurveKind = enum(u8) {
    linear = 0,
    ease_in = 1,
    ease_out = 2,
    step = 3,
};

pub const ExitCond = enum(u8) {
    none = 0,
    pressure_gte = 1,
    pressure_lte = 2,
    flow_gte = 3,
    flow_lte = 4,
    weight_gte = 5,
    volume_gte = 6,
    time_gte = 7,
};

/// Single stage in a multi-stage espresso profile (32 bytes, zero implicit padding).
pub const ProfileStageWire = extern struct {
    duration_ms: u32 = 0,
    /// Target start: mbar in pressure mode, uL/s (mL/s * 1000) in flow mode.
    target_start_x1000: u32 = 0,
    /// Target end: mbar in pressure mode, uL/s (mL/s * 1000) in flow mode.
    target_end_x1000: u32 = 0,
    /// Cross-loop limiter (0 = disabled): mL/s*1000 cap in pressure mode; mbar cap in flow mode.
    limit_x1000: u32 = 0,
    /// Exit threshold (mbar, mL/s*1000, g*1000, mL*1000, or ms depending on `exit_cond`).
    exit_threshold_x1000: u32 = 0,
    /// Per-stage brew temperature in 0.01 C (0 = inherit `ProfileProgramWire.default_temp_c_x100`).
    temp_c_x100: i32 = 0,
    mode: u8 = @backingInt(ControlMode.pressure),
    curve: u8 = @backingInt(CurveKind.linear),
    exit_cond: u8 = @backingInt(ExitCond.none),
    solenoid_open: u8 = 1,
    phase_hint: u8 = @backingInt(ActivePhase.extract),
    reserved: [3]u8 = .{ 0, 0, 0 },
};

/// Fixed-layout zero-heap espresso program uploaded from M85 to M33 (400 bytes).
pub const ProfileProgramWire = extern struct {
    magic: u32 = profile_program_magic,
    version: u16 = profile_program_version,
    stage_count: u8 = 0,
    profile_id: u8 = 0,
    default_temp_c_x100: i32 = 9300,
    target_yield_g_x10: u16 = 360,
    max_shot_s: u16 = 60,
    stages: [max_stages]ProfileStageWire = @splat(.{}),

    pub fn isValid(self: *const ProfileProgramWire) bool {
        if (self.magic != profile_program_magic or self.version != profile_program_version) return false;
        if (self.stage_count == 0 or self.stage_count > max_stages) return false;
        const def_temp = @as(f32, @floatFromInt(self.default_temp_c_x100)) / 100.0;
        if (def_temp < min_brew_temp_c or def_temp > max_brew_temp_c) return false;

        var i: usize = 0;
        while (i < self.stage_count) : (i += 1) {
            const st = self.stages[i];
            if (st.duration_ms == 0) return false;
            const mode = std.enums.fromInt(ControlMode, st.mode) orelse return false;
            if (std.enums.fromInt(CurveKind, st.curve) == null) return false;
            if (std.enums.fromInt(ExitCond, st.exit_cond) == null) return false;
            if (st.solenoid_open > 1) return false;

            if (st.temp_c_x100 != 0) {
                const st_temp = @as(f32, @floatFromInt(st.temp_c_x100)) / 100.0;
                if (st_temp < min_brew_temp_c or st_temp > max_brew_temp_c) return false;
            }
            switch (mode) {
                .pressure => {
                    if (st.target_start_x1000 > max_pressure_mbar or st.target_end_x1000 > max_pressure_mbar) return false;
                    if (st.limit_x1000 > max_flow_ml_s_x1000) return false;
                },
                .flow => {
                    if (st.target_start_x1000 > max_flow_ml_s_x1000 or st.target_end_x1000 > max_flow_ml_s_x1000) return false;
                    if (st.limit_x1000 > max_pressure_mbar) return false;
                },
            }
        }
        return true;
    }

    pub fn stageTempC(self: *const ProfileProgramWire, idx: usize) f32 {
        const raw = if (idx < self.stage_count and self.stages[idx].temp_c_x100 != 0)
            self.stages[idx].temp_c_x100
        else
            self.default_temp_c_x100;
        const t = @as(f32, @floatFromInt(raw)) / 100.0;
        return std.math.clamp(t, min_brew_temp_c, max_brew_temp_c);
    }

    pub fn defaultTempC(self: *const ProfileProgramWire) f32 {
        const t = @as(f32, @floatFromInt(self.default_temp_c_x100)) / 100.0;
        return std.math.clamp(t, min_brew_temp_c, max_brew_temp_c);
    }

    pub fn nominalPeakPressureBar(self: *const ProfileProgramWire) f32 {
        var peak_mbar: u32 = 0;
        var i: usize = 0;
        while (i < self.stage_count) : (i += 1) {
            const st = self.stages[i];
            if (st.mode == @backingInt(ControlMode.pressure)) {
                peak_mbar = @max(peak_mbar, @max(st.target_start_x1000, st.target_end_x1000));
            } else if (st.limit_x1000 > 0) {
                peak_mbar = @max(peak_mbar, st.limit_x1000);
            }
        }
        if (peak_mbar == 0) return house_default_pressure_bar;
        return @as(f32, @floatFromInt(peak_mbar)) / 1000.0;
    }
};

/// Single CRC32-sealed slot buffer (416 bytes).
pub const ProfileSlotBufferWire = extern struct {
    seq: u32 = 0,
    crc32: u32 = 0,
    reserved: [2]u32 = .{ 0, 0 },
    program: ProfileProgramWire = .{},

    pub fn computeCrc32(prog: *const ProfileProgramWire) u32 {
        return std.hash.Crc32.hash(std.mem.asBytes(prog));
    }

    pub fn seal(self: *ProfileSlotBufferWire, seq: u32) void {
        self.seq = seq;
        self.reserved = .{ 0, 0 };
        self.crc32 = computeCrc32(&self.program);
    }

    pub fn isValid(self: *const ProfileSlotBufferWire) bool {
        if (!self.program.isValid()) return false;
        return self.crc32 == computeCrc32(&self.program);
    }
};

/// Double-buffered CRC32 active profile transfer slot in `SRAM_IPC` @ `0x2218_0200` (848 bytes).
pub const ActiveProfileSlotWire = extern struct {
    active_idx: u32 = 0,
    generation: u32 = 0,
    reserved: [2]u32 = .{ 0, 0 },
    buffers: [2]ProfileSlotBufferWire = .{ .{}, .{} },

    /// M85 writer: populate inactive buffer, seal CRC32, barrier, flip `active_idx`.
    pub fn publish(self: *ActiveProfileSlotWire, prog: ProfileProgramWire) bool {
        if (!prog.isValid()) return false;
        const cur_idx = @atomicLoad(u32, &self.active_idx, .acquire) & 1;
        const next_idx: u32 = cur_idx ^ 1;
        const next_gen = @atomicLoad(u32, &self.generation, .monotonic) +% 1;

        var buf = ProfileSlotBufferWire{ .program = prog };
        buf.seal(next_gen);

        const dst: *volatile ProfileSlotBufferWire = &self.buffers[next_idx];
        dst.* = buf;
        memoryBarrier();
        @atomicStore(u32, &self.active_idx, next_idx, .release);
        @atomicStore(u32, &self.generation, next_gen, .release);
        memoryBarrier();
        return true;
    }

    /// M33 reader: load active buffer, verify CRC32, generation parity, and safety bounds.
    pub fn latch(self: *const ActiveProfileSlotWire) ?ProfileProgramWire {
        var tries: u8 = 0;
        while (tries < 4) : (tries += 1) {
            const gen1 = @atomicLoad(u32, &self.generation, .acquire);
            if (gen1 == 0) return null;
            const idx = @atomicLoad(u32, &self.active_idx, .acquire) & 1;
            memoryBarrier();
            const src: *const volatile ProfileSlotBufferWire = &self.buffers[idx];
            const copy = src.*;
            memoryBarrier();
            const gen2 = @atomicLoad(u32, &self.generation, .acquire);
            if (gen1 == gen2 and copy.seq == gen1 and copy.isValid()) {
                return copy.program;
            }
        }
        return null;
    }
};

/// Seqlock-protected live BLE/wired scale bridge written by M85 and read by M33 (16 bytes @ `0x2218_0100`).
pub const ScaleLiveBridgeWire = extern struct {
    seq: u32 = 0,
    weight_g_x10: i32 = 0,
    flow_g_s_x100: i16 = 0,
    valid: u8 = 0,
    connected: u8 = 0,
    timestamp_ms: u32 = 0,

    pub fn write(self: *ScaleLiveBridgeWire, weight_g_x10: i32, flow_g_s_x100: i16, valid: bool, connected: bool, now_ms: u32) void {
        const cur = @atomicLoad(u32, &self.seq, .monotonic);
        const odd = (cur & ~@as(u32, 1)) +% 1;
        @atomicStore(u32, &self.seq, odd, .release);
        memoryBarrier();
        const next: ScaleLiveBridgeWire = .{
            .seq = odd,
            .weight_g_x10 = weight_g_x10,
            .flow_g_s_x100 = flow_g_s_x100,
            .valid = if (valid) 1 else 0,
            .connected = if (connected) 1 else 0,
            .timestamp_ms = now_ms,
        };
        copyPayloadAfterSeqWrite(ScaleLiveBridgeWire, self, &next);
        memoryBarrier();
        @atomicStore(u32, &self.seq, odd +% 1, .release);
        memoryBarrier();
    }

    pub fn read(self: *const ScaleLiveBridgeWire) ?ScaleLiveBridgeWire {
        var tries: u8 = 0;
        while (tries < 4) : (tries += 1) {
            const s1 = @atomicLoad(u32, &self.seq, .acquire);
            if ((s1 & 1) != 0) continue;
            memoryBarrier();
            const snap = copyPayloadAfterSeqRead(ScaleLiveBridgeWire, self, s1);
            memoryBarrier();
            const s2 = @atomicLoad(u32, &self.seq, .acquire);
            if (s1 == s2) return snap;
        }
        return null;
    }
};

/// Complete shared `SRAM_IPC` layout (`0x2218_0000`) preserving 152-byte `SharedMailbox` at offset 0.
pub const SharedIpcMemory = extern struct {
    mailbox: SharedMailbox = .{},
    _pad0: [scale_live_offset - @sizeOf(SharedMailbox)]u8 = @splat(0),
    scale_live: ScaleLiveBridgeWire = .{},
    _pad1: [profile_slot_offset - scale_live_offset - @sizeOf(ScaleLiveBridgeWire)]u8 = @splat(0),
    profile_slot: ActiveProfileSlotWire = .{},
};

comptime {
    std.debug.assert(@sizeOf(ScheduleDay) == 4);
    std.debug.assert(@sizeOf(Header) == 16);
    std.debug.assert(@sizeOf(Telemetry) == 64);
    std.debug.assert(@sizeOf(Command) == 64);
    std.debug.assert(@sizeOf(Ack) == 8);
    std.debug.assert(@sizeOf(SharedMailbox) == 152);
    std.debug.assert(@offsetOf(Telemetry, "mode") == 46);
    std.debug.assert(@offsetOf(Telemetry, "reserved") == 60);
    std.debug.assert(@offsetOf(Command, "cmd_type") == 26);
    std.debug.assert(@offsetOf(Command, "schedule_days") == 36);
    std.debug.assert(@offsetOf(SharedMailbox, "header") == 0);
    std.debug.assert(@offsetOf(SharedMailbox, "telemetry") == 16);
    std.debug.assert(@offsetOf(SharedMailbox, "command") == 80);
    std.debug.assert(@offsetOf(SharedMailbox, "ack") == 144);
    std.debug.assert(@sizeOf(ProfileStageWire) == 32);
    std.debug.assert(@sizeOf(ProfileProgramWire) == 400);
    std.debug.assert(@sizeOf(ProfileSlotBufferWire) == 416);
    std.debug.assert(@sizeOf(ActiveProfileSlotWire) == 848);
    std.debug.assert(@sizeOf(ScaleLiveBridgeWire) == 16);
    std.debug.assert(@offsetOf(SharedIpcMemory, "mailbox") == 0);
    std.debug.assert(@offsetOf(SharedIpcMemory, "scale_live") == scale_live_offset);
    std.debug.assert(@offsetOf(SharedIpcMemory, "profile_slot") == profile_slot_offset);
    std.debug.assert(@sizeOf(SharedIpcMemory) <= 64 * 1024);
}

test "IPC contract enforces byte-exact ESP1 layout, fault mask parity, and seqlock round-trip" {
    var mem: SharedIpcMemory = .{};
    mem.mailbox.initM33(1);
    mem.mailbox.writeTelemetry(.{
        .uptime_ms = 500,
        .temp_c_x100 = 9315,
        .pressure_bar_x1000 = 8950,
        .mode = @backingInt(MachineMode.ready),
        .reserved = .{ @backingInt(ActivePhase.extract), TelemetryStatusFlags.heat_soaked, 100, 0 },
    });
    const t = readTelemetryStable(&mem.mailbox, 4).?;
    try std.testing.expectEqual(@as(i32, 9315), t.temp_c_x100);
    try std.testing.expect(t.isHeatSoaked());

    mem.scale_live.write(365, 210, true, true, 1000);
    const s = mem.scale_live.read().?;
    try std.testing.expectEqual(@as(i32, 365), s.weight_g_x10);
    try std.testing.expectEqual(@as(u8, 1), s.valid);

    try std.testing.expectEqual(fatal_mask, FaultFlags.fatal_mask);
    try std.testing.expectEqual(fatal_mask, FaultBits.critical_mask);
    try std.testing.expectEqual(@as(u32, 1 << 7), FaultFlags.over_temp);
    try std.testing.expectEqual(@as(u32, 1 << 19), FaultFlags.empty_tank);
}
