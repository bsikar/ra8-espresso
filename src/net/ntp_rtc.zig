//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding SNTPv4 (RFC 4330) packet encoder/decoder + POSIX
//! timezone/DST engine (supporting quoted `<+0530>`/`<+08>` names, `/24` & `/26`
//! extended transition hours, and Southern Hemisphere DST wrap) + CRC32-protected
//! `MramRtcSyncRecord` for RA8D2 M33 `VBATT` RTC MRAM sync.

const std = @import("std");
const state = @import("state.zig");

pub const sntp_packet_len: usize = 48;
pub const ntp_version: u8 = 4;
pub const mode_client: u8 = 3;
pub const mode_server: u8 = 4;
pub const ntp_unix_epoch_delta_s: i64 = 2_208_988_800;

pub const min_plausible_epoch_utc: i64 = 1_735_689_600;
pub const max_plausible_epoch_utc: i64 = 4_102_444_800;
pub const max_acceptable_rtt_ms: i64 = 2_000;
pub const mram_record_magic: u32 = 0x4552_5443; // "ERTC"
pub const mram_record_version: u16 = 1;

pub const TzError = error{
    InvalidTz,
};

pub const SyncError = error{
    BufferTooSmall,
    InvalidPacket,
    InvalidStratum,
    ExcessiveDelay,
    ImplausibleTime,
    ProtocolError,
};

pub const NtpTimestamp = struct {
    seconds: u32 = 0,
    fraction: u32 = 0,

    pub fn fromUnixMs(unix_ms: i64) NtpTimestamp {
        const sec_i64 = @divFloor(unix_ms, 1000) + ntp_unix_epoch_delta_s;
        const ms_rem: u64 = @intCast(@mod(unix_ms, 1000));
        const frac: u32 = @intCast((ms_rem * (@as(u64, 1) << 32)) / 1000);
        return .{
            .seconds = if (sec_i64 < 0) 0 else @intCast(@min(sec_i64, std.math.maxInt(u32))),
            .fraction = frac,
        };
    }

    pub fn toUnixMs(self: NtpTimestamp) i64 {
        const unix_s: i64 = @as(i64, self.seconds) - ntp_unix_epoch_delta_s;
        const ms: i64 = @intCast((@as(u64, self.fraction) * 1000) >> 32);
        return unix_s * 1000 + ms;
    }

    pub fn encode(self: NtpTimestamp, out: *[8]u8) void {
        std.mem.writeInt(u32, out[0..4], self.seconds, .big);
        std.mem.writeInt(u32, out[4..8], self.fraction, .big);
    }

    pub fn decode(in: *const [8]u8) NtpTimestamp {
        return .{
            .seconds = std.mem.readInt(u32, in[0..4], .big),
            .fraction = std.mem.readInt(u32, in[4..8], .big),
        };
    }
};

pub const SntpPacket = struct {
    leap_indicator: u2 = 0,
    version: u3 = ntp_version,
    mode: u3 = mode_client,
    stratum: u8 = 0,
    poll: i8 = 6,
    precision: i8 = -20,
    root_delay: u32 = 0,
    root_dispersion: u32 = 0,
    ref_id: [4]u8 = .{ 0, 0, 0, 0 },
    ref_ts: NtpTimestamp = .{},
    orig_ts: NtpTimestamp = .{},
    rx_ts: NtpTimestamp = .{},
    tx_ts: NtpTimestamp = .{},

    pub fn encode(self: SntpPacket, out: []u8) SyncError!usize {
        if (out.len < sntp_packet_len) return error.BufferTooSmall;
        @memset(out[0..sntp_packet_len], 0);
        out[0] = (@as(u8, self.leap_indicator) << 6) |
            (@as(u8, self.version) << 3) |
            @as(u8, self.mode);
        out[1] = self.stratum;
        out[2] = @bitCast(self.poll);
        out[3] = @bitCast(self.precision);
        std.mem.writeInt(u32, out[4..8], self.root_delay, .big);
        std.mem.writeInt(u32, out[8..12], self.root_dispersion, .big);
        @memcpy(out[12..16], &self.ref_id);
        self.ref_ts.encode(out[16..24]);
        self.orig_ts.encode(out[24..32]);
        self.rx_ts.encode(out[32..40]);
        self.tx_ts.encode(out[40..48]);
        return sntp_packet_len;
    }

    pub fn parse(raw: []const u8) SyncError!SntpPacket {
        if (raw.len < sntp_packet_len) return error.InvalidPacket;
        const b0 = raw[0];
        return .{
            .leap_indicator = @truncate(b0 >> 6),
            .version = @truncate((b0 >> 3) & 0x07),
            .mode = @truncate(b0 & 0x07),
            .stratum = raw[1],
            .poll = @bitCast(raw[2]),
            .precision = @bitCast(raw[3]),
            .root_delay = std.mem.readInt(u32, raw[4..8], .big),
            .root_dispersion = std.mem.readInt(u32, raw[8..12], .big),
            .ref_id = raw[12..16].*,
            .ref_ts = NtpTimestamp.decode(raw[16..24]),
            .orig_ts = NtpTimestamp.decode(raw[24..32]),
            .rx_ts = NtpTimestamp.decode(raw[32..40]),
            .tx_ts = NtpTimestamp.decode(raw[40..48]),
        };
    }
};

pub const SntpSample = struct {
    offset_ms: i64,
    delay_ms: i64,
    stratum: u8,
};

pub const SntpClient = struct {
    last_tx_ts: NtpTimestamp = .{},
    last_tx_local_ms: i64 = 0,
    clock_offset_ms: i64 = 0,
    has_pending: bool = false,

    pub fn buildRequest(self: *SntpClient, out: []u8, local_unix_ms: i64) SyncError!usize {
        const ts = NtpTimestamp.fromUnixMs(local_unix_ms);
        self.last_tx_ts = ts;
        self.last_tx_local_ms = local_unix_ms;
        self.has_pending = true;
        const pkt: SntpPacket = .{
            .leap_indicator = 0,
            .version = ntp_version,
            .mode = mode_client,
            .tx_ts = ts,
        };
        return pkt.encode(out);
    }

    pub fn handleResponse(self: *SntpClient, raw: []const u8, rx_local_unix_ms: i64) SyncError!SntpSample {
        if (!self.has_pending) return error.ProtocolError;
        const pkt = try SntpPacket.parse(raw);
        if (pkt.mode != mode_server) return error.ProtocolError;
        if (pkt.leap_indicator == 3 or pkt.stratum == 0 or pkt.stratum >= 16) return error.InvalidStratum;
        if (pkt.orig_ts.seconds != self.last_tx_ts.seconds or
            pkt.orig_ts.fraction != self.last_tx_ts.fraction)
        {
            return error.ProtocolError;
        }
        const t1 = self.last_tx_local_ms;
        const t2 = pkt.rx_ts.toUnixMs();
        const t3 = pkt.tx_ts.toUnixMs();
        const t4 = rx_local_unix_ms;

        const delay_ms = (t4 - t1) - (t3 - t2);
        const offset_ms = @divTrunc((t2 - t1) + (t3 - t4), 2);
        self.clock_offset_ms = offset_ms;
        self.has_pending = false;
        return .{
            .offset_ms = offset_ms,
            .delay_ms = delay_ms,
            .stratum = pkt.stratum,
        };
    }

    pub fn correctedUnixMs(self: *const SntpClient, local_unix_ms: i64) i64 {
        return local_unix_ms + self.clock_offset_ms;
    }
};

pub const DstRule = struct {
    month: u8, // 1..12
    week: u8, // 1..5 (5 = last occurrence in month)
    weekday: u8, // 0=Sun..6=Sat
    transition_hour: i16 = 2, // POSIX allows -167..+167 (e.g. /24, /26)
    transition_min: u8 = 0,
};

/// Parsed POSIX TZ rule supporting standard & quoted names (`<+0530>-5:30`, `<+08>-8`),
/// extended transition hours (`/24`, `/26`), and Southern Hemisphere DST wrap.
pub const PosixTz = struct {
    std_offset_min: i16 = 0,
    dst_offset_min: i16 = 0,
    has_dst: bool = false,
    dst_start: DstRule = .{ .month = 3, .week = 2, .weekday = 0, .transition_hour = 2 },
    dst_end: DstRule = .{ .month = 11, .week = 1, .weekday = 0, .transition_hour = 2 },

    pub fn parse(spec: []const u8) TzError!PosixTz {
        if (spec.len < 3) return error.InvalidTz;
        var pos: usize = 0;

        try parseTzName(spec, &pos);

        const std_posix_min = try parsePosixOffset(spec, &pos);
        var out: PosixTz = .{
            .std_offset_min = -std_posix_min,
            .dst_offset_min = -std_posix_min,
            .has_dst = false,
        };
        if (pos == spec.len) return out;

        try parseTzName(spec, &pos);
        out.has_dst = true;

        if (pos < spec.len and spec[pos] != ',') {
            const dst_posix_min = try parsePosixOffset(spec, &pos);
            out.dst_offset_min = -dst_posix_min;
        } else {
            out.dst_offset_min = out.std_offset_min + 60;
        }

        if (pos == spec.len) return out;
        if (spec[pos] != ',') return error.InvalidTz;
        pos += 1;

        out.dst_start = try parseMRule(spec, &pos);
        if (pos >= spec.len or spec[pos] != ',') return error.InvalidTz;
        pos += 1;
        out.dst_end = try parseMRule(spec, &pos);
        if (pos != spec.len) return error.InvalidTz;
        return out;
    }

    pub fn offsetMinutesAtUtc(self: PosixTz, epoch_utc: i64) i16 {
        if (!self.has_dst) return self.std_offset_min;
        const dt = epochToDateTime(epoch_utc);
        const start_utc = ruleToUtcEpoch(dt.year, self.dst_start, self.std_offset_min);
        const end_utc = ruleToUtcEpoch(dt.year, self.dst_end, self.dst_offset_min);

        if (start_utc < end_utc) {
            // Northern Hemisphere (e.g. Mar..Nov)
            const in_dst = epoch_utc >= start_utc and epoch_utc < end_utc;
            return if (in_dst) self.dst_offset_min else self.std_offset_min;
        } else {
            // Southern Hemisphere wrap (e.g. Oct..Apr): DST spans across Jan 1!
            const prev_start = ruleToUtcEpoch(dt.year - 1, self.dst_start, self.std_offset_min);
            const next_end = ruleToUtcEpoch(dt.year + 1, self.dst_end, self.dst_offset_min);
            const in_early_year_dst = epoch_utc >= prev_start and epoch_utc < end_utc;
            const in_late_year_dst = epoch_utc >= start_utc and epoch_utc < next_end;
            return if (in_early_year_dst or in_late_year_dst) self.dst_offset_min else self.std_offset_min;
        }
    }

    pub fn utcToLocal(self: PosixTz, epoch_utc: i64) DateTime {
        const off_min = self.offsetMinutesAtUtc(epoch_utc);
        return epochToDateTime(epoch_utc + @as(i64, off_min) * 60);
    }
};

pub const DateTime = struct {
    year: u16,
    month: u8,
    day: u8,
    weekday: u8,
    hour: u8,
    minute: u8,
    second: u8,
};

pub fn isLeapYear(year: u16) bool {
    return (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
}

pub fn daysInMonth(year: u16, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => 30,
    };
}

pub fn epochToDateTime(epoch: i64) DateTime {
    const days = @divFloor(epoch, 86_400);
    const rem = @mod(epoch, 86_400);
    const z = days + 719_468;
    const era = @divFloor(if (z >= 0) z else z - 146_096, 146_097);
    const doe: u32 = @intCast(z - era * 146_097);
    const yoe: u32 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y: i64 = @as(i64, yoe) + era * 400;
    const doy: u32 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u32 = (5 * doy + 2) / 153;
    const d: u8 = @intCast(doy - (153 * mp + 2) / 5 + 1);
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    const year: u16 = @intCast(y + @as(i64, @intFromBool(m <= 2)));
    const wday: u8 = @intCast(@mod(days + 4, 7));
    return .{
        .year = year,
        .month = m,
        .day = d,
        .weekday = wday,
        .hour = @intCast(@divTrunc(rem, 3600)),
        .minute = @intCast(@divTrunc(@mod(rem, 3600), 60)),
        .second = @intCast(@mod(rem, 60)),
    };
}

pub fn dateTimeToEpoch(dt: DateTime) i64 {
    const y: i64 = @as(i64, dt.year) - @as(i64, @intFromBool(dt.month <= 2));
    const era = @divFloor(if (y >= 0) y else y - 399, 400);
    const yoe: i64 = y - era * 400;
    const m_adj: i64 = if (dt.month > 2) @as(i64, dt.month) - 3 else @as(i64, dt.month) + 9;
    const doy: i64 = @divTrunc(153 * m_adj + 2, 5) + dt.day - 1;
    const doe: i64 = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    const days = era * 146_097 + doe - 719_468;
    return days * 86_400 + @as(i64, dt.hour) * 3600 + @as(i64, dt.minute) * 60 + dt.second;
}

pub fn computeNextWakeUtc(
    now_utc: i64,
    schedule: *const [7]state.ScheduleDay,
    vacation_mode: bool,
    skip_next_wake: bool,
    tz: PosixTz,
) ?i64 {
    if (vacation_mode) return null;
    var any_enabled = false;
    for (schedule) |d| {
        if (d.enabled != 0) any_enabled = true;
    }
    if (!any_enabled) return null;

    var skipped = !skip_next_wake;
    const local_now = tz.utcToLocal(now_utc);
    const today_noon_utc = dateTimeToEpoch(.{
        .year = local_now.year,
        .month = local_now.month,
        .day = local_now.day,
        .weekday = local_now.weekday,
        .hour = 12,
        .minute = 0,
        .second = 0,
    });

    var day_off: i64 = 0;
    while (day_off <= 14) : (day_off += 1) {
        const probe = epochToDateTime(today_noon_utc + day_off * 86_400);
        const cfg = schedule[probe.weekday];
        if (cfg.enabled == 0 or !cfg.isValid()) continue;

        const wall_epoch = dateTimeToEpoch(.{
            .year = probe.year,
            .month = probe.month,
            .day = probe.day,
            .weekday = probe.weekday,
            .hour = cfg.hour,
            .minute = cfg.minute,
            .second = 0,
        });
        const off1 = tz.offsetMinutesAtUtc(wall_epoch - @as(i64, tz.std_offset_min) * 60);
        const cand_utc = wall_epoch - @as(i64, off1) * 60;
        if (cand_utc <= now_utc) continue;

        if (!skipped) {
            skipped = true;
            continue;
        }
        return cand_utc;
    }
    return null;
}

pub const MramRtcSyncRecord = extern struct {
    magic: u32 = mram_record_magic,
    version: u16 = mram_record_version,
    tz_len: u8 = 0,
    flags: u8 = 0,
    last_sync_utc: i64 = 0,
    next_wake_utc: i64 = 0,
    std_offset_min: i16 = 0,
    dst_offset_min: i16 = 0,
    schedule: [7]state.ScheduleDay = @splat(.{}),
    tz_spec: [state.max_tz_len]u8 = @splat(0),
    reserved_pad: u32 = 0,
    crc32: u32 = 0,

    comptime {
        std.debug.assert(@offsetOf(MramRtcSyncRecord, "crc32") + @sizeOf(u32) == @sizeOf(MramRtcSyncRecord));
    }

    pub fn pack(st: *const state.EspressoNetState, tz: PosixTz, now_utc: i64) MramRtcSyncRecord {
        var rec: MramRtcSyncRecord = .{
            .tz_len = st.tz_len,
            .flags = (@as(u8, @intFromBool(st.vacation_mode))) |
                (@as(u8, @intFromBool(st.skip_next_wake)) << 1),
            .last_sync_utc = now_utc,
            .next_wake_utc = computeNextWakeUtc(
                now_utc,
                &st.schedule,
                st.vacation_mode,
                st.skip_next_wake,
                tz,
            ) orelse 0,
            .std_offset_min = tz.std_offset_min,
            .dst_offset_min = tz.dst_offset_min,
            .schedule = st.schedule,
            .tz_spec = st.tz_buf,
        };
        rec.crc32 = rec.computeCrc32();
        return rec;
    }

    pub fn computeCrc32(self: *const MramRtcSyncRecord) u32 {
        const bytes = std.mem.asBytes(self);
        return std.hash.Crc32.hash(bytes[0..@offsetOf(MramRtcSyncRecord, "crc32")]);
    }

    pub fn isValid(self: *const MramRtcSyncRecord) bool {
        if (self.magic != mram_record_magic or self.version != mram_record_version) return false;
        if (self.tz_len == 0 or self.tz_len > state.max_tz_len) return false;
        return self.crc32 == self.computeCrc32();
    }
};

pub const NtpRtcSync = struct {
    client: SntpClient = .{},
    tz: PosixTz = .{},
    last_sync_utc: i64 = 0,
    sync_count: u32 = 0,
    rejected_count: u32 = 0,

    pub fn init(tz_spec: []const u8) TzError!NtpRtcSync {
        return .{ .tz = try PosixTz.parse(tz_spec) };
    }

    pub fn buildRequest(self: *NtpRtcSync, out: []u8, local_unix_ms: i64) SyncError!usize {
        return self.client.buildRequest(out, local_unix_ms);
    }

    pub fn applyResponse(
        self: *NtpRtcSync,
        packet_bytes: []const u8,
        rx_local_unix_ms: i64,
        st: *state.EspressoNetState,
    ) SyncError!MramRtcSyncRecord {
        const sample = self.client.handleResponse(packet_bytes, rx_local_unix_ms) catch |err| {
            self.rejected_count +%= 1;
            return err;
        };
        if (sample.stratum == 0 or sample.stratum >= 16) {
            self.rejected_count +%= 1;
            return error.InvalidStratum;
        }
        if (sample.delay_ms < 0 or sample.delay_ms > max_acceptable_rtt_ms) {
            self.rejected_count +%= 1;
            return error.ExcessiveDelay;
        }
        const corrected_s = @divFloor(self.client.correctedUnixMs(rx_local_unix_ms), 1000);
        if (corrected_s < min_plausible_epoch_utc or corrected_s > max_plausible_epoch_utc) {
            self.rejected_count +%= 1;
            return error.ImplausibleTime;
        }
        self.last_sync_utc = corrected_s;
        self.sync_count +%= 1;
        st.telemetry.rtc_epoch_utc = corrected_s;
        return MramRtcSyncRecord.pack(st, self.tz, corrected_s);
    }
};

fn parseTzName(spec: []const u8, pos: *usize) TzError!void {
    if (pos.* >= spec.len) return error.InvalidTz;
    if (spec[pos.*] == '<') {
        pos.* += 1;
        const start = pos.*;
        while (pos.* < spec.len and spec[pos.*] != '>') : (pos.* += 1) {
            const c = spec[pos.*];
            if (!(std.ascii.isAlphanumeric(c) or c == '+' or c == '-')) return error.InvalidTz;
        }
        if (pos.* >= spec.len or spec[pos.*] != '>' or (pos.* - start) < 3) return error.InvalidTz;
        pos.* += 1;
    } else {
        const start = pos.*;
        while (pos.* < spec.len and std.ascii.isAlphabetic(spec[pos.*])) : (pos.* += 1) {}
        if (pos.* - start < 3) return error.InvalidTz;
    }
}

fn parsePosixOffset(spec: []const u8, pos: *usize) TzError!i16 {
    var sign: i16 = 1;
    if (pos.* < spec.len and (spec[pos.*] == '+' or spec[pos.*] == '-')) {
        if (spec[pos.*] == '-') sign = -1;
        pos.* += 1;
    }
    const hours = try parseSmallUint(spec, pos, 24);
    var mins: u16 = 0;
    if (pos.* < spec.len and spec[pos.*] == ':') {
        pos.* += 1;
        mins = try parseSmallUint(spec, pos, 59);
    }
    const total: i16 = @intCast(hours * 60 + mins);
    return sign * total;
}

fn parseMRule(spec: []const u8, pos: *usize) TzError!DstRule {
    if (pos.* >= spec.len or spec[pos.*] != 'M') return error.InvalidTz;
    pos.* += 1;
    const month = try parseSmallUint(spec, pos, 12);
    if (month < 1 or pos.* >= spec.len or spec[pos.*] != '.') return error.InvalidTz;
    pos.* += 1;
    const week = try parseSmallUint(spec, pos, 5);
    if (week < 1 or pos.* >= spec.len or spec[pos.*] != '.') return error.InvalidTz;
    pos.* += 1;
    const dow = try parseSmallUint(spec, pos, 6);

    var hour: i16 = 2;
    var min: u16 = 0;
    if (pos.* < spec.len and spec[pos.*] == '/') {
        pos.* += 1;
        var hsign: i16 = 1;
        if (pos.* < spec.len and (spec[pos.*] == '-' or spec[pos.*] == '+')) {
            if (spec[pos.*] == '-') hsign = -1;
            pos.* += 1;
        }
        const hmag = try parseSmallUint(spec, pos, 167);
        hour = hsign * @as(i16, @intCast(hmag));
        if (pos.* < spec.len and spec[pos.*] == ':') {
            pos.* += 1;
            min = try parseSmallUint(spec, pos, 59);
        }
    }
    return .{
        .month = @intCast(month),
        .week = @intCast(week),
        .weekday = @intCast(dow),
        .transition_hour = hour,
        .transition_min = @intCast(min),
    };
}

fn parseSmallUint(spec: []const u8, pos: *usize, max_val: u16) TzError!u16 {
    const start = pos.*;
    var val: u16 = 0;
    while (pos.* < spec.len and std.ascii.isDigit(spec[pos.*])) : (pos.* += 1) {
        val = val * 10 + (spec[pos.*] - '0');
        if (val > max_val) return error.InvalidTz;
    }
    if (pos.* == start) return error.InvalidTz;
    return val;
}

fn ruleToUtcEpoch(year: u16, rule: DstRule, pre_offset_min: i16) i64 {
    const first_epoch = dateTimeToEpoch(.{
        .year = year,
        .month = rule.month,
        .day = 1,
        .weekday = 0,
        .hour = 0,
        .minute = 0,
        .second = 0,
    });
    const first_dow = epochToDateTime(first_epoch).weekday;
    const delta_dow: u8 = (rule.weekday + 7 - first_dow) % 7;
    var day: u8 = 1 + delta_dow + (rule.week - 1) * 7;
    const max_day = daysInMonth(year, rule.month);
    if (day > max_day) {
        day -= 7;
    }
    const day_midnight = dateTimeToEpoch(.{
        .year = year,
        .month = rule.month,
        .day = day,
        .weekday = rule.weekday,
        .hour = 0,
        .minute = 0,
        .second = 0,
    });
    const local_wall = day_midnight + @as(i64, rule.transition_hour) * 3600 + @as(i64, rule.transition_min) * 60;
    return local_wall - @as(i64, pre_offset_min) * 60;
}

test "PosixTz parses US Eastern, quoted <+0530>/<+08>, /24 /26 hours, and Southern Hemisphere DST wrap" {
    const us = try PosixTz.parse("EST5EDT,M3.2.0,M11.1.0");
    try std.testing.expectEqual(@as(i16, -300), us.std_offset_min);
    try std.testing.expectEqual(@as(i16, -240), us.dst_offset_min);

    // Quoted POSIX TZ names (India +05:30, Singapore +08:00)
    const ist = try PosixTz.parse("<+0530>-5:30");
    try std.testing.expectEqual(@as(i16, 330), ist.std_offset_min);
    try std.testing.expect(!ist.has_dst);

    const sgt = try PosixTz.parse("<+08>-8");
    try std.testing.expectEqual(@as(i16, 480), sgt.std_offset_min);

    // Extended transition hours (/24, /26) e.g. Israel/Chile/Greenland
    const ext = try PosixTz.parse("IST-2IDT,M3.4.4/26,M10.5.0/24");
    try std.testing.expectEqual(@as(i16, 26), ext.dst_start.transition_hour);
    try std.testing.expectEqual(@as(i16, 24), ext.dst_end.transition_hour);

    // Southern Hemisphere DST wrap (Sydney AEST-10AEDT,M10.1.0,M4.1.0/3):
    // January 15 is IN DST (+660 min); July 15 is Standard (+600 min).
    const syd = try PosixTz.parse("AEST-10AEDT,M10.1.0,M4.1.0/3");
    const jan15 = dateTimeToEpoch(.{ .year = 2026, .month = 1, .day = 15, .weekday = 4, .hour = 12, .minute = 0, .second = 0 });
    const jul15 = dateTimeToEpoch(.{ .year = 2026, .month = 7, .day = 15, .weekday = 3, .hour = 12, .minute = 0, .second = 0 });
    const dec15 = dateTimeToEpoch(.{ .year = 2026, .month = 12, .day = 15, .weekday = 2, .hour = 12, .minute = 0, .second = 0 });
    try std.testing.expectEqual(@as(i16, 660), syd.offsetMinutesAtUtc(jan15));
    try std.testing.expectEqual(@as(i16, 600), syd.offsetMinutesAtUtc(jul15));
    try std.testing.expectEqual(@as(i16, 660), syd.offsetMinutesAtUtc(dec15));
}

test "SNTPv4 round-trip updates state RTC and packs valid CRC32 MramRtcSyncRecord" {
    var st = state.EspressoNetState.init();
    var sync = try NtpRtcSync.init("EST5EDT,M3.2.0,M11.1.0");

    const t1_ms: i64 = 1_781_514_000_000;
    var req_buf: [sntp_packet_len]u8 = undefined;
    const req_len = try sync.buildRequest(&req_buf, t1_ms);
    try std.testing.expectEqual(sntp_packet_len, req_len);
    const req_pkt = try SntpPacket.parse(req_buf[0..req_len]);

    const srv_pkt: SntpPacket = .{
        .leap_indicator = 0,
        .version = ntp_version,
        .mode = mode_server,
        .stratum = 2,
        .orig_ts = req_pkt.tx_ts,
        .rx_ts = NtpTimestamp.fromUnixMs(t1_ms + 510),
        .tx_ts = NtpTimestamp.fromUnixMs(t1_ms + 520),
    };
    var resp_buf: [sntp_packet_len]u8 = undefined;
    _ = try srv_pkt.encode(&resp_buf);

    const rec = try sync.applyResponse(&resp_buf, t1_ms + 40, &st);
    try std.testing.expect(rec.isValid());
    try std.testing.expectEqual(@as(u32, 1), sync.sync_count);
    try std.testing.expect(rec.next_wake_utc > rec.last_sync_utc);
}
