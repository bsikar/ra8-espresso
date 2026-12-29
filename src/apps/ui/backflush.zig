//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! 1-click Auto-Backflush state machine for the Gaggia Classic E24:
//! 5 deterministic cycles of 10 s pressurize (pump ON, 3-way solenoid OPEN)
//! followed by 5 s 3-way solenoid vent (pump OFF, solenoid CLOSED), with
//! safe abort and progress telemetry for the 1024x600 dashboard.

const std = @import("std");

pub const Phase = enum(u8) {
    idle = 0,
    pressurizing = 1,
    venting = 2,
    complete = 3,
    aborted = 4,

    pub fn label(self: Phase) []const u8 {
        return switch (self) {
            .idle => "IDLE",
            .pressurizing => "PRESSURIZE",
            .venting => "VENTING",
            .complete => "COMPLETE",
            .aborted => "ABORTED",
        };
    }
};

pub const Config = struct {
    total_cycles: u8 = 5,
    pressurize_ms: u32 = 10_000,
    vent_ms: u32 = 5_000,
};

pub const BackflushController = struct {
    cfg: Config = .{},
    phase: Phase = .idle,
    current_cycle: u8 = 0,
    phase_elapsed_ms: u32 = 0,
    total_elapsed_ms: u32 = 0,

    pub fn start(self: *BackflushController) void {
        self.phase = .pressurizing;
        self.current_cycle = 1;
        self.phase_elapsed_ms = 0;
        self.total_elapsed_ms = 0;
    }

    pub fn abort(self: *BackflushController) void {
        if (self.isActive()) {
            self.phase = .aborted;
        }
    }

    pub fn reset(self: *BackflushController) void {
        self.phase = .idle;
        self.current_cycle = 0;
        self.phase_elapsed_ms = 0;
        self.total_elapsed_ms = 0;
    }

    pub fn isActive(self: BackflushController) bool {
        return self.phase == .pressurizing or self.phase == .venting;
    }

    pub fn totalDurationMs(self: BackflushController) u32 {
        return @as(u32, self.cfg.total_cycles) * (self.cfg.pressurize_ms + self.cfg.vent_ms);
    }

    pub fn progressPercent(self: BackflushController) u8 {
        if (self.phase == .complete) return 100;
        const tot = self.totalDurationMs();
        if (tot == 0) return 0;
        const pct = (@as(u64, self.total_elapsed_ms) * 100) / tot;
        return @intCast(@min(pct, 100));
    }

    /// Advance backflush controller by `dt_ms` and return actuator states.
    pub fn tick(self: *BackflushController, dt_ms: u32) struct { pump_on: bool, solenoid_open: bool } {
        if (!self.isActive()) {
            return .{ .pump_on = false, .solenoid_open = false };
        }
        self.phase_elapsed_ms += dt_ms;
        self.total_elapsed_ms += dt_ms;

        if (self.phase == .pressurizing and self.phase_elapsed_ms >= self.cfg.pressurize_ms) {
            self.phase = .venting;
            self.phase_elapsed_ms = 0;
        } else if (self.phase == .venting and self.phase_elapsed_ms >= self.cfg.vent_ms) {
            if (self.current_cycle >= self.cfg.total_cycles) {
                self.phase = .complete;
                self.phase_elapsed_ms = 0;
            } else {
                self.current_cycle += 1;
                self.phase = .pressurizing;
                self.phase_elapsed_ms = 0;
            }
        }
        return .{
            .pump_on = self.phase == .pressurizing,
            .solenoid_open = self.phase == .pressurizing,
        };
    }
};

test "Auto-Backflush completes 5 cycles of pressurize + vent and supports safe abort" {
    var bf = BackflushController{};
    bf.start();
    try std.testing.expect(bf.isActive());
    try std.testing.expectEqual(@as(u8, 1), bf.current_cycle);

    var steps: usize = 0;
    while (bf.isActive() and steps < 200) : (steps += 1) {
        _ = bf.tick(1000);
    }
    try std.testing.expectEqual(Phase.complete, bf.phase);
    try std.testing.expectEqual(@as(u8, 100), bf.progressPercent());

    bf.start();
    _ = bf.tick(3000);
    bf.abort();
    try std.testing.expectEqual(Phase.aborted, bf.phase);
    const out = bf.tick(1000);
    try std.testing.expect(!out.pump_on and !out.solenoid_open);
}
