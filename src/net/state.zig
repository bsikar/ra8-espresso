//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap shared machine/network state model, bounded command queue,
//! profile/schedule validation, and freestanding `StreamTransport` interface
//! for `ra8-espresso` networking (`RA8FW-2086`, aligned with M33 `ESP1` IPC).

const std = @import("std");

pub const profile_count: usize = 4;
pub const max_profile_name: usize = 24;
pub const max_tz_len: usize = 48;
pub const max_cmd_queue: usize = 16;

pub const min_brew_temp_c_x100: i32 = 8500;
pub const max_brew_temp_c_x100: i32 = 9800;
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

/// Minimal freestanding byte-stream transport (backed by ESP32-C6 SPI/TCP
/// socket on RA8D2 or `MemoryPipe` in host/E2E tests).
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

/// Zero-heap bounded bidirectional byte pipe for deterministic host & E2E tests.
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

    pub fn asStr(self: MachineMode) []const u8 {
        return switch (self) {
            .standby => "standby",
            .preheat => "preheat",
            .ready => "ready",
            .brewing => "brewing",
            .steaming => "steaming",
            .backflush => "backflush",
            .fault => "fault",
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

    pub const fatal_mask: u32 = 0x7FFF;

    pub fn hasFatal(flags: u32) bool {
        return (flags & fatal_mask) != 0;
    }

    pub fn primaryCode(flags: u32) []const u8 {
        if ((flags & dry_fire_dt_dt) != 0) return "dry_fire";
        if ((flags & over_temp) != 0) return "over_temp";
        if ((flags & heater_runaway) != 0) return "heater_runaway";
        if ((flags & rtd_open) != 0) return "rtd_open";
        if ((flags & rtd_short) != 0) return "rtd_short";
        if ((flags & rtd_oor) != 0) return "rtd_oor";
        if ((flags & rtd_spi_fail) != 0) return "rtd_spi_fail";
        if ((flags & pressure_fault) != 0) return "pressure_fault";
        if ((flags & zc_missing) != 0) return "zc_missing";
        if ((flags & poeg_tripped) != 0) return "poeg_tripped";
        if ((flags & wdt_missed) != 0) return "wdt_missed";
        if ((flags & shot_timeout) != 0) return "shot_timeout";
        if ((flags & m85_ui_timeout) != 0) return "m85_ui_timeout";
        return "none";
    }
};

/// Matches `ESP1` IPC `ScheduleDay` byte-for-byte.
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

pub const ProfileSpec = struct {
    name_buf: [max_profile_name]u8 = @splat(0),
    name_len: u8 = 0,
    brew_temp_c_x100: i32 = 9300,
    peak_pressure_mbar: u32 = 9000,
    preinfuse_s: u16 = 4,
    target_yield_g_x10: u16 = 360,
    target_time_s: u16 = 28,

    pub fn init(
        name: []const u8,
        brew_temp_c_x100: i32,
        peak_pressure_mbar: u32,
        preinfuse_s: u16,
        target_yield_g_x10: u16,
        target_time_s: u16,
    ) ProfileSpec {
        var p: ProfileSpec = .{
            .brew_temp_c_x100 = brew_temp_c_x100,
            .peak_pressure_mbar = peak_pressure_mbar,
            .preinfuse_s = preinfuse_s,
            .target_yield_g_x10 = target_yield_g_x10,
            .target_time_s = target_time_s,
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
        if (self.preinfuse_s > 30) return false;
        if (self.target_yield_g_x10 < 100 or self.target_yield_g_x10 > 1200) return false;
        if (self.target_time_s < 8 or self.target_time_s > 90) return false;
        return true;
    }
};

pub const TelemetrySnapshot = struct {
    mode: MachineMode = .standby,
    temp_c_x100: i32 = 2400,
    target_temp_c_x100: i32 = 9300,
    pressure_bar_x1000: u32 = 0,
    flow_ml_s_x100: u32 = 0,
    weight_g_x10: i32 = 0,
    shot_elapsed_ms: u32 = 0,
    active_profile_id: u8 = 0,
    fault_flags: u32 = 0,
    rtc_epoch_utc: i64 = 1_767_225_600, // 2026-01-01T00:00:00Z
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

    pub fn setProfile(self: *EspressoNetState, index: usize, spec: ProfileSpec) bool {
        if (index >= profile_count or !spec.isValid()) return false;
        self.profiles[index] = spec;
        return true;
    }

    pub fn setScheduleDay(self: *EspressoNetState, day: usize, entry: ScheduleDay) bool {
        if (day >= 7 or !entry.isValid()) return false;
        self.schedule[day] = entry;
        return true;
    }

    pub fn setTargetTempX100(self: *EspressoNetState, temp_x100: i32) bool {
        if (temp_x100 < min_brew_temp_c_x100 or temp_x100 > max_brew_temp_c_x100) return false;
        self.telemetry.target_temp_c_x100 = temp_x100;
        _ = self.pushCommand(.{ .kind = .set_target_temp, .arg_i32 = temp_x100 });
        return true;
    }

    pub fn setPower(self: *EspressoNetState, on: bool) void {
        if (FaultFlags.hasFatal(self.telemetry.fault_flags)) return;
        self.telemetry.mode = if (on) .preheat else .standby;
        _ = self.pushCommand(.{ .kind = .set_power, .arg_i32 = if (on) 1 else 0 });
    }
};

pub fn defaultProfiles() [profile_count]ProfileSpec {
    return .{
        ProfileSpec.init("9-Bar Flat", 9300, 9000, 4, 360, 28),
        ProfileSpec.init("Blooming", 9300, 9000, 10, 420, 34),
        ProfileSpec.init("Londinium", 9300, 8500, 6, 400, 32),
        ProfileSpec.init("Turbo", 9200, 6000, 2, 480, 16),
    };
}

pub fn defaultSchedule() [7]ScheduleDay {
    return .{
        .{ .enabled = 0, .hour = 7, .minute = 30 }, // Sun
        .{ .enabled = 1, .hour = 6, .minute = 30 }, // Mon
        .{ .enabled = 1, .hour = 6, .minute = 30 }, // Tue
        .{ .enabled = 1, .hour = 6, .minute = 30 }, // Wed
        .{ .enabled = 1, .hour = 6, .minute = 30 }, // Thu
        .{ .enabled = 1, .hour = 6, .minute = 30 }, // Fri
        .{ .enabled = 0, .hour = 7, .minute = 30 }, // Sat
    };
}

test "EspressoNetState validates profiles, temp bounds, and FIFO command queue" {
    var st = EspressoNetState.init();
    try std.testing.expectEqualStrings("EST5EDT,M3.2.0,M11.1.0", st.tzSlice());
    try std.testing.expect(!st.setTargetTempX100(7000));
    try std.testing.expect(!st.setTargetTempX100(10500));
    try std.testing.expect(st.setTargetTempX100(9350));
    st.setPower(true);
    try std.testing.expectEqual(MachineMode.preheat, st.telemetry.mode);

    const c1 = st.popCommand() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(CommandKind.set_target_temp, c1.kind);
    try std.testing.expectEqual(@as(i32, 9350), c1.arg_i32);
    const c2 = st.popCommand() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(CommandKind.set_power, c2.kind);
    try std.testing.expectEqual(@as(i32, 1), c2.arg_i32);
    try std.testing.expectEqual(@as(?Command, null), st.popCommand());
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
