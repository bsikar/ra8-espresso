//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Shared-SRAM IPC wire contract (`ESP1`, version 1, base `0x2218_0000`)
//! matching `src/board/m33/ipc.zig` byte-for-byte, plus M85-local
//! BLE scale and OTA display status structures.

const builtin = @import("builtin");
const std = @import("std");

pub const shared_sram_base: usize = 0x2218_0000;
pub const magic_esp1: u32 = 0x4553_5031; // "ESP1"
pub const protocol_version: u16 = 1;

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
        return switch (raw) {
            0 => .standby,
            1 => .preheat,
            2 => .ready,
            3 => .brewing,
            4 => .steaming,
            5 => .backflush,
            6 => .fault,
            7 => .cooldown,
            8 => .hot_water,
            9 => .descale,
            else => .fault,
        };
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

pub const ScheduleFlags = struct {
    pub const vacation: u8 = 1 << 0;
    pub const skip_next_wake: u8 = 1 << 1;
};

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
        return switch (raw) {
            0 => .ok,
            1 => .rejected_fault,
            2 => .rejected_range,
            3 => .rejected_interlock,
            else => .unknown_cmd,
        };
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

pub const FaultFlags = struct {
    pub const rtd_open: u32 = 1 << 0;
    pub const rtd_short: u32 = 1 << 1;
    pub const rtd_oor: u32 = 1 << 2;
    pub const rtd_spi_fail: u32 = 1 << 3;
    pub const pressure_fault: u32 = 1 << 4;
    pub const zc_missing: u32 = 1 << 5;
    pub const zc_freq_oor: u32 = 1 << 6;
    pub const over_temp: u32 = 1 << 7;
    pub const dry_fire_dt_dt: u32 = 1 << 8;
    pub const heater_runaway: u32 = 1 << 9;
    pub const shot_timeout: u32 = 1 << 10;
    pub const power_on_brew_latched: u32 = 1 << 11;
    pub const bldc_stall: u32 = 1 << 12;
    pub const poeg_tripped: u32 = 1 << 13;
    pub const wdt_missed: u32 = 1 << 14;
    pub const m85_ui_timeout: u32 = 1 << 15;
    pub const rtd_detached: u32 = 1 << 16;
    pub const over_pressure: u32 = 1 << 17;
    pub const power_on_steam_latched: u32 = 1 << 18;
    pub const empty_tank: u32 = 1 << 19;

    /// Matches M33 `hasCriticalFault` (bits 0..3, 5..9, 13..14, 16..17).
    pub const fatal_mask: u32 = 0x0003_63EF;

    /// Hard-latched faults that require a full physical power cycle.
    pub const hard_latch_mask: u32 = over_temp | dry_fire_dt_dt | heater_runaway | rtd_detached;

    pub const interlock_mask: u32 = power_on_brew_latched | power_on_steam_latched | shot_timeout;

    pub const known_mask: u32 = 0x000F_FFFF;

    pub fn hasFatal(flags: u32) bool {
        return (flags & fatal_mask) != 0;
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
};

pub const ScheduleDay = extern struct {
    enabled: u8 = 0,
    hour: u8 = 6,
    minute: u8 = 30,
    reserved: u8 = 0,
};

pub const Header = extern struct {
    magic: u32 = magic_esp1,
    version: u16 = protocol_version,
    size_bytes: u16 = @sizeOf(SharedBlock),
    m33_boot_count: u32 = 0,
    reserved: u32 = 0,
};

pub const Telemetry = extern struct {
    seq: u32 = 0,
    uptime_ms: u32 = 0,
    temp_c_x100: i32 = 2200,
    target_temp_c_x100: i32 = 9300,
    pressure_bar_x1000: u32 = 0,
    target_pressure_bar_x1000: u32 = 9000,
    shot_elapsed_ms: u32 = 0,
    fault_flags: u32 = 0,
    flow_ml_s_x100: u16 = 0,
    heater_duty_permille: u16 = 0,
    pump_duty_permille: u16 = 0,
    bldc_rpm: u16 = 0,
    ac_freq_hz_x10: u16 = 600,
    auto_sleep_remaining_s: u16 = 2700,
    rtc_year: u16 = 2026,
    mode: u8 = 0,
    active_profile_id: u8 = 0,
    relay_closed: u8 = 0,
    solenoid_open: u8 = 0,
    switches_raw: u8 = 0,
    switches_armed: u8 = 0,
    ui_fallback_active: u8 = 0,
    pump_mode: u8 = 0,
    rtc_month: u8 = 1,
    rtc_day: u8 = 1,
    rtc_weekday: u8 = 4,
    rtc_hour: u8 = 6,
    rtc_minute: u8 = 30,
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

pub const Command = extern struct {
    seq: u32 = 0,
    cmd_id: u32 = 0,
    m85_heartbeat_ms: u32 = 0,
    target_brew_temp_c_x100: i32 = 9300,
    target_steam_temp_c_x100: i32 = 14800,
    target_pressure_bar_x1000: u32 = 9000,
    rtc_year: u16 = 2026,
    cmd_type: u8 = 0,
    profile_id: u8 = 0,
    requested_mode: u8 = 0,
    auto_sleep_min: u8 = 45,
    rtc_month: u8 = 1,
    rtc_day: u8 = 1,
    rtc_weekday: u8 = 4,
    rtc_hour: u8 = 6,
    rtc_minute: u8 = 30,
    rtc_second: u8 = 0,
    schedule_days: [7]ScheduleDay = @splat(.{}),
};

pub const Ack = extern struct {
    last_cmd_id: u32 = 0,
    last_status: u8 = 0,
    reserved: [3]u8 = .{ 0, 0, 0 },
};

pub const SharedBlock = extern struct {
    header: Header = .{},
    telemetry: Telemetry = .{},
    command: Command = .{},
    ack: Ack = .{},
};

comptime {
    std.debug.assert(@sizeOf(ScheduleDay) == 4);
    std.debug.assert(@sizeOf(Header) == 16);
    std.debug.assert(@sizeOf(Telemetry) == 64);
    std.debug.assert(@sizeOf(Command) == 64);
    std.debug.assert(@sizeOf(Ack) == 8);
    std.debug.assert(@sizeOf(SharedBlock) == 152);
    std.debug.assert(@offsetOf(Telemetry, "mode") == 46);
    std.debug.assert(@offsetOf(Telemetry, "reserved") == 60);
    std.debug.assert(@offsetOf(Command, "cmd_type") == 26);
    std.debug.assert(@offsetOf(Command, "schedule_days") == 36);
}

inline fn memoryBarrier() void {
    if (comptime builtin.target.os.tag == .freestanding and
        (builtin.target.cpu.arch.isArm() or builtin.target.cpu.arch.isThumb()))
    {
        asm volatile ("dmb sy" ::: .{ .memory = true });
    } else {
        asm volatile ("" ::: .{ .memory = true });
    }
}

inline fn copyPayloadAfterSeqWrite(comptime T: type, dst: *T, src: *const T) void {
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

inline fn copyPayloadAfterSeqRead(comptime T: type, src: *const T, seq: u32) T {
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

pub fn readTelemetryStable(block: *const SharedBlock, max_retries: u32) ?Telemetry {
    const magic = @atomicLoad(u32, &block.header.magic, .acquire);
    memoryBarrier();
    const version = @as(*const volatile u16, &block.header.version).*;
    if (magic != magic_esp1 or version != protocol_version) {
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

pub fn readAck(block: *const SharedBlock) Ack {
    const cmd_id = @atomicLoad(u32, &block.ack.last_cmd_id, .acquire);
    memoryBarrier();
    const status = @as(*const volatile u8, &block.ack.last_status).*;
    memoryBarrier();
    return .{
        .last_cmd_id = cmd_id,
        .last_status = status,
    };
}

pub fn writeCommandSeqlock(block: *SharedBlock, next_cmd: Command) void {
    const cur = @atomicLoad(u32, &block.command.seq, .monotonic);
    const odd = (cur & ~@as(u32, 1)) +% 1;
    @atomicStore(u32, &block.command.seq, odd, .release);
    memoryBarrier();
    copyPayloadAfterSeqWrite(Command, &block.command, &next_cmd);
    memoryBarrier();
    @atomicStore(u32, &block.command.seq, odd +% 1, .release);
    memoryBarrier();
}

pub const BleScaleStatus = enum(u8) {
    disconnected = 0,
    scanning = 1,
    connecting = 2,
    connected = 3,

    pub fn label(self: BleScaleStatus) []const u8 {
        return switch (self) {
            .disconnected => "BLE: OFF",
            .scanning => "BLE: SCAN",
            .connecting => "BLE: PAIR",
            .connected => "BLE: OK",
        };
    }
};

pub const BleScaleState = struct {
    status: BleScaleStatus = .disconnected,
    weight_g_x10: i32 = 0,
    flow_g_s_x10: i16 = 0,
    battery_pct: u8 = 0,
    auto_tare: bool = true,
    device_name_buf: [20]u8 = @splat(0),
    device_name_len: u8 = 0,
    rssi: i8 = 0,

    pub fn deviceName(self: *const BleScaleState) []const u8 {
        if (self.device_name_len == 0) return "None";
        return self.device_name_buf[0..@min(self.device_name_len, self.device_name_buf.len)];
    }
};

pub const OtaUiPhase = enum(u8) {
    idle = 0,
    checking = 1,
    downloading = 2,
    verifying = 3,
    ready_reboot = 4,
    pending_confirm = 5,
    failed = 6,

    pub fn label(self: OtaUiPhase) []const u8 {
        return switch (self) {
            .idle => "UP TO DATE",
            .checking => "CHECKING",
            .downloading => "DOWNLOADING",
            .verifying => "VERIFYING",
            .ready_reboot => "REBOOT READY",
            .pending_confirm => "SELF-TEST",
            .failed => "OTA FAILED",
        };
    }
};

pub const OtaUiStatus = struct {
    phase: OtaUiPhase = .idle,
    progress_pct: u8 = 0,
    active_bank: u8 = 0,
    version_major: u8 = 1,
    version_minor: u8 = 0,
    version_patch: u8 = 0,
    c6_online: bool = true,
};

pub const WifiUiStatus = struct {
    connected: bool = false,
    provisioning_ap: bool = false,
    mqtt_connected: bool = false,
    mdns_active: bool = false,
    rssi_dbm: i8 = 0,
    ssid_buf: [32]u8 = @splat(0),
    ssid_len: u8 = 0,
    ip_buf: [24]u8 = @splat(0),
    ip_len: u8 = 0,

    pub fn ssidSlice(self: *const WifiUiStatus) []const u8 {
        if (self.ssid_len == 0) return if (self.provisioning_ap) "RA8-Espresso-Setup" else "Not configured";
        return self.ssid_buf[0..@min(self.ssid_len, self.ssid_buf.len)];
    }

    pub fn ipSlice(self: *const WifiUiStatus) []const u8 {
        if (self.ip_len == 0) return "0.0.0.0";
        return self.ip_buf[0..@min(self.ip_len, self.ip_buf.len)];
    }
};

/// Wire-identical mirror of `m33.profile_program.ProfileStage` (32 bytes).
pub const ProfileStageWire = extern struct {
    duration_ms: u32 = 0,
    target_start_x1000: u32 = 0,
    target_end_x1000: u32 = 0,
    limit_x1000: u32 = 0,
    exit_threshold_x1000: u32 = 0,
    temp_c_x100: i32 = 0,
    mode: u8 = 0,
    curve: u8 = 0,
    exit_cond: u8 = 0,
    solenoid_open: u8 = 1,
    phase_hint: u8 = 3,
    reserved: [3]u8 = .{ 0, 0, 0 },
};

/// Wire-identical mirror of `m33.profile_program.ProfileProgram` (400 bytes).
pub const ProfileProgramWire = extern struct {
    magic: u32 = 0x5052_4F47,
    version: u16 = 1,
    stage_count: u8 = 0,
    profile_id: u8 = 0,
    default_temp_c_x100: i32 = 9300,
    target_yield_g_x10: u16 = 360,
    max_shot_s: u16 = 60,
    stages: [12]ProfileStageWire = @splat(.{}),
};

pub const ProfileSlotBufferWire = extern struct {
    seq: u32 = 0,
    crc32: u32 = 0,
    reserved: [2]u32 = .{ 0, 0 },
    program: ProfileProgramWire = .{},
};

/// Double-buffered CRC32 `ActiveProfileSlot` mirror at `0x2218_0200` (848 bytes).
pub const ActiveProfileSlotWire = extern struct {
    active_idx: u32 = 0,
    generation: u32 = 0,
    reserved: [2]u32 = .{ 0, 0 },
    buffers: [2]ProfileSlotBufferWire = .{ .{}, .{} },

    pub fn publish(self: *ActiveProfileSlotWire, prog: ProfileProgramWire) bool {
        if (prog.stage_count == 0 or prog.stage_count > 12) return false;
        const cur_idx = @atomicLoad(u32, &self.active_idx, .acquire) & 1;
        const next_idx: u32 = cur_idx ^ 1;
        const next_gen = @atomicLoad(u32, &self.generation, .monotonic) +% 1;
        const buf = ProfileSlotBufferWire{
            .seq = next_gen,
            .crc32 = std.hash.Crc32.hash(std.mem.asBytes(&prog)),
            .program = prog,
        };
        const dst: *volatile ProfileSlotBufferWire = &self.buffers[next_idx];
        dst.* = buf;
        memoryBarrier();
        @atomicStore(u32, &self.active_idx, next_idx, .release);
        @atomicStore(u32, &self.generation, next_gen, .release);
        memoryBarrier();
        return true;
    }
};

/// Seqlock-protected live BLE/wired scale bridge at `0x2218_0100` (16 bytes).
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
};

/// Complete shared-SRAM layout at `0x2218_0000` matching `m33.profile_program.SharedIpcMemory`.
pub const SharedIpcMemory = extern struct {
    mailbox: SharedBlock = .{},
    _pad0: [0x0100 - @sizeOf(SharedBlock)]u8 = @splat(0),
    scale_live: ScaleLiveBridgeWire = .{},
    _pad1: [0x0200 - 0x0100 - @sizeOf(ScaleLiveBridgeWire)]u8 = @splat(0),
    profile_slot: ActiveProfileSlotWire = .{},

    comptime {
        std.debug.assert(@sizeOf(ProfileStageWire) == 32);
        std.debug.assert(@sizeOf(ProfileProgramWire) == 400);
        std.debug.assert(@sizeOf(ProfileSlotBufferWire) == 416);
        std.debug.assert(@sizeOf(ActiveProfileSlotWire) == 848);
        std.debug.assert(@sizeOf(ScaleLiveBridgeWire) == 16);
        std.debug.assert(@offsetOf(SharedIpcMemory, "mailbox") == 0);
        std.debug.assert(@offsetOf(SharedIpcMemory, "scale_live") == 0x0100);
        std.debug.assert(@offsetOf(SharedIpcMemory, "profile_slot") == 0x0200);
    }
};

test "ESP1 SharedBlock matches M33 wire sizes and seqlock round-trip" {
    var blk: SharedBlock = .{};
    blk.telemetry.seq = 4;
    blk.telemetry.temp_c_x100 = 9315;
    blk.telemetry.pressure_bar_x1000 = 9000;
    blk.telemetry.mode = @backingInt(MachineMode.cooldown);
    blk.telemetry.reserved = .{ 2, TelemetryStatusFlags.steam_ready | TelemetryStatusFlags.heat_soaked, 85, 3 };

    const snap = readTelemetryStable(&blk, 4).?;
    try std.testing.expectEqual(@as(i32, 9315), snap.temp_c_x100);
    try std.testing.expectEqual(@as(u32, 9000), snap.pressure_bar_x1000);
    try std.testing.expectEqual(MachineMode.cooldown, MachineMode.fromRaw(snap.mode));
    try std.testing.expectEqual(@as(u8, 2), snap.activePhaseRaw());
    try std.testing.expect(snap.isSteamReady());
    try std.testing.expect(snap.isHeatSoaked());
    try std.testing.expectEqual(@as(u8, 85), snap.soakPct());
    try std.testing.expectEqual(@as(u8, 3), snap.backflushCycle());

    blk.telemetry.seq = 5;
    try std.testing.expect(readTelemetryStable(&blk, 3) == null);

    var cmd: Command = .{};
    cmd.cmd_id = 7;
    cmd.cmd_type = @backingInt(CommandType.set_schedule_flags);
    cmd.requested_mode = ScheduleFlags.vacation;
    writeCommandSeqlock(&blk, cmd);
    try std.testing.expectEqual(@as(u32, 2), blk.command.seq);
    try std.testing.expectEqual(@as(u32, 7), blk.command.cmd_id);
    try std.testing.expectEqual(ScheduleFlags.vacation, blk.command.requested_mode);

    blk.ack = .{ .last_cmd_id = 7, .last_status = @backingInt(AckStatus.ok) };
    const ack = readAck(&blk);
    try std.testing.expectEqual(@as(u32, 7), ack.last_cmd_id);
    try std.testing.expectEqual(AckStatus.ok, AckStatus.fromRaw(ack.last_status));
}

test "FaultFlags aligns fatal_mask with M33 and provides plain-English recovery guidance" {
    try std.testing.expectEqual(@as(u32, 0x0003_63EF), FaultFlags.fatal_mask);
    try std.testing.expect(!FaultFlags.hasFatal(FaultFlags.m85_ui_timeout));
    try std.testing.expect(!FaultFlags.hasFatal(FaultFlags.shot_timeout));
    try std.testing.expect(!FaultFlags.hasFatal(FaultFlags.power_on_brew_latched));
    try std.testing.expect(!FaultFlags.hasFatal(FaultFlags.power_on_steam_latched));
    try std.testing.expect(!FaultFlags.hasFatal(FaultFlags.empty_tank));
    try std.testing.expect(FaultFlags.hasFatal(FaultFlags.dry_fire_dt_dt));
    try std.testing.expect(FaultFlags.hasFatal(FaultFlags.rtd_detached));
    try std.testing.expect(FaultFlags.hasFatal(FaultFlags.over_pressure));

    try std.testing.expectEqual(FaultRecovery.power_cycle, FaultFlags.recoveryKind(FaultFlags.over_temp));
    try std.testing.expectEqual(FaultRecovery.power_cycle, FaultFlags.recoveryKind(FaultFlags.rtd_detached));
    try std.testing.expectEqual(FaultRecovery.flip_switch, FaultFlags.recoveryKind(FaultFlags.power_on_steam_latched));
    try std.testing.expectEqual(FaultRecovery.refill_water, FaultFlags.recoveryKind(FaultFlags.empty_tank));
    try std.testing.expectEqual(FaultRecovery.clearable_reset, FaultFlags.recoveryKind(FaultFlags.poeg_tripped));
    try std.testing.expectEqual(FaultRecovery.auto_recover, FaultFlags.recoveryKind(FaultFlags.m85_ui_timeout));
    try std.testing.expectEqual(@as(u32, 2), FaultFlags.activeCount(FaultFlags.dry_fire_dt_dt | FaultFlags.m85_ui_timeout));
}
