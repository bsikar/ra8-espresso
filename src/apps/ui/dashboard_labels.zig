//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap formatting and label helpers for the 1024x600 espresso dashboard.

const std = @import("std");
const ipc = @import("schedule.zig");
const profiles = @import("profiles.zig");

pub const PidProfile = enum(u8) {
    conservative = 0,
    balanced = 1,
    aggressive = 2,

    pub fn next(self: PidProfile) PidProfile {
        return switch (self) {
            .conservative => .balanced,
            .balanced => .aggressive,
            .aggressive => .conservative,
        };
    }

    pub fn label(self: PidProfile) []const u8 {
        return switch (self) {
            .conservative => "PID: GENTLE",
            .balanced => "PID: BALANCED",
            .aggressive => "PID: FAST",
        };
    }
};

pub const TzPreset = struct {
    label: []const u8,
    posix: []const u8,
};

pub const tz_presets = [_]TzPreset{
    .{ .label = "EST", .posix = "EST5EDT,M3.2.0,M11.1.0" },
    .{ .label = "CST", .posix = "CST6CDT,M3.2.0,M11.1.0" },
    .{ .label = "MST", .posix = "MST7MDT,M3.2.0,M11.1.0" },
    .{ .label = "PST", .posix = "PST8PDT,M3.2.0,M11.1.0" },
    .{ .label = "UTC", .posix = "UTC0" },
    .{ .label = "CET", .posix = "CET-1CEST,M3.5.0,M10.5.0/3" },
};

pub const autosleep_options = [_]u8{ 15, 30, 45, 60, 120, 0 };

pub fn defaultUiTelemetry() ipc.Telemetry {
    return .{
        .temp_c_x100 = 2200,
        .ac_freq_hz_x10 = 600,
        .auto_sleep_remaining_s = 2700,
        .ui_fallback_active = 0,
        .rtc_weekday = 4,
        .rtc_hour = 6,
        .rtc_minute = 30,
    };
}

pub fn formatTemp(use_fahrenheit: bool, buf: *[16]u8, temp_c_x100: i32) []const u8 {
    if (use_fahrenheit) {
        const f_x10: i32 = @divTrunc(temp_c_x100 * 9, 50) + 320;
        return formatTenths(buf, f_x10, "\x7FF");
    }
    return formatTenths(buf, @divTrunc(temp_c_x100, 10), "\x7FC");
}

pub fn formatPressure(use_psi: bool, buf: *[16]u8, pressure_bar_x1000: u32) []const u8 {
    if (use_psi) {
        // 1 bar = 14.5038 psi -> psi_x10 = (mbar * 145) / 10000
        const psi_x10: i32 = @intCast((@as(u64, pressure_bar_x1000) * 145) / 10_000);
        return formatTenths(buf, psi_x10, " psi");
    }
    return formatTenths(buf, @intCast(pressure_bar_x1000 / 100), " bar");
}

pub fn formatProfileSummary(use_fahrenheit: bool, buf: *[56]u8, prof: *const profiles.Profile) []const u8 {
    var tbuf: [16]u8 = undefined;
    var ybuf: [16]u8 = undefined;
    var p0buf: [16]u8 = undefined;
    var p1buf: [16]u8 = undefined;
    const ts = formatTemp(use_fahrenheit, &tbuf, prof.brew_temp_c_x100);
    const ys = formatTenths(&ybuf, prof.target_yield_g_x10, "g");
    const p0 = formatTenths(&p0buf, @intCast(prof.peak_pressure_mbar / 100), "");
    if (prof.id == .slayer) {
        var fbuf: [16]u8 = undefined;
        const fs = formatTenths(&fbuf, @intCast(prof.stages[0].flow_start_ml_s_x100 / 10), "mL/s");
        const p1 = formatTenths(&p1buf, @intCast(prof.end_pressure_mbar / 100), "");
        return std.fmt.bufPrint(buf, "{s} | {s} PI | {s}-{s} bar | {s}", .{ ts, fs, p0, p1, ys }) catch prof.short_desc;
    }
    if (prof.end_pressure_mbar < prof.peak_pressure_mbar) {
        const p1 = formatTenths(&p1buf, @intCast(prof.end_pressure_mbar / 100), "");
        if (prof.bloom_s > 0) {
            return std.fmt.bufPrint(buf, "{s} | {d}s bloom | {s}-{s} bar | {s}", .{ ts, prof.bloom_s, p0, p1, ys }) catch prof.short_desc;
        }
        return std.fmt.bufPrint(buf, "{s} | {s}-{s} bar | {s} / {d}s", .{ ts, p0, p1, ys, prof.target_time_s }) catch prof.short_desc;
    }
    return std.fmt.bufPrint(buf, "{s} | {s} bar | {s} / {d}s", .{ ts, p0, ys, prof.target_time_s }) catch prof.short_desc;
}

pub fn initBuf24(comptime s: []const u8) [24]u8 {
    var b: [24]u8 = @splat(0);
    @memcpy(b[0..s.len], s);
    return b;
}

pub fn defaultWeekSchedule() [7]ipc.ScheduleDay {
    var days: [7]ipc.ScheduleDay = @splat(.{ .enabled = 0, .hour = 6, .minute = 30, .reserved = 0 });
    var i: usize = 1;
    while (i <= 5) : (i += 1) {
        days[i].enabled = 1;
    }
    return days;
}

pub fn formatClock(buf: *[16]u8, hour: u8, minute: u8, use_12h: bool) []const u8 {
    const h24: u8 = @min(hour, 23);
    const m: u8 = @min(minute, 59);
    if (!use_12h) {
        buf[0] = '0' + (h24 / 10);
        buf[1] = '0' + (h24 % 10);
        buf[2] = ':';
        buf[3] = '0' + (m / 10);
        buf[4] = '0' + (m % 10);
        return buf[0..5];
    }
    const pm = h24 >= 12;
    const h12: u8 = if (h24 % 12 == 0) 12 else h24 % 12;
    buf[0] = '0' + (h12 / 10);
    buf[1] = '0' + (h12 % 10);
    buf[2] = ':';
    buf[3] = '0' + (m / 10);
    buf[4] = '0' + (m % 10);
    buf[5] = ' ';
    buf[6] = if (pm) 'P' else 'A';
    buf[7] = 'M';
    return buf[0..8];
}

pub fn formatShotTimer(buf: *[16]u8, elapsed_ms: u32) []const u8 {
    const total_ds = elapsed_ms / 100;
    const secs = @min(@as(u32, 99), total_ds / 10);
    const ds = total_ds % 10;
    buf[0] = '0' + @as(u8, @intCast(secs / 10));
    buf[1] = '0' + @as(u8, @intCast(secs % 10));
    buf[2] = '.';
    buf[3] = '0' + @as(u8, @intCast(ds));
    buf[4] = 's';
    return buf[0..5];
}

pub fn formatRatio(buf: *[16]u8, ratio_x10: u16) []const u8 {
    buf[0] = '1';
    buf[1] = ':';
    var sub: [16]u8 = undefined;
    const s = formatTenths(&sub, ratio_x10, "");
    const take = @min(s.len, buf.len - 2);
    @memcpy(buf[2 .. 2 + take], s[0..take]);
    return buf[0 .. 2 + take];
}

pub fn formatPlusMore(buf: *[24]u8, extra: u32) []const u8 {
    return std.fmt.bufPrint(buf, "+{d} MORE ALERTS", .{extra}) catch "+MORE";
}

pub fn formatSleepMin(buf: *[16]u8, mins: u32) []const u8 {
    return std.fmt.bufPrint(buf, "Sleep {d}m", .{mins}) catch "Sleep";
}

pub fn formatSleepOpt(buf: *[24]u8, mins: u8) []const u8 {
    return std.fmt.bufPrint(buf, "AUTO-SLEEP: {d} MIN", .{mins}) catch "AUTO-SLEEP";
}

pub fn formatCycle(buf: *[32]u8, cur: u8, tot: u8) []const u8 {
    return std.fmt.bufPrint(buf, "CYCLE {d} OF {d}", .{ @max(@as(u8, 1), cur), tot }) catch "CYCLE";
}

pub fn formatIntSuffix(buf: *[16]u8, val: u16, suffix: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d}{s}", .{ val, suffix }) catch suffix;
}

pub fn formatSignedTenths(buf: *[16]u8, val_x10: i32, suffix: []const u8) []const u8 {
    if (val_x10 >= 0) {
        buf[0] = '+';
        var sub: [16]u8 = undefined;
        const s = formatTenths(&sub, val_x10, suffix);
        const take = @min(s.len, buf.len - 1);
        @memcpy(buf[1 .. 1 + take], s[0..take]);
        return buf[0 .. 1 + take];
    }
    return formatTenths(buf, val_x10, suffix);
}

pub fn formatTenths(buf: *[16]u8, val_x10: i32, suffix: []const u8) []const u8 {
    var pos: usize = 0;
    const mag: u32 = @abs(val_x10);
    if (val_x10 < 0) {
        buf[pos] = '-';
        pos += 1;
    }
    const whole: u32 = mag / 10;
    const frac: u8 = @intCast(mag % 10);
    var tmp: [8]u8 = undefined;
    var n: usize = 0;
    var w = whole;
    if (w == 0) {
        tmp[0] = '0';
        n = 1;
    } else {
        while (w > 0 and n < tmp.len) {
            tmp[n] = @intCast('0' + (w % 10));
            w /= 10;
            n += 1;
        }
    }
    while (n > 0 and pos < buf.len) {
        n -= 1;
        buf[pos] = tmp[n];
        pos += 1;
    }
    if (pos + 2 <= buf.len) {
        buf[pos] = '.';
        buf[pos + 1] = '0' + frac;
        pos += 2;
    }
    const take = @min(suffix.len, buf.len - pos);
    @memcpy(buf[pos .. pos + take], suffix[0..take]);
    return buf[0 .. pos + take];
}
