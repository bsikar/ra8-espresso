//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap shared machine/network state model, bounded command queue,
//! canonical 4-profile & schedule validation, 20-shot history ring buffer,
//! and freestanding `StreamTransport` interface aligned with M33 `ESP1` IPC.

const std = @import("std");

pub const builtin_profile_count: usize = 8;
pub const profile_count: usize = 12; // 8 Traditional + Modern presets + 4 custom slots
pub const max_profile_name: usize = 24;
pub const max_tz_len: usize = 48;
pub const max_cmd_queue: usize = 16;
pub const max_shot_history: usize = 20;

pub const min_brew_temp_c_x100: i32 = 8500;
pub const max_brew_temp_c_x100: i32 = 9800;
pub const min_steam_temp_c_x100: i32 = 13500;
pub const max_steam_temp_c_x100: i32 = 15000;
pub const max_pressure_bar_x1000: u32 = 12000;

pub const NetError = error{
    BufferTooSmall,
    InvalidHeader,
    InvalidRequest,
    InvalidFrame,
    InvalidAddress,
    ProtocolError,
    PayloadTooLarge,
    ConnectionClosed,
    WouldBlock,
    NotConnected,
    IoError,
};

pub const StreamTransport = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, buf: []u8) NetError!usize,
    writeFn: *const fn (ctx: *anyopaque, data: []const u8) NetError!usize,

    pub fn read(self: StreamTransport, buf: []u8) NetError!usize {
        return self.readFn(self.ctx, buf);
    }

    pub fn write(self: StreamTransport, data: []const u8) NetError!usize {
        return self.writeFn(self.ctx, data);
    }

    pub fn writeAll(self: StreamTransport, data: []const u8) NetError!void {
        var off: usize = 0;
        while (off < data.len) {
            const n = try self.writeFn(self.ctx, data[off..]);
            if (n == 0) return error.ConnectionClosed;
            off += n;
        }
    }
};

pub fn MemoryPipe(comptime cap: usize) type {
    return struct {
        const Self = @This();

        rx_buf: [cap]u8 = @splat(0),
        rx_head: usize = 0,
        rx_tail: usize = 0,

        tx_buf: [cap]u8 = @splat(0),
        tx_len: usize = 0,

        pub fn feedRx(self: *Self, data: []const u8) NetError!void {
            if (self.rx_tail + data.len > cap) return error.BufferTooSmall;
            @memcpy(self.rx_buf[self.rx_tail .. self.rx_tail + data.len], data);
            self.rx_tail += data.len;
        }

        pub fn writtenTx(self: *const Self) []const u8 {
            return self.tx_buf[0..self.tx_len];
        }

        pub fn resetTx(self: *Self) void {
            self.tx_len = 0;
        }

        pub fn reset(self: *Self) void {
            self.rx_head = 0;
            self.rx_tail = 0;
            self.tx_len = 0;
        }

        pub fn transport(self: *Self) StreamTransport {
            return .{
                .ctx = @ptrCast(self),
                .readFn = readImpl,
                .writeFn = writeImpl,
            };
        }

        fn readImpl(ctx: *anyopaque, out: []u8) NetError!usize {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const avail = self.rx_tail - self.rx_head;
            if (avail == 0) return 0;
            const take = @min(avail, out.len);
            @memcpy(out[0..take], self.rx_buf[self.rx_head .. self.rx_head + take]);
            self.rx_head += take;
            return take;
        }

        fn writeImpl(ctx: *anyopaque, data: []const u8) NetError!usize {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.tx_len + data.len > cap) return error.BufferTooSmall;
            @memcpy(self.tx_buf[self.tx_len .. self.tx_len + data.len], data);
            self.tx_len += data.len;
            return data.len;
        }
    };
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

    /// Aligned with M33 `hasCriticalFault` (bits 0..3, 5..9, 13..14, 16..17).
    pub const fatal_mask: u32 = 0x0003_63EF;

    pub fn hasFatal(flags: u32) bool {
        return (flags & fatal_mask) != 0;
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

pub const ScheduleDay = extern struct {
    enabled: u8 = 0,
    hour: u8 = 6,
    minute: u8 = 30,
    reserved: u8 = 0,

    pub fn isValid(self: ScheduleDay) bool {
        return self.enabled <= 1 and self.hour <= 23 and self.minute <= 59;
    }
};

comptime {
    std.debug.assert(@sizeOf(ScheduleDay) == 4);
}

pub const StopMode = enum(u8) {
    weight = 0,
    volume = 1,
    time = 2,
    manual = 3,

    pub fn asStr(self: StopMode) []const u8 {
        return switch (self) {
            .weight => "weight",
            .volume => "volume",
            .time => "time",
            .manual => "manual",
        };
    }

    pub fn parse(s: []const u8) ?StopMode {
        if (std.mem.eql(u8, s, "weight") or std.mem.eql(u8, s, "gravimetric")) return .weight;
        if (std.mem.eql(u8, s, "volume") or std.mem.eql(u8, s, "volumetric")) return .volume;
        if (std.mem.eql(u8, s, "time") or std.mem.eql(u8, s, "timed")) return .time;
        if (std.mem.eql(u8, s, "manual")) return .manual;
        return null;
    }
};

pub const ProfileSpec = struct {
    name_buf: [max_profile_name]u8 = @splat(0),
    name_len: u8 = 0,
    is_builtin: bool = true,
    active: bool = true,
    stop_mode: StopMode = .weight,
    brew_temp_c_x100: i32 = 9300,
    peak_pressure_mbar: u32 = 9000,
    end_pressure_mbar: u32 = 9000,
    preinfuse_s: u16 = 5,
    bloom_s: u16 = 0,
    dose_g_x10: u16 = 180,
    target_yield_g_x10: u16 = 360,
    target_volume_ml: u16 = 45,
    target_time_s: u16 = 29,
    flow_limit_ml_s_x100: u16 = 350,
    temp_delta_c_x100: i16 = 0,

    pub fn init(
        name: []const u8,
        brew_temp_c_x100: i32,
        peak_pressure_mbar: u32,
        preinfuse_s: u16,
        target_yield_g_x10: u16,
        target_time_s: u16,
    ) ProfileSpec {
        return initFull(
            name,
            brew_temp_c_x100,
            peak_pressure_mbar,
            peak_pressure_mbar,
            preinfuse_s,
            0,
            target_yield_g_x10,
            target_time_s,
        );
    }

    pub fn initFull(
        name: []const u8,
        brew_temp_c_x100: i32,
        peak_pressure_mbar: u32,
        end_pressure_mbar: u32,
        preinfuse_s: u16,
        bloom_s: u16,
        target_yield_g_x10: u16,
        target_time_s: u16,
    ) ProfileSpec {
        return initExtended(
            name,
            true,
            true,
            .weight,
            brew_temp_c_x100,
            peak_pressure_mbar,
            end_pressure_mbar,
            preinfuse_s,
            bloom_s,
            180,
            target_yield_g_x10,
            45,
            target_time_s,
            350,
            0,
        );
    }

    pub fn initExtended(
        name: []const u8,
        is_builtin: bool,
        active: bool,
        stop_mode: StopMode,
        brew_temp_c_x100: i32,
        peak_pressure_mbar: u32,
        end_pressure_mbar: u32,
        preinfuse_s: u16,
        bloom_s: u16,
        dose_g_x10: u16,
        target_yield_g_x10: u16,
        target_volume_ml: u16,
        target_time_s: u16,
        flow_limit_ml_s_x100: u16,
        temp_delta_c_x100: i16,
    ) ProfileSpec {
        var p: ProfileSpec = .{
            .is_builtin = is_builtin,
            .active = active,
            .stop_mode = stop_mode,
            .brew_temp_c_x100 = brew_temp_c_x100,
            .peak_pressure_mbar = peak_pressure_mbar,
            .end_pressure_mbar = end_pressure_mbar,
            .preinfuse_s = preinfuse_s,
            .bloom_s = bloom_s,
            .dose_g_x10 = dose_g_x10,
            .target_yield_g_x10 = target_yield_g_x10,
            .target_volume_ml = target_volume_ml,
            .target_time_s = target_time_s,
            .flow_limit_ml_s_x100 = flow_limit_ml_s_x100,
            .temp_delta_c_x100 = temp_delta_c_x100,
        };
        const n = @min(name.len, max_profile_name);
        @memcpy(p.name_buf[0..n], name[0..n]);
        p.name_len = @intCast(n);
        return p;
    }

    pub fn nameSlice(self: *const ProfileSpec) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn isValid(self: *const ProfileSpec) bool {
        if (self.name_len == 0 or self.name_len > max_profile_name) return false;
        for (self.nameSlice()) |c| {
            if (c < 0x20 or c >= 0x7f or c == '"' or c == '\\') return false;
        }
        if (self.brew_temp_c_x100 < min_brew_temp_c_x100 or
            self.brew_temp_c_x100 > max_brew_temp_c_x100) return false;
        if (self.peak_pressure_mbar > max_pressure_bar_x1000) return false;
        if (self.end_pressure_mbar > self.peak_pressure_mbar) return false;
        if (self.preinfuse_s > 30 or self.bloom_s > 35) return false;
        if (self.dose_g_x10 < 70 or self.dose_g_x10 > 240) return false;
        if (self.target_yield_g_x10 < 100 or self.target_yield_g_x10 > 1200) return false;
        if (self.target_volume_ml < 15 or self.target_volume_ml > 150) return false;
        if (self.target_time_s < 8 or self.target_time_s > 90) return false;
        if (self.flow_limit_ml_s_x100 < 40 or self.flow_limit_ml_s_x100 > 600) return false;
        if (self.temp_delta_c_x100 < -500 or self.temp_delta_c_x100 > 300) return false;
        return true;
    }
};

pub const ShotRecord = struct {
    profile_id: u8 = 0,
    elapsed_ms: u32 = 0,
    weight_g_x10: u16 = 0,
    peak_pressure_mbar: u32 = 0,
    avg_temp_c_x100: i32 = 9300,
    epoch_utc: i64 = 0,
};

pub const TelemetrySnapshot = struct {
    mode: MachineMode = .standby,
    temp_c_x100: i32 = 2400,
    target_temp_c_x100: i32 = 9300,
    steam_temp_c_x100: i32 = 14800,
    pressure_bar_x1000: u32 = 0,
    flow_ml_s_x100: u32 = 0,
    weight_g_x10: i32 = 0,
    shot_elapsed_ms: u32 = 0,
    active_profile_id: u8 = 0,
    fault_flags: u32 = 0,
    relay_closed: bool = false,
    rtc_epoch_utc: i64 = 1_767_225_600,
};

pub const CommandKind = enum(u8) {
    set_power,
    set_target_temp,
    select_profile,
    set_vacation,
    skip_next_wake,
    start_backflush,
    stop_shot,
    clear_fault,
    update_schedule,
    tare_scale,
    start_descale,
    set_steam_temp,
};

pub const Command = struct {
    kind: CommandKind,
    arg_i32: i32 = 0,
};

pub const EspressoNetState = struct {
    telemetry: TelemetrySnapshot = .{},
    profiles: [profile_count]ProfileSpec = defaultProfiles(),
    schedule: [7]ScheduleDay = defaultSchedule(),
    vacation_mode: bool = false,
    skip_next_wake: bool = false,
    tz_buf: [max_tz_len]u8 = @splat(0),
    tz_len: u8 = 0,

    cmd_queue: [max_cmd_queue]Command = undefined,
    cmd_head: usize = 0,
    cmd_count: usize = 0,

    shots: [max_shot_history]ShotRecord = @splat(.{}),
    shot_head: usize = 0,
    shot_count: usize = 0,

    pub fn init() EspressoNetState {
        var st: EspressoNetState = .{};
        _ = st.setTz("EST5EDT,M3.2.0,M11.1.0");
        return st;
    }

    pub fn tzSlice(self: *const EspressoNetState) []const u8 {
        return self.tz_buf[0..self.tz_len];
    }

    pub fn setTz(self: *EspressoNetState, tz: []const u8) bool {
        if (tz.len == 0 or tz.len > max_tz_len) return false;
        for (tz) |c| {
            if (c < 0x20 or c >= 0x7f or c == '"' or c == '\\') return false;
        }
        @memset(&self.tz_buf, 0);
        @memcpy(self.tz_buf[0..tz.len], tz);
        self.tz_len = @intCast(tz.len);
        return true;
    }

    pub fn pushCommand(self: *EspressoNetState, cmd: Command) bool {
        if (self.cmd_count >= max_cmd_queue) return false;
        const idx = (self.cmd_head + self.cmd_count) % max_cmd_queue;
        self.cmd_queue[idx] = cmd;
        self.cmd_count += 1;
        return true;
    }

    pub fn popCommand(self: *EspressoNetState) ?Command {
        if (self.cmd_count == 0) return null;
        const cmd = self.cmd_queue[self.cmd_head];
        self.cmd_head = (self.cmd_head + 1) % max_cmd_queue;
        self.cmd_count -= 1;
        return cmd;
    }

    pub fn recordShot(self: *EspressoNetState, rec: ShotRecord) void {
        if (self.shot_count < max_shot_history) {
            const idx = (self.shot_head + self.shot_count) % max_shot_history;
            self.shots[idx] = rec;
            self.shot_count += 1;
        } else {
            self.shots[self.shot_head] = rec;
            self.shot_head = (self.shot_head + 1) % max_shot_history;
        }
    }

    pub fn getShot(self: *const EspressoNetState, idx: usize) ?ShotRecord {
        if (idx >= self.shot_count) return null;
        return self.shots[(self.shot_head + idx) % max_shot_history];
    }

    pub fn setProfile(self: *EspressoNetState, index: usize, spec: ProfileSpec) bool {
        if (index >= profile_count or !spec.isValid()) return false;
        var s = spec;
        s.is_builtin = index < builtin_profile_count;
        s.active = true;
        self.profiles[index] = s;
        return true;
    }

    pub fn deleteOrResetProfile(self: *EspressoNetState, index: usize) bool {
        if (index >= profile_count) return false;
        const defs = defaultProfiles();
        self.profiles[index] = defs[index];
        if (index >= builtin_profile_count) {
            self.profiles[index].active = false;
            if (self.telemetry.active_profile_id == index) {
                self.telemetry.active_profile_id = 0;
            }
        }
        return true;
    }

    pub fn setScheduleDay(self: *EspressoNetState, day: usize, entry: ScheduleDay) bool {
        if (day >= 7 or !entry.isValid()) return false;
        self.schedule[day] = entry;
        return true;
    }

    pub fn setTargetTempX100(self: *EspressoNetState, temp_x100: i32) bool {
        if (temp_x100 < min_brew_temp_c_x100 or temp_x100 > max_brew_temp_c_x100) return false;
        if (!self.pushCommand(.{ .kind = .set_target_temp, .arg_i32 = temp_x100 })) return false;
        self.telemetry.target_temp_c_x100 = temp_x100;
        return true;
    }

    pub fn setSteamTempX100(self: *EspressoNetState, temp_x100: i32) bool {
        if (temp_x100 < min_steam_temp_c_x100 or temp_x100 > max_steam_temp_c_x100) return false;
        if (!self.pushCommand(.{ .kind = .set_steam_temp, .arg_i32 = temp_x100 })) return false;
        self.telemetry.steam_temp_c_x100 = temp_x100;
        return true;
    }

    /// Always allows powering OFF (`on == false`) even during fatal faults!
    pub fn trySetPower(self: *EspressoNetState, on: bool) bool {
        if (on and FaultFlags.hasFatal(self.telemetry.fault_flags)) return false;
        if (!self.pushCommand(.{ .kind = .set_power, .arg_i32 = if (on) 1 else 0 })) return false;
        self.telemetry.mode = if (on) .preheat else .standby;
        return true;
    }

    pub fn setPower(self: *EspressoNetState, on: bool) void {
        _ = self.trySetPower(on);
    }
};

/// Canonical 8 Traditional + Modern presets + 4 custom slots (aligned with UI & M33).
pub fn defaultProfiles() [profile_count]ProfileSpec {
    return .{
        ProfileSpec.initExtended("9-Bar Doppio", true, true, .weight, 9300, 9000, 9000, 5, 0, 180, 360, 42, 29, 350, 0),
        ProfileSpec.initExtended("Blooming", true, true, .weight, 9350, 7800, 4500, 5, 20, 180, 420, 50, 45, 220, 0),
        ProfileSpec.initExtended("Lever / Londinium", true, true, .weight, 9300, 9000, 5000, 8, 0, 180, 380, 45, 35, 300, -150),
        ProfileSpec.initExtended("Turbo", true, true, .weight, 9150, 6000, 4500, 3, 0, 180, 480, 56, 18, 550, 0),
        ProfileSpec.initExtended("Solo (Single)", true, true, .weight, 9300, 9000, 7000, 4, 0, 90, 200, 26, 25, 250, 0),
        ProfileSpec.initExtended("Ristretto", true, true, .weight, 9200, 9000, 9000, 6, 0, 180, 240, 30, 27, 220, 0),
        ProfileSpec.initExtended("Lungo", true, true, .weight, 9150, 8500, 6000, 4, 0, 180, 540, 62, 36, 380, -150),
        ProfileSpec.initExtended("Slayer Style", true, true, .weight, 9300, 9000, 5500, 18, 0, 180, 400, 48, 44, 150, 0),
        ProfileSpec.initExtended("Custom 1", false, false, .weight, 9350, 7800, 4500, 5, 20, 180, 420, 50, 45, 220, 0),
        ProfileSpec.initExtended("Custom 2", false, false, .weight, 9350, 7800, 4500, 5, 20, 180, 420, 50, 45, 220, 0),
        ProfileSpec.initExtended("Custom 3", false, false, .weight, 9350, 7800, 4500, 5, 20, 180, 420, 50, 45, 220, 0),
        ProfileSpec.initExtended("Custom 4", false, false, .weight, 9350, 7800, 4500, 5, 20, 180, 420, 50, 45, 220, 0),
    };
}

pub fn defaultSchedule() [7]ScheduleDay {
    return .{
        .{ .enabled = 0, .hour = 7, .minute = 30 },
        .{ .enabled = 1, .hour = 6, .minute = 30 },
        .{ .enabled = 1, .hour = 6, .minute = 30 },
        .{ .enabled = 1, .hour = 6, .minute = 30 },
        .{ .enabled = 1, .hour = 6, .minute = 30 },
        .{ .enabled = 1, .hour = 6, .minute = 30 },
        .{ .enabled = 0, .hour = 7, .minute = 30 },
    };
}

test "EspressoNetState validates canonical profiles, allows power-off during fault, and records shot history" {
    var st = EspressoNetState.init();
    try std.testing.expectEqualStrings("EST5EDT,M3.2.0,M11.1.0", st.tzSlice());
    try std.testing.expectEqual(@as(i32, 9350), st.profiles[1].brew_temp_c_x100);
    try std.testing.expectEqual(@as(u16, 20), st.profiles[1].bloom_s);
    try std.testing.expectEqual(@as(u32, 5000), st.profiles[2].end_pressure_mbar);
    try std.testing.expectEqual(@as(i32, 9150), st.profiles[3].brew_temp_c_x100);
    try std.testing.expectEqual(StopMode.weight, st.profiles[0].stop_mode);
    try std.testing.expect(!st.profiles[8].active);

    try std.testing.expect(!st.setTargetTempX100(7000));
    try std.testing.expect(!st.setTargetTempX100(10500));
    try std.testing.expect(st.setTargetTempX100(9350));
    st.setPower(true);
    try std.testing.expectEqual(MachineMode.preheat, st.telemetry.mode);

    // Fatal fault blocks power ON, but MUST still allow power OFF (standby)!
    st.telemetry.fault_flags = FaultFlags.dry_fire_dt_dt;
    try std.testing.expect(!st.trySetPower(true));
    try std.testing.expect(st.trySetPower(false));
    try std.testing.expectEqual(MachineMode.standby, st.telemetry.mode);

    // Every fault flag produces a non-"none" code.
    try std.testing.expectEqualStrings("zc_freq_oor", FaultFlags.primaryCode(FaultFlags.zc_freq_oor));
    try std.testing.expectEqualStrings("power_on_brew_latched", FaultFlags.primaryCode(FaultFlags.power_on_brew_latched));
    try std.testing.expectEqualStrings("power_on_steam_latched", FaultFlags.primaryCode(FaultFlags.power_on_steam_latched));
    try std.testing.expectEqualStrings("empty_tank", FaultFlags.primaryCode(FaultFlags.empty_tank));

    // Shot history ring buffer wraps cleanly at max_shot_history.
    var i: usize = 0;
    while (i < 24) : (i += 1) {
        st.recordShot(.{ .profile_id = 1, .elapsed_ms = @intCast(25_000 + i * 100), .weight_g_x10 = 420 });
    }
    try std.testing.expectEqual(max_shot_history, st.shot_count);
    try std.testing.expectEqual(@as(u32, 25_400), st.getShot(0).?.elapsed_ms);
}

test "MemoryPipe round-trips bytes with zero heap allocation" {
    var pipe: MemoryPipe(64) = .{};
    try pipe.feedRx("hello");
    const tr = pipe.transport();
    var buf: [16]u8 = undefined;
    const n = try tr.read(&buf);
    try std.testing.expectEqualStrings("hello", buf[0..n]);
    try tr.writeAll("world");
    try std.testing.expectEqualStrings("world", pipe.writtenTx());
}
