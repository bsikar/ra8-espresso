//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Guided Auto-Backflush (5 cycles of 10 s pressurize + 5 s 3-way solenoid vent)
//! and low-temperature Descale (55-60 C soak & rinse) state machines for the
//! Gaggia Classic E24 1024x600 dashboard.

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
            .pressurizing => "PRESSURIZING",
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

    pub fn syncFromTelemetry(
        self: *BackflushController,
        m33_active: bool,
        m33_cycle: u8,
        elapsed_ms: u32,
        solenoid_open: bool,
    ) void {
        if (!m33_active) {
            if (self.isActive()) {
                self.phase = if (self.current_cycle >= self.cfg.total_cycles) .complete else .idle;
            }
            return;
        }
        const cycle_ms = self.cfg.pressurize_ms + self.cfg.vent_ms;
        self.total_elapsed_ms = @min(elapsed_ms, self.totalDurationMs());
        const derived_cycle: u8 = if (m33_cycle >= 1 and m33_cycle <= self.cfg.total_cycles)
            m33_cycle
        else if (cycle_ms > 0)
            @intCast(@min(self.cfg.total_cycles, @as(u32, 1) + (elapsed_ms / cycle_ms)))
        else
            1;
        self.current_cycle = derived_cycle;
        const within_cycle = if (cycle_ms > 0) elapsed_ms % cycle_ms else 0;
        self.phase = if (solenoid_open or within_cycle < self.cfg.pressurize_ms) .pressurizing else .venting;
        self.phase_elapsed_ms = if (self.phase == .pressurizing)
            within_cycle
        else
            within_cycle -| self.cfg.pressurize_ms;
    }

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

pub const DescalePhase = enum(u8) {
    idle = 0,
    heating_soak_temp = 1,
    soaking = 2,
    rinsing = 3,
    complete = 4,
    aborted = 5,

    pub fn label(self: DescalePhase) []const u8 {
        return switch (self) {
            .idle => "IDLE",
            .heating_soak_temp => "WARMING TO 58C",
            .soaking => "SOAKING (58C)",
            .rinsing => "FLUSHING / RINSE",
            .complete => "DESCALE DONE",
            .aborted => "ABORTED",
        };
    }
};

pub const DescaleController = struct {
    pub const target_temp_c_x100: i32 = 5800;
    pub const soak_duration_ms: u32 = 15 * 60 * 1000;
    pub const rinse_duration_ms: u32 = 3 * 60 * 1000;

    phase: DescalePhase = .idle,
    elapsed_ms: u32 = 0,

    pub fn start(self: *DescaleController) void {
        self.phase = .heating_soak_temp;
        self.elapsed_ms = 0;
    }

    pub fn abort(self: *DescaleController) void {
        if (self.isActive()) self.phase = .aborted;
    }

    pub fn isActive(self: DescaleController) bool {
        return self.phase == .heating_soak_temp or self.phase == .soaking or self.phase == .rinsing;
    }

    pub fn progressPercent(self: DescaleController) u8 {
        if (self.phase == .complete) return 100;
        const tot = soak_duration_ms + rinse_duration_ms;
        return @intCast(@min(@as(u64, 100), (@as(u64, self.elapsed_ms) * 100) / tot));
    }

    pub fn syncFromTelemetry(self: *DescaleController, m33_descale_active: bool, temp_c_x100: i32, elapsed_ms: u32) void {
        if (!m33_descale_active) {
            if (self.isActive()) self.phase = .complete;
            return;
        }
        self.elapsed_ms = elapsed_ms;
        if (temp_c_x100 < 5400 and elapsed_ms < 60_000) {
            self.phase = .heating_soak_temp;
        } else if (elapsed_ms < soak_duration_ms) {
            self.phase = .soaking;
        } else {
            self.phase = .rinsing;
        }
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

test "BackflushController and DescaleController sync cleanly from M33 telemetry" {
    var bf = BackflushController{};
    bf.syncFromTelemetry(true, 3, 41_000, false);
    try std.testing.expectEqual(@as(u8, 3), bf.current_cycle);
    try std.testing.expectEqual(Phase.venting, bf.phase);
    try std.testing.expect(bf.progressPercent() >= 50);

    var ds = DescaleController{};
    ds.start();
    ds.syncFromTelemetry(true, 5800, 120_000);
    try std.testing.expectEqual(DescalePhase.soaking, ds.phase);
    ds.syncFromTelemetry(true, 5800, DescaleController.soak_duration_ms + 30_000);
    try std.testing.expectEqual(DescalePhase.rinsing, ds.phase);
}
