//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap shared-SRAM IPC wire contract (`ESP1`, version 1) between RA8D2
//! Cortex-M33 safety core and Cortex-M85 UI/network core at `0x2218_0000`.
//! Re-exports the canonical single-source-of-truth definitions from `src/ipc/contract.zig`.

const std = @import("std");
const contract = @import("ipc_contract");

pub const shared_sram_base_addr = contract.shared_sram_base_addr;
pub const ipc_magic = contract.ipc_magic;
pub const ipc_version = contract.ipc_version;
pub const telemetry_period_ms = contract.telemetry_period_ms;
pub const memoryBarrier = contract.memoryBarrier;

pub const MachineMode = contract.MachineMode;
pub const CommandType = contract.CommandType;
pub const ScheduleFlagBits = contract.ScheduleFlags;
pub const ActivePhase = contract.ActivePhase;
pub const TelemetryStatusBits = contract.TelemetryStatusFlags;
pub const AckStatus = contract.AckStatus;
pub const Header = contract.Header;
pub const Telemetry = contract.Telemetry;
pub const Command = contract.Command;
pub const Ack = contract.Ack;
pub const SharedMailbox = contract.SharedMailbox;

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

test "concurrent seqlock writer/reader observes zero torn Telemetry or Command snapshots" {
    var mb = SharedMailbox{};
    mb.initM33(1);
    var stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

    const WriterCtx = struct {
        mb: *SharedMailbox,
        stop: *std.atomic.Value(bool),

        fn run(ctx: @This()) void {
            var k: u32 = 1;
            while (k <= 20_000) : (k += 1) {
                ctx.mb.writeTelemetry(.{
                    .uptime_ms = k,
                    .temp_c_x100 = @intCast(k * 3),
                    .pressure_bar_x1000 = k * 7,
                    .shot_elapsed_ms = k * 11,
                });
                ctx.mb.writeCommand(.{
                    .cmd_id = k,
                    .m85_heartbeat_ms = k * 5,
                    .target_brew_temp_c_x100 = @intCast(k * 9),
                });
            }
            ctx.stop.store(true, .release);
        }
    };

    const thread = try std.Thread.spawn(.{}, WriterCtx.run, .{WriterCtx{ .mb = &mb, .stop = &stop_flag }});
    defer thread.join();

    var tel_ok: usize = 0;
    var cmd_ok: usize = 0;
    while (!stop_flag.load(.acquire)) {
        if (mb.readTelemetry()) |t| {
            if (t.uptime_ms != 0) {
                try std.testing.expectEqual(@as(i32, @intCast(t.uptime_ms * 3)), t.temp_c_x100);
                try std.testing.expectEqual(t.uptime_ms * 7, t.pressure_bar_x1000);
                try std.testing.expectEqual(t.uptime_ms * 11, t.shot_elapsed_ms);
                tel_ok += 1;
            }
        }
        if (mb.readCommand()) |c| {
            if (c.cmd_id != 0) {
                try std.testing.expectEqual(c.cmd_id * 5, c.m85_heartbeat_ms);
                try std.testing.expectEqual(@as(i32, @intCast(c.cmd_id * 9)), c.target_brew_temp_c_x100);
                cmd_ok += 1;
            }
        }
    }
    try std.testing.expect(tel_ok > 0 or mb.readTelemetry() != null);
    try std.testing.expect(cmd_ok > 0 or mb.readCommand() != null);
}
