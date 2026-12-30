//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap shared-SRAM IPC wire contract (`ESP1`, version 1) between RA8D2
//! Cortex-M33 safety core and Cortex-M85 UI/network core at 0x2218_0000.
//!
//! Concurrency model:
//!   - Lock-free seqlock (`seq` odd = write in progress, even = stable snapshot)
//!   - Explicit ARM `dmb sy` memory barriers + acquire/release atomic ordering
//!     around seqlock transitions so payload loads/stores cannot reorder across `seq`.
//!   - Single-writer ownership per region:
//!       * `header`, `telemetry`, `ack`: written ONLY by M33, read by M85
//!       * `command`: written ONLY by M85, read by M33 (`initM33` never wipes it)
//!   - Fixed 4-byte aligned `extern struct`s with zero implicit padding.

const builtin = @import("builtin");
const std = @import("std");
const rtc = @import("rtc_schedule.zig");

pub const shared_sram_base_addr: usize = 0x2218_0000;
pub const ipc_magic: u32 = 0x4553_5031; // "ESP1"
pub const ipc_version: u16 = 1;
pub const telemetry_period_ms: u32 = 50; // 20 Hz

/// Full data memory barrier on freestanding ARM/Thumb; compiler fence on host.
pub inline fn memoryBarrier() void {
    if (comptime builtin.target.os.tag == .freestanding and
        (builtin.target.cpu.arch.isArm() or builtin.target.cpu.arch.isThumb()))
    {
        asm volatile ("dmb sy" ::: .{ .memory = true });
    } else {
        std.atomic.spinLoopHint();
    }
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
pub const ScheduleFlagBits = struct {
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
pub const TelemetryStatusBits = struct {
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
    schedule_days: [7]rtc.DayWakeEntry = @splat(rtc.DayWakeEntry{}),
};

/// Command acknowledgement written by Cortex-M33 after executing `cmd_id`.
pub const Ack = extern struct {
    last_cmd_id: u32 = 0,
    last_status: u8 = @backingInt(AckStatus.ok),
    reserved: [3]u8 = .{ 0, 0, 0 },
};

/// Complete shared-SRAM mailbox at 0x2218_0000 (152 bytes, zero implicit padding).
pub const SharedMailbox = extern struct {
    header: Header = .{},
    telemetry: Telemetry = .{},
    command: Command = .{},
    ack: Ack = .{},

    comptime {
        std.debug.assert(@sizeOf(Header) == 16);
        std.debug.assert(@sizeOf(Telemetry) == 64);
        std.debug.assert(@sizeOf(Command) == 64);
        std.debug.assert(@sizeOf(Ack) == 8);
        std.debug.assert(@sizeOf(SharedMailbox) == 152);
        std.debug.assert(@offsetOf(SharedMailbox, "telemetry") == 16);
        std.debug.assert(@offsetOf(SharedMailbox, "command") == 80);
        std.debug.assert(@offsetOf(SharedMailbox, "ack") == 144);
    }

    /// Initialize ONLY M33-owned regions (`header`, `telemetry`, `ack`).
    /// Never wipes M85-owned `command` so an M33 reboot does not race M85 writes.
    pub fn initM33(self: *SharedMailbox, boot_count: u32) void {
        const tel_dst: *volatile Telemetry = &self.telemetry;
        tel_dst.* = .{};
        const ack_dst: *volatile Ack = &self.ack;
        ack_dst.* = .{};
        memoryBarrier();
        const hdr_dst: *volatile Header = &self.header;
        hdr_dst.* = .{
            .magic = ipc_magic,
            .version = ipc_version,
            .size_bytes = @sizeOf(SharedMailbox),
            .m33_boot_count = boot_count,
            .reserved = 0,
        };
        memoryBarrier();
    }

    /// Seqlock-protected write of M33 telemetry snapshot.
    pub fn writeTelemetry(self: *SharedMailbox, snap: Telemetry) void {
        const start_seq = @atomicLoad(u32, &self.telemetry.seq, .monotonic);
        const odd_seq = if ((start_seq & 1) == 0) start_seq +% 1 else start_seq;
        const even_seq = odd_seq +% 1;
        @atomicStore(u32, &self.telemetry.seq, odd_seq, .release);
        memoryBarrier();

        var next = snap;
        next.seq = odd_seq;
        const dst: *volatile Telemetry = &self.telemetry;
        dst.* = next;

        memoryBarrier();
        @atomicStore(u32, &self.telemetry.seq, even_seq, .release);
        memoryBarrier();
    }

    /// Seqlock-protected read of M33 telemetry snapshot (used by M85 and host tests).
    pub fn readTelemetry(self: *const SharedMailbox) ?Telemetry {
        var tries: u8 = 0;
        while (tries < 4) : (tries += 1) {
            const s1 = @atomicLoad(u32, &self.telemetry.seq, .acquire);
            if ((s1 & 1) != 0) continue;
            memoryBarrier();
            const src: *const volatile Telemetry = &self.telemetry;
            const snap = src.*;
            memoryBarrier();
            const s2 = @atomicLoad(u32, &self.telemetry.seq, .acquire);
            if (s1 == s2) return snap;
        }
        return null;
    }

    /// Seqlock-protected write of M85 command (used by M85 and host tests).
    pub fn writeCommand(self: *SharedMailbox, cmd: Command) void {
        const start_seq = @atomicLoad(u32, &self.command.seq, .monotonic);
        const odd_seq = if ((start_seq & 1) == 0) start_seq +% 1 else start_seq;
        const even_seq = odd_seq +% 1;
        @atomicStore(u32, &self.command.seq, odd_seq, .release);
        memoryBarrier();

        var next = cmd;
        next.seq = odd_seq;
        const dst: *volatile Command = &self.command;
        dst.* = next;

        memoryBarrier();
        @atomicStore(u32, &self.command.seq, even_seq, .release);
        memoryBarrier();
    }

    /// Seqlock-protected read of M85 command by M33.
    pub fn readCommand(self: *const SharedMailbox) ?Command {
        var tries: u8 = 0;
        while (tries < 4) : (tries += 1) {
            const s1 = @atomicLoad(u32, &self.command.seq, .acquire);
            if ((s1 & 1) != 0) continue;
            memoryBarrier();
            const src: *const volatile Command = &self.command;
            const cmd = src.*;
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

test "SharedMailbox enforces byte-exact ESP1 layout, seqlock round-trip, and preserves M85 command on initM33" {
    var mb = SharedMailbox{};
    mb.writeCommand(.{
        .cmd_id = 42,
        .m85_heartbeat_ms = 1234,
        .cmd_type = @backingInt(CommandType.set_schedule_flags),
        .requested_mode = ScheduleFlagBits.vacation_mode,
    });
    mb.initM33(2);
    try std.testing.expectEqual(ipc_magic, mb.header.magic);
    try std.testing.expectEqual(@as(u16, 152), mb.header.size_bytes);
    try std.testing.expectEqual(@as(u32, 2), mb.header.m33_boot_count);

    // M85-owned command region MUST survive M33 re-initialization.
    const preserved = mb.readCommand().?;
    try std.testing.expectEqual(@as(u32, 42), preserved.cmd_id);
    try std.testing.expectEqual(@as(u32, 1234), preserved.m85_heartbeat_ms);

    mb.writeTelemetry(.{
        .uptime_ms = 500,
        .temp_c_x100 = 9315,
        .pressure_bar_x1000 = 8950,
        .mode = @backingInt(MachineMode.cooldown),
        .reserved = .{ @backingInt(ActivePhase.extract), TelemetryStatusBits.heat_soaked, 100, 3 },
    });
    const t = mb.readTelemetry().?;
    try std.testing.expectEqual(@as(u32, 2), t.seq);
    try std.testing.expectEqual(@as(i32, 9315), t.temp_c_x100);
    try std.testing.expectEqual(@as(u32, 8950), t.pressure_bar_x1000);
    try std.testing.expectEqual(@as(u8, @backingInt(MachineMode.cooldown)), t.mode);
    try std.testing.expectEqual(@as(u8, 100), t.reserved[2]);

    mb.writeCommand(.{
        .cmd_id = 7,
        .m85_heartbeat_ms = 500,
        .cmd_type = @backingInt(CommandType.select_profile),
        .profile_id = 2,
    });
    const c = mb.readCommand().?;
    try std.testing.expectEqual(@as(u32, 7), c.cmd_id);
    try std.testing.expectEqual(@as(u8, 2), c.profile_id);

    // Odd seqlock rejects torn read cleanly.
    mb.command.seq = 3;
    try std.testing.expect(mb.readCommand() == null);
    mb.telemetry.seq = 5;
    try std.testing.expect(mb.readTelemetry() == null);

    mb.writeAck(7, .rejected_interlock);
    try std.testing.expectEqual(@as(u32, 7), mb.ack.last_cmd_id);
    try std.testing.expectEqual(@as(u8, @backingInt(AckStatus.rejected_interlock)), mb.ack.last_status);
}
