//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap bidirectional bridge connecting `EspressoNetState` (Web/REST/WS/MQTT/SNTP)
//! and `ESP1` shared-SRAM IPC (`0x2218_0000`) between CPU0 M85 and CPU1 M33.

const std = @import("std");
const contract = @import("ipc_contract");
const state = @import("state.zig");
const ntp_rtc = @import("ntp_rtc.zig");

/// Wire-compatible ESP1 command payload emitted toward M33.
pub const IpcCommandPayload = contract.Command;

pub const Esp1Cmd = struct {
    pub const none: u8 = @backingInt(contract.CommandType.none);
    pub const select_profile: u8 = @backingInt(contract.CommandType.select_profile);
    pub const set_mode: u8 = @backingInt(contract.CommandType.set_mode);
    pub const set_targets: u8 = @backingInt(contract.CommandType.set_targets);
    pub const update_schedule: u8 = @backingInt(contract.CommandType.update_schedule);
    pub const sync_rtc: u8 = @backingInt(contract.CommandType.sync_rtc);
    pub const clear_faults: u8 = @backingInt(contract.CommandType.clear_faults);
    pub const start_backflush: u8 = @backingInt(contract.CommandType.start_backflush);
    pub const stop_shot: u8 = @backingInt(contract.CommandType.stop_shot);
    pub const start_descale: u8 = @backingInt(contract.CommandType.start_descale);
    pub const set_schedule_flags: u8 = @backingInt(contract.CommandType.set_schedule_flags);
    pub const load_profile: u8 = @backingInt(contract.CommandType.load_profile);
};

pub const BridgeAction = union(enum) {
    none,
    send_ipc: IpcCommandPayload,
    ble_tare,
};

/// Tracks live shot metrics across M33 telemetry frames to log finished shots into `EspressoNetState`.
pub const TelemetrySyncTracker = struct {
    was_brewing: bool = false,
    shot_profile_id: u8 = 0,
    shot_elapsed_ms: u32 = 0,
    peak_pressure_mbar: u32 = 0,
    temp_sum_x100: i64 = 0,
    temp_samples: u32 = 0,
    last_weight_g_x10: i32 = 0,

    /// Mirror one M33 `ESP1` telemetry snapshot + live scale weight into `EspressoNetState`.
    pub fn syncTelemetry(
        self: *TelemetrySyncTracker,
        net_state: *state.EspressoNetState,
        snap: anytype,
        scale_weight_g_x10: i32,
    ) void {
        const mode = std.enums.fromInt(state.MachineMode, snap.mode) orelse .fault;
        const rtc_epoch = ntp_rtc.dateTimeToEpoch(.{
            .year = if (snap.rtc_year >= 2024) snap.rtc_year else 2026,
            .month = std.math.clamp(snap.rtc_month, 1, 12),
            .day = std.math.clamp(snap.rtc_day, 1, 31),
            .weekday = 0,
            .hour = @min(snap.rtc_hour, 23),
            .minute = @min(snap.rtc_minute, 59),
            .second = @min(snap.rtc_second, 59),
        });

        net_state.telemetry = .{
            .mode = mode,
            .temp_c_x100 = snap.temp_c_x100,
            .target_temp_c_x100 = snap.target_temp_c_x100,
            .steam_temp_c_x100 = net_state.telemetry.steam_temp_c_x100,
            .pressure_bar_x1000 = snap.pressure_bar_x1000,
            .flow_ml_s_x100 = snap.flow_ml_s_x100,
            .weight_g_x10 = scale_weight_g_x10,
            .shot_elapsed_ms = snap.shot_elapsed_ms,
            .active_profile_id = snap.active_profile_id,
            .fault_flags = snap.fault_flags,
            .relay_closed = snap.relay_closed != 0,
            .rtc_epoch_utc = rtc_epoch,
        };
        net_state.vacation_mode = (snap.reserved[1] & contract.TelemetryStatusFlags.vacation_mode) != 0;
        net_state.skip_next_wake = (snap.reserved[1] & contract.TelemetryStatusFlags.skip_next_wake) != 0;

        if (mode == .brewing) {
            if (!self.was_brewing) {
                self.was_brewing = true;
                self.shot_profile_id = snap.active_profile_id;
                self.shot_elapsed_ms = snap.shot_elapsed_ms;
                self.peak_pressure_mbar = snap.pressure_bar_x1000;
                self.temp_sum_x100 = snap.temp_c_x100;
                self.temp_samples = 1;
            } else {
                self.shot_elapsed_ms = @max(self.shot_elapsed_ms, snap.shot_elapsed_ms);
                self.peak_pressure_mbar = @max(self.peak_pressure_mbar, snap.pressure_bar_x1000);
                self.temp_sum_x100 += snap.temp_c_x100;
                self.temp_samples +|= 1;
            }
            self.last_weight_g_x10 = scale_weight_g_x10;
        } else if (self.was_brewing) {
            self.was_brewing = false;
            if (self.shot_elapsed_ms >= 3_000) {
                const avg_temp: i32 = if (self.temp_samples > 0)
                    @intCast(@divTrunc(self.temp_sum_x100, @as(i64, self.temp_samples)))
                else
                    snap.temp_c_x100;
                net_state.recordShot(.{
                    .profile_id = self.shot_profile_id,
                    .elapsed_ms = self.shot_elapsed_ms,
                    .weight_g_x10 = @intCast(std.math.clamp(self.last_weight_g_x10, 0, 65535)),
                    .peak_pressure_mbar = self.peak_pressure_mbar,
                    .avg_temp_c_x100 = avg_temp,
                    .epoch_utc = rtc_epoch,
                });
            }
        }
    }
};

/// Pop one queued command from `EspressoNetState` and translate to an `ESP1` IPC command (or BLE tare).
pub fn drainNextCommand(
    net_state: *state.EspressoNetState,
    cmd_id: u32,
    now_ms: u32,
) BridgeAction {
    const cmd = net_state.popCommand() orelse return .none;
    const hb = if (now_ms == 0) @as(u32, 1) else now_ms;
    var out = IpcCommandPayload{
        .cmd_id = cmd_id,
        .m85_heartbeat_ms = hb,
    };
    switch (cmd.kind) {
        .set_power => {
            out.cmd_type = Esp1Cmd.set_mode;
            out.requested_mode = if (cmd.arg_i32 != 0) @backingInt(state.MachineMode.preheat) else @backingInt(state.MachineMode.standby);
        },
        .set_target_temp => {
            out.cmd_type = Esp1Cmd.set_targets;
            out.target_brew_temp_c_x100 = cmd.arg_i32;
        },
        .set_steam_temp => {
            out.cmd_type = Esp1Cmd.set_targets;
            out.target_steam_temp_c_x100 = cmd.arg_i32;
        },
        .select_profile => {
            out.cmd_type = Esp1Cmd.select_profile;
            out.profile_id = @intCast(std.math.clamp(cmd.arg_i32, 0, 3));
        },
        .set_vacation => {
            net_state.vacation_mode = cmd.arg_i32 != 0;
            out.cmd_type = Esp1Cmd.set_schedule_flags;
            out.requested_mode = (if (net_state.vacation_mode) contract.ScheduleFlags.vacation_mode else 0) |
                (if (net_state.skip_next_wake) contract.ScheduleFlags.skip_next_wake else 0);
        },
        .skip_next_wake => {
            net_state.skip_next_wake = cmd.arg_i32 != 0;
            out.cmd_type = Esp1Cmd.set_schedule_flags;
            out.requested_mode = (if (net_state.vacation_mode) contract.ScheduleFlags.vacation_mode else 0) |
                (if (net_state.skip_next_wake) contract.ScheduleFlags.skip_next_wake else 0);
        },
        .start_backflush => out.cmd_type = Esp1Cmd.start_backflush,
        .stop_shot => out.cmd_type = Esp1Cmd.stop_shot,
        .clear_fault => out.cmd_type = Esp1Cmd.clear_faults,
        .update_schedule => {
            out.cmd_type = Esp1Cmd.update_schedule;
            out.schedule_days = net_state.schedule;
            out.auto_sleep_min = if (cmd.arg_i32 > 0 and cmd.arg_i32 <= 240) @intCast(cmd.arg_i32) else 45;
        },
        .start_descale => out.cmd_type = Esp1Cmd.start_descale,
        .tare_scale => return .ble_tare,
    }
    return .{ .send_ipc = out };
}

pub fn buildRtcSyncCommand(dt: ntp_rtc.DateTime, cmd_id: u32, now_ms: u32) IpcCommandPayload {
    const epoch = ntp_rtc.dateTimeToEpoch(dt);
    const days = @divFloor(epoch, 86_400);
    const weekday: u8 = @intCast(@mod(days + 4, 7)); // 1970-01-01 was Thursday (4)
    return .{
        .cmd_id = cmd_id,
        .m85_heartbeat_ms = if (now_ms == 0) 1 else now_ms,
        .cmd_type = Esp1Cmd.sync_rtc,
        .rtc_year = dt.year,
        .rtc_month = dt.month,
        .rtc_day = dt.day,
        .rtc_weekday = weekday,
        .rtc_hour = dt.hour,
        .rtc_minute = dt.minute,
        .rtc_second = dt.second,
    };
}

pub fn buildStopShotCommand(cmd_id: u32, now_ms: u32) IpcCommandPayload {
    return .{
        .cmd_id = cmd_id,
        .m85_heartbeat_ms = if (now_ms == 0) 1 else now_ms,
        .cmd_type = Esp1Cmd.stop_shot,
    };
}

test "ipc_bridge translates all net commands and syncs M33 telemetry + shot history" {
    var net_st = state.EspressoNetState.init();
    var tracker = TelemetrySyncTracker{};

    const MockTel = struct {
        mode: u8 = 3,
        temp_c_x100: i32 = 9310,
        target_temp_c_x100: i32 = 9300,
        pressure_bar_x1000: u32 = 8950,
        flow_ml_s_x100: u16 = 220,
        shot_elapsed_ms: u32 = 28_000,
        active_profile_id: u8 = 2,
        fault_flags: u32 = 0,
        relay_closed: u8 = 1,
        rtc_year: u16 = 2026,
        rtc_month: u8 = 12,
        rtc_day: u8 = 30,
        rtc_hour: u8 = 7,
        rtc_minute: u8 = 15,
        rtc_second: u8 = 0,
        reserved: [4]u8 = .{ 3, 0, 100, 0 },
    };
    tracker.syncTelemetry(&net_st, MockTel{}, 365);
    try std.testing.expectEqual(state.MachineMode.brewing, net_st.telemetry.mode);
    try std.testing.expectEqual(@as(i32, 365), net_st.telemetry.weight_g_x10);
    // Finish shot -> records into shot history.
    var done_tel = MockTel{};
    done_tel.mode = 2; // ready
    tracker.syncTelemetry(&net_st, done_tel, 365);
    try std.testing.expectEqual(@as(usize, 1), net_st.shot_count);
    try std.testing.expectEqual(@as(u16, 365), net_st.getShot(0).?.weight_g_x10);

    // Command translation round-trip.
    try std.testing.expect(net_st.pushCommand(.{ .kind = .set_target_temp, .arg_i32 = 9400 }));
    try std.testing.expect(net_st.pushCommand(.{ .kind = .tare_scale }));
    try std.testing.expect(net_st.pushCommand(.{ .kind = .update_schedule, .arg_i32 = 30 }));

    switch (drainNextCommand(&net_st, 1, 500)) {
        .send_ipc => |c| {
            try std.testing.expectEqual(Esp1Cmd.set_targets, c.cmd_type);
            try std.testing.expectEqual(@as(i32, 9400), c.target_brew_temp_c_x100);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(BridgeAction.ble_tare, drainNextCommand(&net_st, 2, 500));
    switch (drainNextCommand(&net_st, 3, 500)) {
        .send_ipc => |c| {
            try std.testing.expectEqual(Esp1Cmd.update_schedule, c.cmd_type);
            try std.testing.expectEqual(@as(u8, 30), c.auto_sleep_min);
        },
        else => return error.TestUnexpectedResult,
    }
}
