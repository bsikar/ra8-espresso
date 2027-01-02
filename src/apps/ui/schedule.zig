//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Shared-SRAM IPC wire contract (`ESP1`, version 1, base `0x2218_0000`)
//! re-exported from `src/ipc/contract.zig`, plus M85-local BLE scale,
//! Wi-Fi, and OTA display status structures.

const std = @import("std");
const contract = @import("ipc_contract");

pub const shared_sram_base = contract.shared_sram_base_addr;
pub const magic_esp1 = contract.ipc_magic;
pub const protocol_version = contract.ipc_version;

pub const MachineMode = contract.MachineMode;
pub const CommandType = contract.CommandType;
pub const ScheduleFlags = contract.ScheduleFlags;
pub const TelemetryStatusFlags = contract.TelemetryStatusFlags;
pub const AckStatus = contract.AckStatus;
pub const FaultRecovery = contract.FaultRecovery;
pub const FaultFlags = contract.FaultFlags;
pub const ScheduleDay = contract.ScheduleDay;
pub const Header = contract.Header;
pub const Telemetry = contract.Telemetry;
pub const Command = contract.Command;
pub const Ack = contract.Ack;
pub const SharedBlock = contract.SharedMailbox;

pub const readTelemetryStable = contract.readTelemetryStable;
pub const readAck = contract.readAck;
pub const writeCommandSeqlock = contract.writeCommandSeqlock;

pub const ProfileStageWire = contract.ProfileStageWire;
pub const ProfileProgramWire = contract.ProfileProgramWire;
pub const ProfileSlotBufferWire = contract.ProfileSlotBufferWire;
pub const ActiveProfileSlotWire = contract.ActiveProfileSlotWire;
pub const ScaleLiveBridgeWire = contract.ScaleLiveBridgeWire;
pub const SharedIpcMemory = contract.SharedIpcMemory;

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
