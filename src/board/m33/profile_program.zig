//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap multi-stage espresso ProfileProgram engine (`max_stages = 12`) with:
//!   - Per-stage pressure or flow control mode (`ControlMode`)
//!   - Ramp curve shapes (`linear`, `ease_in`, `ease_out`, `step`)
//!   - Cross-loop safety limits (flow cap in pressure mode; pressure cap in flow mode)
//!   - Per-stage brew temperature profiling (`temp_c_x100`) and 3-way solenoid control
//!   - Sensor-driven stage exit triggers (pressure/flow/weight/volume/time)
//!   - CRC32 double-buffered `ActiveProfileSlot` and `ScaleLiveBridge` in `SRAM_IPC` (`0x2218_0000`)

const std = @import("std");
const ipc = @import("ipc.zig");
const pid = @import("pid.zig");

pub const max_stages: usize = 12;
pub const profile_program_magic: u32 = 0x5052_4F47; // "PROG"
pub const profile_program_version: u16 = 1;

pub const scale_live_offset: usize = 0x0100;
pub const profile_slot_offset: usize = 0x0200;
pub const scale_live_addr: usize = ipc.shared_sram_base_addr + scale_live_offset;
pub const active_profile_slot_addr: usize = ipc.shared_sram_base_addr + profile_slot_offset;

pub const max_flow_ml_s_x1000: u32 = 12_000;
pub const max_pressure_mbar: u32 = 12_000;

pub const ControlMode = enum(u8) {
    pressure = 0,
    flow = 1,
};

pub const CurveKind = enum(u8) {
    linear = 0,
    ease_in = 1,
    ease_out = 2,
    step = 3,
};

pub const ExitCond = enum(u8) {
    none = 0,
    pressure_gte = 1,
    pressure_lte = 2,
    flow_gte = 3,
    flow_lte = 4,
    weight_gte = 5,
    volume_gte = 6,
    time_gte = 7,
};

/// Single stage in a multi-stage espresso profile (32 bytes, zero implicit padding).
pub const ProfileStage = extern struct {
    duration_ms: u32 = 0,
    /// Target start: mbar in pressure mode, uL/s (mL/s * 1000) in flow mode.
    target_start_x1000: u32 = 0,
    /// Target end: mbar in pressure mode, uL/s (mL/s * 1000) in flow mode.
    target_end_x1000: u32 = 0,
    /// Cross-loop limiter (0 = disabled): mL/s*1000 cap in pressure mode; mbar cap in flow mode.
    limit_x1000: u32 = 0,
    /// Exit threshold (mbar, mL/s*1000, g*1000, mL*1000, or ms depending on `exit_cond`).
    exit_threshold_x1000: u32 = 0,
    /// Per-stage brew temperature in 0.01 C (0 = inherit `ProfileProgram.default_temp_c_x100`).
    temp_c_x100: i32 = 0,
    mode: u8 = @backingInt(ControlMode.pressure),
    curve: u8 = @backingInt(CurveKind.linear),
    exit_cond: u8 = @backingInt(ExitCond.none),
    solenoid_open: u8 = 1,
    phase_hint: u8 = @backingInt(ipc.ActivePhase.extract),
    reserved: [3]u8 = .{ 0, 0, 0 },
};

/// Fixed-layout zero-heap espresso program uploaded from M85 to M33 (400 bytes).
pub const ProfileProgram = extern struct {
    magic: u32 = profile_program_magic,
    version: u16 = profile_program_version,
    stage_count: u8 = 0,
    profile_id: u8 = 0,
    default_temp_c_x100: i32 = 9300,
    target_yield_g_x10: u16 = 360,
    max_shot_s: u16 = 60,
    stages: [max_stages]ProfileStage = @splat(.{}),

    pub fn isValid(self: *const ProfileProgram) bool {
        if (self.magic != profile_program_magic or self.version != profile_program_version) return false;
        if (self.stage_count == 0 or self.stage_count > max_stages) return false;
        const def_temp = @as(f32, @floatFromInt(self.default_temp_c_x100)) / 100.0;
        if (def_temp < pid.min_brew_temp_c or def_temp > pid.max_brew_temp_c) return false;

        var i: usize = 0;
        while (i < self.stage_count) : (i += 1) {
            const st = self.stages[i];
            if (st.duration_ms == 0) return false;
            const mode = std.enums.fromInt(ControlMode, st.mode) orelse return false;
            if (std.enums.fromInt(CurveKind, st.curve) == null) return false;
            if (std.enums.fromInt(ExitCond, st.exit_cond) == null) return false;
            if (st.solenoid_open > 1) return false;

            if (st.temp_c_x100 != 0) {
                const st_temp = @as(f32, @floatFromInt(st.temp_c_x100)) / 100.0;
                if (st_temp < pid.min_brew_temp_c or st_temp > pid.max_brew_temp_c) return false;
            }
            switch (mode) {
                .pressure => {
                    if (st.target_start_x1000 > max_pressure_mbar or st.target_end_x1000 > max_pressure_mbar) return false;
                    if (st.limit_x1000 > max_flow_ml_s_x1000) return false;
                },
                .flow => {
                    if (st.target_start_x1000 > max_flow_ml_s_x1000 or st.target_end_x1000 > max_flow_ml_s_x1000) return false;
                    if (st.limit_x1000 > max_pressure_mbar) return false;
                },
            }
        }
        return true;
    }

    pub fn stageTempC(self: *const ProfileProgram, idx: usize) f32 {
        const raw = if (idx < self.stage_count and self.stages[idx].temp_c_x100 != 0)
            self.stages[idx].temp_c_x100
        else
            self.default_temp_c_x100;
        const t = @as(f32, @floatFromInt(raw)) / 100.0;
        return std.math.clamp(t, pid.min_brew_temp_c, pid.max_brew_temp_c);
    }

    pub fn defaultTempC(self: *const ProfileProgram) f32 {
        const t = @as(f32, @floatFromInt(self.default_temp_c_x100)) / 100.0;
        return std.math.clamp(t, pid.min_brew_temp_c, pid.max_brew_temp_c);
    }

    pub fn nominalPeakPressureBar(self: *const ProfileProgram) f32 {
        var peak_mbar: u32 = 0;
        var i: usize = 0;
        while (i < self.stage_count) : (i += 1) {
            const st = self.stages[i];
            if (st.mode == @backingInt(ControlMode.pressure)) {
                peak_mbar = @max(peak_mbar, @max(st.target_start_x1000, st.target_end_x1000));
            } else if (st.limit_x1000 > 0) {
                peak_mbar = @max(peak_mbar, st.limit_x1000);
            }
        }
        if (peak_mbar == 0) return pid.house_default_pressure_bar;
        return @as(f32, @floatFromInt(peak_mbar)) / 1000.0;
    }
};

/// Single CRC32-sealed slot buffer (416 bytes).
pub const ProfileSlotBuffer = extern struct {
    seq: u32 = 0,
    crc32: u32 = 0,
    reserved: [2]u32 = .{ 0, 0 },
    program: ProfileProgram = .{},

    pub fn computeCrc32(prog: *const ProfileProgram) u32 {
        return std.hash.Crc32.hash(std.mem.asBytes(prog));
    }

    pub fn seal(self: *ProfileSlotBuffer, seq: u32) void {
        self.seq = seq;
        self.reserved = .{ 0, 0 };
        self.crc32 = computeCrc32(&self.program);
    }

    pub fn isValid(self: *const ProfileSlotBuffer) bool {
        if (!self.program.isValid()) return false;
        return self.crc32 == computeCrc32(&self.program);
    }
};

/// Double-buffered CRC32 active profile transfer slot in `SRAM_IPC` @ `0x2218_0200` (848 bytes).
pub const ActiveProfileSlot = extern struct {
    active_idx: u32 = 0,
    generation: u32 = 0,
    reserved: [2]u32 = .{ 0, 0 },
    buffers: [2]ProfileSlotBuffer = .{ .{}, .{} },

    /// M85 writer: populate inactive buffer, seal CRC32, barrier, flip `active_idx`.
    pub fn publish(self: *ActiveProfileSlot, prog: ProfileProgram) bool {
        if (!prog.isValid()) return false;
        const cur_idx = @atomicLoad(u32, &self.active_idx, .acquire) & 1;
        const next_idx: u32 = cur_idx ^ 1;
        const next_gen = @atomicLoad(u32, &self.generation, .monotonic) +% 1;

        var buf = ProfileSlotBuffer{ .program = prog };
        buf.seal(next_gen);

        const dst: *volatile ProfileSlotBuffer = &self.buffers[next_idx];
        dst.* = buf;
        ipc.memoryBarrier();
        @atomicStore(u32, &self.active_idx, next_idx, .release);
        @atomicStore(u32, &self.generation, next_gen, .release);
        ipc.memoryBarrier();
        return true;
    }

    /// M33 reader: load active buffer, verify CRC32, generation parity, and safety bounds.
    pub fn latch(self: *const ActiveProfileSlot) ?ProfileProgram {
        var tries: u8 = 0;
        while (tries < 4) : (tries += 1) {
            const gen1 = @atomicLoad(u32, &self.generation, .acquire);
            if (gen1 == 0) return null;
            const idx = @atomicLoad(u32, &self.active_idx, .acquire) & 1;
            ipc.memoryBarrier();
            const src: *const volatile ProfileSlotBuffer = &self.buffers[idx];
            const copy = src.*;
            ipc.memoryBarrier();
            const gen2 = @atomicLoad(u32, &self.generation, .acquire);
            if (gen1 == gen2 and copy.generation == gen1 and copy.isValid()) {
                return copy.program;
            }
        }
        return null;
    }
};

/// Seqlock-protected live BLE/wired scale bridge written by M85 and read by M33 (16 bytes @ `0x2218_0100`).
pub const ScaleLiveBridge = extern struct {
    seq: u32 = 0,
    weight_g_x10: i32 = 0,
    flow_g_s_x100: i16 = 0,
    valid: u8 = 0,
    connected: u8 = 0,
    timestamp_ms: u32 = 0,

    pub fn write(self: *ScaleLiveBridge, weight_g_x10: i32, flow_g_s_x100: i16, valid: bool, connected: bool, now_ms: u32) void {
        const cur = @atomicLoad(u32, &self.seq, .monotonic);
        const odd = (cur & ~@as(u32, 1)) +% 1;
        @atomicStore(u32, &self.seq, odd, .release);
        ipc.memoryBarrier();
        const next: ScaleLiveBridge = .{
            .seq = odd,
            .weight_g_x10 = weight_g_x10,
            .flow_g_s_x100 = flow_g_s_x100,
            .valid = if (valid) 1 else 0,
            .connected = if (connected) 1 else 0,
            .timestamp_ms = now_ms,
        };
        const dst_words: [*]volatile u32 = @ptrCast(self);
        const src_words: [*]const u32 = @ptrCast(&next);
        comptime std.debug.assert(@sizeOf(ScaleLiveBridge) == 16);
        dst_words[1] = src_words[1];
        dst_words[2] = src_words[2];
        dst_words[3] = src_words[3];
        ipc.memoryBarrier();
        @atomicStore(u32, &self.seq, odd +% 1, .release);
        ipc.memoryBarrier();
    }

    pub fn read(self: *const ScaleLiveBridge) ?ScaleLiveBridge {
        var tries: u8 = 0;
        while (tries < 4) : (tries += 1) {
            const s1 = @atomicLoad(u32, &self.seq, .acquire);
            if ((s1 & 1) != 0) continue;
            ipc.memoryBarrier();
            var snap: ScaleLiveBridge = undefined;
            const dst_words: [*]u32 = @ptrCast(&snap);
            const src_words: [*]const volatile u32 = @ptrCast(self);
            dst_words[0] = s1;
            dst_words[1] = src_words[1];
            dst_words[2] = src_words[2];
            dst_words[3] = src_words[3];
            ipc.memoryBarrier();
            const s2 = @atomicLoad(u32, &self.seq, .acquire);
            if (s1 == s2) return snap;
        }
        return null;
    }
};

/// Complete shared `SRAM_IPC` layout (`0x2218_0000`) preserving 152-byte `SharedMailbox` at offset 0.
pub const SharedIpcMemory = extern struct {
    mailbox: ipc.SharedMailbox = .{},
    _pad0: [scale_live_offset - @sizeOf(ipc.SharedMailbox)]u8 = @splat(0),
    scale_live: ScaleLiveBridge = .{},
    _pad1: [profile_slot_offset - scale_live_offset - @sizeOf(ScaleLiveBridge)]u8 = @splat(0),
    profile_slot: ActiveProfileSlot = .{},

    comptime {
        std.debug.assert(@sizeOf(ProfileStage) == 32);
        std.debug.assert(@sizeOf(ProfileProgram) == 400);
        std.debug.assert(@sizeOf(ProfileSlotBuffer) == 416);
        std.debug.assert(@sizeOf(ActiveProfileSlot) == 848);
        std.debug.assert(@sizeOf(ScaleLiveBridge) == 16);
        std.debug.assert(@offsetOf(SharedIpcMemory, "mailbox") == 0);
        std.debug.assert(@offsetOf(SharedIpcMemory, "scale_live") == scale_live_offset);
        std.debug.assert(@offsetOf(SharedIpcMemory, "profile_slot") == profile_slot_offset);
        std.debug.assert(@sizeOf(SharedIpcMemory) <= 64 * 1024);
    }
};

pub const SensorFeedback = struct {
    pressure_bar: f32 = 0.0,
    flow_ml_s: f32 = 0.0,
    weight_g: f32 = 0.0,
    volume_ml: f32 = 0.0,
    scale_valid: bool = false,
};

pub const StageSetpoint = struct {
    mode: ControlMode = .pressure,
    target_value: f32 = 9.0,
    limit_value: f32 = 0.0,
    target_temp_c: f32 = 93.0,
    solenoid_open: bool = true,
    phase: ipc.ActivePhase = .extract,
    stage_idx: u8 = 0,
    stage_elapsed_ms: u32 = 0,
    completed: bool = false,
};

pub fn interpolateCurve(kind: CurveKind, start_val: f32, end_val: f32, frac_raw: f32) f32 {
    const t = std.math.clamp(frac_raw, 0.0, 1.0);
    const shaped: f32 = switch (kind) {
        .linear => t,
        .ease_in => t * t,
        .ease_out => 1.0 - (1.0 - t) * (1.0 - t),
        .step => 0.0,
    };
    return start_val + shaped * (end_val - start_val);
}

fn exitTriggered(st: ProfileStage, stage_elapsed_ms: u32, fb: SensorFeedback) bool {
    const cond = std.enums.fromInt(ExitCond, st.exit_cond) orelse return false;
    const thresh = @as(f32, @floatFromInt(st.exit_threshold_x1000)) / 1000.0;
    return switch (cond) {
        .none => false,
        .pressure_gte => std.math.isFinite(fb.pressure_bar) and fb.pressure_bar >= thresh,
        .pressure_lte => std.math.isFinite(fb.pressure_bar) and fb.pressure_bar <= thresh,
        .flow_gte => std.math.isFinite(fb.flow_ml_s) and fb.flow_ml_s >= thresh,
        .flow_lte => std.math.isFinite(fb.flow_ml_s) and fb.flow_ml_s <= thresh,
        .weight_gte => fb.scale_valid and std.math.isFinite(fb.weight_g) and fb.weight_g >= thresh,
        .volume_gte => std.math.isFinite(fb.volume_ml) and fb.volume_ml >= thresh,
        .time_gte => stage_elapsed_ms >= st.exit_threshold_x1000,
    };
}

/// Deterministic stateful multi-stage runner executed inside M33's 100 Hz control tick.
pub const ProfileRunner = struct {
    stage_idx: u8 = 0,
    stage_elapsed_ms: u32 = 0,
    total_elapsed_ms: u32 = 0,
    shot_volume_ml: f32 = 0.0,
    completed: bool = false,

    pub fn reset(self: *ProfileRunner) void {
        self.stage_idx = 0;
        self.stage_elapsed_ms = 0;
        self.total_elapsed_ms = 0;
        self.shot_volume_ml = 0.0;
        self.completed = false;
    }

    pub fn addVolume(self: *ProfileRunner, delta_ml: f32) void {
        if (std.math.isFinite(delta_ml) and delta_ml > 0.0) {
            self.shot_volume_ml += delta_ml;
        }
    }

    /// Evaluate active stage setpoint and advance on sensor exit trigger or duration expiry.
    pub fn step(self: *ProfileRunner, prog: *const ProfileProgram, dt_ms: u32, fb_in: SensorFeedback) StageSetpoint {
        if (prog.stage_count == 0) {
            return .{ .completed = true, .phase = .complete };
        }
        var fb = fb_in;
        if (fb.volume_ml <= 0.0) fb.volume_ml = self.shot_volume_ml;

        while (self.stage_idx < prog.stage_count) {
            const st = prog.stages[self.stage_idx];
            const expired = st.duration_ms == 0 or self.stage_elapsed_ms >= st.duration_ms;
            const tripped = (self.stage_elapsed_ms > 0) and exitTriggered(st, self.stage_elapsed_ms, fb);
            if (expired or tripped) {
                if (self.stage_idx + 1 < prog.stage_count) {
                    self.stage_idx += 1;
                    self.stage_elapsed_ms = 0;
                    continue;
                } else {
                    self.completed = true;
                    break;
                }
            }
            break;
        }

        const idx: usize = @min(@as(usize, self.stage_idx), @as(usize, prog.stage_count - 1));
        const st = prog.stages[idx];
        const mode = std.enums.fromInt(ControlMode, st.mode) orelse .pressure;
        const curve = std.enums.fromInt(CurveKind, st.curve) orelse .linear;
        const dur_f: f32 = if (st.duration_ms > 0) @floatFromInt(st.duration_ms) else 1.0;
        const frac: f32 = if (self.completed) 1.0 else @as(f32, @floatFromInt(self.stage_elapsed_ms)) / dur_f;
        const start_v = @as(f32, @floatFromInt(st.target_start_x1000)) / 1000.0;
        const end_v = @as(f32, @floatFromInt(st.target_end_x1000)) / 1000.0;
        const target = interpolateCurve(curve, start_v, end_v, frac);
        const limit = @as(f32, @floatFromInt(st.limit_x1000)) / 1000.0;
        const phase: ipc.ActivePhase = if (self.completed)
            .complete
        else
            (std.enums.fromInt(ipc.ActivePhase, st.phase_hint) orelse .extract);

        const out = StageSetpoint{
            .mode = mode,
            .target_value = target,
            .limit_value = limit,
            .target_temp_c = prog.stageTempC(idx),
            .solenoid_open = st.solenoid_open != 0,
            .phase = phase,
            .stage_idx = @intCast(idx),
            .stage_elapsed_ms = self.stage_elapsed_ms,
            .completed = self.completed,
        };

        self.stage_elapsed_ms +|= dt_ms;
        self.total_elapsed_ms +|= dt_ms;
        return out;
    }
};

/// Lossless converter from legacy 3-segment `EspressoProfile` to `ProfileProgram`.
pub fn fromEspressoProfile(prof: pid.EspressoProfile) ProfileProgram {
    var prog = ProfileProgram{
        .profile_id = @backingInt(prof.id),
        .default_temp_c_x100 = pid.safeRoundToI32(prof.brew_temp_c * 100.0, 8000.0, 10500.0),
        .target_yield_g_x10 = 360,
        .max_shot_s = @intCast(@max(@as(u32, 15), @min(prof.target_shot_ms / 1000 + 30, 90))),
    };
    var n: u8 = 0;
    if (prof.preinfusion_ms > 0) {
        const pi_mbar = pid.safeRoundToU32(prof.preinfusion_bar * 1000.0, 0.0, 12000.0);
        prog.stages[n] = .{
            .duration_ms = prof.preinfusion_ms,
            .target_start_x1000 = pi_mbar,
            .target_end_x1000 = pi_mbar,
            .temp_c_x100 = prog.default_temp_c_x100,
            .mode = @backingInt(ControlMode.pressure),
            .curve = @backingInt(CurveKind.step),
            .solenoid_open = 1,
            .phase_hint = @backingInt(ipc.ActivePhase.preinfuse),
        };
        n += 1;
    }
    if (prof.bloom_pause_ms > 0) {
        prog.stages[n] = .{
            .duration_ms = prof.bloom_pause_ms,
            .target_start_x1000 = 0,
            .target_end_x1000 = 0,
            .temp_c_x100 = prog.default_temp_c_x100,
            .mode = @backingInt(ControlMode.pressure),
            .curve = @backingInt(CurveKind.step),
            .solenoid_open = 1,
            .phase_hint = @backingInt(ipc.ActivePhase.bloom),
        };
        n += 1;
    }
    const total_pre = prof.preinfusion_ms + prof.bloom_pause_ms;
    const main_dur = if (prof.target_shot_ms > total_pre) prof.target_shot_ms - total_pre else 1_000;
    const peak_mbar = pid.safeRoundToU32(prof.peak_bar * 1000.0, 0.0, 12000.0);
    const end_mbar = pid.safeRoundToU32(prof.end_bar * 1000.0, 0.0, 12000.0);
    const is_decline = prof.end_bar < prof.peak_bar - 0.05;
    if (is_decline) {
        const q1_ms = @max(@as(u32, 1), main_dur / 4);
        const q3_ms = @max(@as(u32, 1), main_dur - q1_ms);
        const mid_bar = prof.peak_bar + 0.25 * (prof.end_bar - prof.peak_bar);
        const mid_mbar = pid.safeRoundToU32(mid_bar * 1000.0, 0.0, 12000.0);
        prog.stages[n] = .{
            .duration_ms = q1_ms,
            .target_start_x1000 = peak_mbar,
            .target_end_x1000 = mid_mbar,
            .temp_c_x100 = prog.default_temp_c_x100,
            .mode = @backingInt(ControlMode.pressure),
            .curve = @backingInt(CurveKind.linear),
            .solenoid_open = 1,
            .phase_hint = @backingInt(ipc.ActivePhase.extract),
        };
        n += 1;
        prog.stages[n] = .{
            .duration_ms = q3_ms,
            .target_start_x1000 = mid_mbar,
            .target_end_x1000 = end_mbar,
            .temp_c_x100 = prog.default_temp_c_x100,
            .mode = @backingInt(ControlMode.pressure),
            .curve = @backingInt(CurveKind.linear),
            .solenoid_open = 1,
            .phase_hint = @backingInt(ipc.ActivePhase.decline),
        };
        n += 1;
    } else {
        prog.stages[n] = .{
            .duration_ms = main_dur,
            .target_start_x1000 = peak_mbar,
            .target_end_x1000 = end_mbar,
            .temp_c_x100 = prog.default_temp_c_x100,
            .mode = @backingInt(ControlMode.pressure),
            .curve = @backingInt(CurveKind.linear),
            .solenoid_open = 1,
            .phase_hint = @backingInt(ipc.ActivePhase.extract),
        };
        n += 1;
    }
    prog.stage_count = n;
    return prog;
}

/// Slayer-style flow-restricted pre-wet -> 9 bar with 3.0 mL/s flow cap -> gentle taper.
pub fn presetSlayer() ProfileProgram {
    var p = ProfileProgram{
        .profile_id = 10,
        .stage_count = 3,
        .default_temp_c_x100 = 9300,
        .target_yield_g_x10 = 400,
        .max_shot_s = 60,
    };
    p.stages[0] = .{
        .duration_ms = 12_000,
        .target_start_x1000 = 1_200,
        .target_end_x1000 = 1_200,
        .limit_x1000 = 2_500,
        .exit_cond = @backingInt(ExitCond.pressure_gte),
        .exit_threshold_x1000 = 2_000,
        .temp_c_x100 = 9350,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.step),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.preinfuse),
    };
    p.stages[1] = .{
        .duration_ms = 18_000,
        .target_start_x1000 = 9_000,
        .target_end_x1000 = 9_000,
        .limit_x1000 = 3_000,
        .exit_cond = @backingInt(ExitCond.weight_gte),
        .exit_threshold_x1000 = 28_000,
        .temp_c_x100 = 9300,
        .mode = @backingInt(ControlMode.pressure),
        .curve = @backingInt(CurveKind.linear),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.extract),
    };
    p.stages[2] = .{
        .duration_ms = 15_000,
        .target_start_x1000 = 9_000,
        .target_end_x1000 = 5_500,
        .limit_x1000 = 2_500,
        .temp_c_x100 = 9150,
        .mode = @backingInt(ControlMode.pressure),
        .curve = @backingInt(CurveKind.ease_out),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.decline),
    };
    return p;
}

/// Filter 2.1: high-flow saturate -> closed-solenoid bloom -> 1.8 mL/s low-pressure flow + temp decline.
pub fn presetFilter21() ProfileProgram {
    var p = ProfileProgram{
        .profile_id = 11,
        .stage_count = 3,
        .default_temp_c_x100 = 9300,
        .target_yield_g_x10 = 1200,
        .max_shot_s = 90,
    };
    p.stages[0] = .{
        .duration_ms = 6_000,
        .target_start_x1000 = 4_000,
        .target_end_x1000 = 4_000,
        .limit_x1000 = 1_500,
        .exit_cond = @backingInt(ExitCond.volume_gte),
        .exit_threshold_x1000 = 20_000,
        .temp_c_x100 = 9300,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.step),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.preinfuse),
    };
    p.stages[1] = .{
        .duration_ms = 15_000,
        .target_start_x1000 = 0,
        .target_end_x1000 = 0,
        .temp_c_x100 = 9100,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.step),
        .solenoid_open = 0,
        .phase_hint = @backingInt(ipc.ActivePhase.bloom),
    };
    p.stages[2] = .{
        .duration_ms = 50_000,
        .target_start_x1000 = 1_800,
        .target_end_x1000 = 1_600,
        .limit_x1000 = 2_000,
        .temp_c_x100 = 8850,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.linear),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.extract),
    };
    return p;
}

/// Rao Allonge: constant 4.5 mL/s flow with 5.0 bar pressure limit and 90 g exit.
pub fn presetRaoAllonge() ProfileProgram {
    var p = ProfileProgram{
        .profile_id = 12,
        .stage_count = 2,
        .default_temp_c_x100 = 9200,
        .target_yield_g_x10 = 900,
        .max_shot_s = 60,
    };
    p.stages[0] = .{
        .duration_ms = 5_000,
        .target_start_x1000 = 4_500,
        .target_end_x1000 = 4_500,
        .limit_x1000 = 4_000,
        .exit_cond = @backingInt(ExitCond.pressure_gte),
        .exit_threshold_x1000 = 2_500,
        .temp_c_x100 = 9200,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.ease_in),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.preinfuse),
    };
    p.stages[1] = .{
        .duration_ms = 35_000,
        .target_start_x1000 = 4_500,
        .target_end_x1000 = 4_500,
        .limit_x1000 = 5_000,
        .exit_cond = @backingInt(ExitCond.weight_gte),
        .exit_threshold_x1000 = 90_000,
        .temp_c_x100 = 9100,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.step),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.extract),
    };
    return p;
}

/// D-Flow / Adaptive v2 style: fill -> hold pressure with flow cap -> ease-out flow decline.
pub fn presetDFlow() ProfileProgram {
    var p = ProfileProgram{
        .profile_id = 13,
        .stage_count = 3,
        .default_temp_c_x100 = 9300,
        .target_yield_g_x10 = 420,
        .max_shot_s = 60,
    };
    p.stages[0] = .{
        .duration_ms = 8_000,
        .target_start_x1000 = 3_000,
        .target_end_x1000 = 3_000,
        .limit_x1000 = 3_000,
        .exit_cond = @backingInt(ExitCond.pressure_gte),
        .exit_threshold_x1000 = 2_500,
        .temp_c_x100 = 9350,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.linear),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.preinfuse),
    };
    p.stages[1] = .{
        .duration_ms = 14_000,
        .target_start_x1000 = 8_500,
        .target_end_x1000 = 8_500,
        .limit_x1000 = 2_200,
        .exit_cond = @backingInt(ExitCond.flow_gte),
        .exit_threshold_x1000 = 2_000,
        .temp_c_x100 = 9300,
        .mode = @backingInt(ControlMode.pressure),
        .curve = @backingInt(CurveKind.linear),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.extract),
    };
    p.stages[2] = .{
        .duration_ms = 20_000,
        .target_start_x1000 = 2_200,
        .target_end_x1000 = 1_600,
        .limit_x1000 = 8_000,
        .temp_c_x100 = 9100,
        .mode = @backingInt(ControlMode.flow),
        .curve = @backingInt(CurveKind.ease_out),
        .solenoid_open = 1,
        .phase_hint = @backingInt(ipc.ActivePhase.decline),
    };
    return p;
}

test "ProfileProgram presets validate and ActiveProfileSlot enforces CRC32 double buffering" {
    const presets = [_]ProfileProgram{
        fromEspressoProfile(pid.curated_profiles[0]),
        fromEspressoProfile(pid.curated_profiles[1]),
        fromEspressoProfile(pid.curated_profiles[2]),
        fromEspressoProfile(pid.curated_profiles[3]),
        presetSlayer(),
        presetFilter21(),
        presetRaoAllonge(),
        presetDFlow(),
    };
    for (presets) |p| {
        try std.testing.expect(p.isValid());
    }

    var slot = ActiveProfileSlot{};
    try std.testing.expect(slot.latch() == null);
    try std.testing.expect(slot.publish(presetSlayer()));
    try std.testing.expectEqual(@as(u32, 1), slot.generation);
    const latched = slot.latch() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 10), latched.profile_id);
    try std.testing.expectEqual(@as(u8, 3), latched.stage_count);

    slot.buffers[slot.active_idx & 1].program.stages[0].target_start_x1000 ^= 0x1;
    try std.testing.expect(slot.latch() == null);

    try std.testing.expect(slot.publish(presetFilter21()));
    const latched2 = slot.latch() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 11), latched2.profile_id);
}

test "ProfileRunner advances on pressure/flow/weight/volume/time triggers and interpolates curves" {
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), interpolateCurve(.linear, 0.0, 10.0, 0.5), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), interpolateCurve(.ease_in, 0.0, 10.0, 0.5), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 7.5), interpolateCurve(.ease_out, 0.0, 10.0, 0.5), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), interpolateCurve(.step, 0.0, 10.0, 0.9), 0.01);

    const slayer = presetSlayer();
    var runner = ProfileRunner{};
    const s0 = runner.step(&slayer, 100, .{ .pressure_bar = 0.8 });
    try std.testing.expectEqual(ControlMode.flow, s0.mode);
    try std.testing.expectApproxEqAbs(@as(f32, 1.2), s0.target_value, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 93.5), s0.target_temp_c, 0.01);

    const s1 = runner.step(&slayer, 100, .{ .pressure_bar = 2.1 });
    try std.testing.expectEqual(@as(u8, 1), s1.stage_idx);
    try std.testing.expectEqual(ControlMode.pressure, s1.mode);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), s1.target_value, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), s1.limit_value, 0.01);

    const s2 = runner.step(&slayer, 100, .{ .pressure_bar = 9.0, .weight_g = 28.5, .scale_valid = true });
    try std.testing.expectEqual(@as(u8, 2), s2.stage_idx);
    try std.testing.expectApproxEqAbs(@as(f32, 91.5), s2.target_temp_c, 0.01);

    const filt = presetFilter21();
    runner.reset();
    _ = runner.step(&filt, 100, .{});
    runner.addVolume(21.0);
    const f1 = runner.step(&filt, 100, .{});
    try std.testing.expectEqual(@as(u8, 1), f1.stage_idx);
    try std.testing.expect(!f1.solenoid_open);
    try std.testing.expectApproxEqAbs(@as(f32, 91.0), f1.target_temp_c, 0.01);
}

test "ScaleLiveBridge round-trips weight and flow over seqlock" {
    var sb = ScaleLiveBridge{};
    sb.write(362, 215, true, true, 12_345);
    const snap = sb.read() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, 362), snap.weight_g_x10);
    try std.testing.expectEqual(@as(i16, 215), snap.flow_g_s_x100);
    try std.testing.expectEqual(@as(u8, 1), snap.valid);
    sb.seq = 3;
    try std.testing.expect(sb.read() == null);
}
