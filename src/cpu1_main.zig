//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8D2 CPU1 (Cortex-M33 @ 250 MHz) zero-heap freestanding safety & AC-control core.
//! Built exclusively on `ra8_hal`, `fw_arch_armv8m`, `fw_drv_ext`, and `fw_wdt_supervisor`
//! with ZERO raw `@ptrFromInt` accesses.

const builtin = @import("builtin");
const std = @import("std");
const board = @import("board");
const m33 = @import("m33");

pub const is_freestanding = builtin.target.os.tag == .freestanding;

const VectorEntry = ?*const anyopaque;

extern const _stack_top: u8;
extern const _stack_limit: u8;
extern var g_ra8_cpu1_data_start: u32;
extern var g_ra8_cpu1_data_end: u32;
extern const g_ra8_cpu1_data_load: u32;
extern var g_ra8_cpu1_bss_start: u32;
extern var g_ra8_cpu1_bss_end: u32;

/// Calibrated thermal safety limits derived from the true 1.10 kg Gaggia Classic E24
/// brass boiler (`src/board/gaggia_e24.zig`: 105 C brew < 150 C steam < 152 C sw cutoff < 155 C thermostat).
pub const calibrated_safety_cfg: m33.safety.SafetyConfig = .{
    .max_brew_boiler_c = 105.0,
    .max_steam_boiler_c = 150.0,
    .abs_max_boiler_c = 152.0,
    .dry_fire_rate_c_per_s = 2.4,
};

/// Lock-free M33 <-> M85 shared-SRAM IPC region (`0x2218_0000`: mailbox + scale bridge + ActiveProfileSlot).
var g_m33_ipc: m33.profile_program.SharedIpcMemory = .{};

/// Ping-pong Code-MRAM NVS slots placed in `.mram_nvs` (`0x020F_C000`, zero `@ptrFromInt`).
var g_mram_nvs_slots: [2]m33.rtc_schedule.MramScheduleRecord = .{ .{}, .{} };

/// Zero-heap static M33 safety controller instance.
var g_m33_ctrl: m33.EspressoM33Controller = .{};

/// Monotonic 1 ms tick counter incremented by SysTick ISR.
var g_uptime_ms: u32 = 0;

/// Monotonic microsecond high-water mark preventing backward time steps across ISR edges.
var g_last_mono_us: u32 = 0;

/// Last hardware actuator state applied on Cortex-M33.
var g_last_outputs: m33.ac_zero_cross.ActuatorOutputs = .{};

/// Cached copy of the latest MRAM NVS schedule record (mirrored from `MRAM_NVS`).
var g_mram_schedule: m33.rtc_schedule.MramScheduleRecord = .{};

/// Silicon hardware diagnostics sampled on CPU1 (HV_EN sense, 5V ref, board NTC, RTD config readback).
pub var g_diag_hv_en_high: bool = false;
pub var g_diag_vref_5v_adc: u16 = 0;
pub var g_diag_board_ntc_adc: u16 = 0;
pub var g_diag_rtd_cfg_readback: u8 = 0;

fn readMonotonicUs() u32 {
    if (is_freestanding) {
        const raw_us = m33.ra8d2_hw.readMonotonicUs(&g_uptime_ms, m33.ra8d2_hw.m33_systick_1ms_reload);
        const prev_ptr: *volatile u32 = &g_last_mono_us;
        const prev = prev_ptr.*;
        const delta: i32 = @bitCast(raw_us -% prev);
        if (delta >= 0) {
            prev_ptr.* = raw_us;
            return raw_us;
        }
        return prev;
    }
    return g_uptime_ms *% 1000;
}

const BareMetalHw = struct {
    fn readMax31865(_: *anyopaque) m33.ra8d2_hw.Max31865Raw {
        return m33.ra8d2_hw.spi0ReadMax31865();
    }

    fn readPressureAdc(_: *anyopaque) u16 {
        return m33.ra8d2_hw.adcBReadChannel(0);
    }

    fn readSwitches(_: *anyopaque) m33.switches.RawSwitchLevels {
        return m33.ra8d2_hw.portReadSwitches();
    }

    fn applyActuators(_: *anyopaque, out: m33.ac_zero_cross.ActuatorOutputs) void {
        const ptr: *volatile m33.ac_zero_cross.ActuatorOutputs = &g_last_outputs;
        ptr.* = out;
        m33.ra8d2_hw.portApplyActuators(out);
        m33.ra8d2_hw.gpt3SetBldcDuty(out.bldc_pwm_permille);
    }

    fn refreshIwdt(_: *anyopaque) void {
        m33.ra8d2_hw.watchdogsRefresh();
    }

    fn strobeTps3823Wdi(_: *anyopaque) void {
        m33.ra8d2_hw.portToggleWdi();
    }

    fn setPoegShutoff(_: *anyopaque, shutoff: bool) void {
        m33.ra8d2_hw.poeg0SetShutoff(shutoff);
    }

    fn readRtc(_: *anyopaque) m33.rtc_schedule.RtcDatetime {
        return m33.ra8d2_hw.rtcReadDatetime();
    }

    fn writeRtc(_: *anyopaque, dt: m33.rtc_schedule.RtcDatetime) void {
        m33.ra8d2_hw.rtcWriteDatetime(dt);
    }

    fn programRtcAlarm(_: *anyopaque, alarm: ?m33.rtc_schedule.NextAlarm) void {
        if (alarm) |a| {
            m33.ra8d2_hw.rtcProgramAlarm(a);
        }
    }

    fn saveMramSchedule(_: *anyopaque, rec: m33.rtc_schedule.MramScheduleRecord) void {
        g_mram_schedule = rec;
        _ = m33.ra8d2_hw.mramNvsCommitSchedule(&g_mram_nvs_slots[0], &g_mram_nvs_slots[1], rec);
    }

    fn ops() m33.ra8d2_hw.HardwareOps {
        return .{
            .ctx = @ptrCast(&g_m33_ctrl),
            .read_max31865 = &readMax31865,
            .read_pressure_adc = &readPressureAdc,
            .read_switches = &readSwitches,
            .apply_actuators = &applyActuators,
            .refresh_iwdt = &refreshIwdt,
            .strobe_tps3823_wdi = &strobeTps3823Wdi,
            .set_poeg_shutoff = &setPoegShutoff,
            .read_rtc = &readRtc,
            .write_rtc = &writeRtc,
            .program_rtc_alarm = &programRtcAlarm,
            .save_mram_schedule = &saveMramSchedule,
        };
    }
};

/// Hard safety fault trap for all Cortex-M33 CPU exceptions:
/// masks interrupts, clears all mains actuators, zeros BLDC PWM, asserts POEG0 shutoff,
/// and halts so external TPS3823 and IWDT unconditionally drop HV_EN.
fn faultLoop() callconv(.c) noreturn {
    if (is_freestanding) {
        asm volatile ("cpsid i" ::: .{ .memory = true });
        m33.ra8d2_hw.portClearAllActuators();
        m33.ra8d2_hw.gpt3SetBldcDuty(0);
        m33.ra8d2_hw.poeg0SetShutoff(true);
    }
    while (true) {
        if (is_freestanding) {
            asm volatile ("wfi");
        }
    }
}

fn defaultIrqHandler() callconv(.c) void {}

fn systickHandler() callconv(.c) void {
    const ptr: *volatile u32 = &g_uptime_ms;
    ptr.* = ptr.* +% 1;
}

/// NVIC IRQ0: H11AA1 120 Hz zero-cross external interrupt on `P105/IRQ0`.
pub fn ra8_m33_zcd_irq_handler() callconv(.c) void {
    const now_us = readMonotonicUs();
    const hw = BareMetalHw.ops();
    const now_ms: u32 = @as(*const volatile u32, &g_uptime_ms).*;
    _ = g_m33_ctrl.onZeroCrossIsr(now_us, now_ms, hw);
    m33.ra8d2_hw.clearIcuIrFlag(0);
}

/// NVIC IRQ1: Optional 24 V BLDC pump tachometer capture interrupt on `P113`.
pub fn ra8_m33_tach_irq_handler() callconv(.c) void {
    const now_us = readMonotonicUs();
    g_m33_ctrl.onTachPulseIsr(now_us);
    m33.ra8d2_hw.clearIcuIrFlag(1);
}

fn resetHandler() callconv(.c) noreturn {
    if (is_freestanding) {
        m33.ra8d2_hw.enableFpu();
        m33.ra8d2_hw.setMspLim(@intFromPtr(&_stack_limit));
        m33.ra8d2_hw.setVtor(@intFromPtr(&g_cpu1_vectors));

        // Copy `.data` from MRAM_CPU1 into SRAM_CPU1.
        var data_dst: [*]volatile u32 = @ptrCast(&g_ra8_cpu1_data_start);
        const data_end: [*]volatile u32 = @ptrCast(&g_ra8_cpu1_data_end);
        var data_src: [*]const u32 = @ptrCast(&g_ra8_cpu1_data_load);
        while (@intFromPtr(data_dst) < @intFromPtr(data_end)) : ({
            data_dst += 1;
            data_src += 1;
        }) {
            data_dst[0] = data_src[0];
        }

        // Zero `.bss` in SRAM_CPU1.
        var bss_ptr: [*]volatile u32 = @ptrCast(&g_ra8_cpu1_bss_start);
        const bss_end: [*]volatile u32 = @ptrCast(&g_ra8_cpu1_bss_end);
        while (@intFromPtr(bss_ptr) < @intFromPtr(bss_end)) : (bss_ptr += 1) {
            bss_ptr[0] = 0;
        }

        // Hardware peripheral bring-up via `ra8_hal`, `fw_drv_ext`, `fw_wdt_supervisor`.
        m33.ra8d2_hw.ungateCpu1Peripherals();
        m33.ra8d2_hw.initCpu1Pinmux();
        m33.ra8d2_hw.portClearAllActuators();

        m33.ra8d2_hw.poeg0Init(true);
        m33.ra8d2_hw.gpt0InitPoegLinked();
        m33.ra8d2_hw.gpt3InitBldcPwm(10_000);
        m33.ra8d2_hw.adcBInit();
        g_diag_rtd_cfg_readback = m33.ra8d2_hw.spi0InitMax31865();
        m33.ra8d2_hw.rtcInit();

        m33.ra8d2_hw.configureIrqPin(0, 2, true); // IRQ0 both edges + digital filter
        m33.ra8d2_hw.configureIrqPin(1, 1, true); // IRQ1 rising edge + digital filter
        m33.ra8d2_hw.routeEventToCpu1(0, m33.ra8d2_hw.IcuEvent.irq0_zcd);
        m33.ra8d2_hw.routeEventToCpu1(1, m33.ra8d2_hw.IcuEvent.irq1_tach);

        g_mram_schedule = m33.ra8d2_hw.mramNvsLoadSchedule(&g_mram_nvs_slots[0], &g_mram_nvs_slots[1]);

        g_m33_ctrl = m33.EspressoM33Controller.init(.{
            .use_wdt_supervisor = true,
            .safety_cfg = calibrated_safety_cfg,
        }, g_mram_schedule, 0, 1);
        g_m33_ctrl.attachSharedIpcMemory(&g_m33_ipc);

        const hw = BareMetalHw.ops();
        g_m33_ctrl.start(hw, &g_m33_ipc.mailbox);

        m33.ra8d2_hw.watchdogsInit();
        m33.ra8d2_hw.sysTickInit(m33.ra8d2_hw.m33_systick_1ms_reload);
        asm volatile ("cpsie i" ::: .{ .memory = true });

        var last_tick_ms: u32 = 0;
        var diag_div: u8 = 0;
        while (true) {
            const now_ms: u32 = @as(*const volatile u32, &g_uptime_ms).*;
            if ((now_ms -% last_tick_ms) >= g_m33_ctrl.cfg.control_tick_ms) {
                last_tick_ms = now_ms;
                const pm = m33.ra8d2_hw.irqDisable();
                const tick_ms: u32 = @as(*const volatile u32, &g_uptime_ms).*;
                const tick_us: u32 = readMonotonicUs();
                _ = g_m33_ctrl.stepControlTick(tick_ms, tick_us, hw, &g_m33_ipc.mailbox);
                m33.ra8d2_hw.irqRestore(pm);

                diag_div +%= 1;
                if (diag_div >= 20) {
                    diag_div = 0;
                    g_diag_hv_en_high = m33.ra8d2_hw.portReadHvEnSense();
                    g_diag_vref_5v_adc = m33.ra8d2_hw.adcBReadChannel(1);
                    g_diag_board_ntc_adc = m33.ra8d2_hw.adcBReadChannel(2);
                }
            }
            asm volatile ("wfi");
        }
    }
    unreachable;
}

/// Expanded 48-entry Cortex-M33 vector table: 16 core exceptions + 32 NVIC IRQ slots.
const g_cpu1_vectors: [48]VectorEntry = if (is_freestanding) blk: {
    var vecs: [48]VectorEntry = @splat(@as(VectorEntry, @ptrCast(&defaultIrqHandler)));
    vecs[0] = @ptrCast(&_stack_top);
    vecs[1] = @ptrCast(&resetHandler);
    vecs[2] = @ptrCast(&faultLoop); // NMI
    vecs[3] = @ptrCast(&faultLoop); // HardFault
    vecs[4] = @ptrCast(&faultLoop); // MemManage
    vecs[5] = @ptrCast(&faultLoop); // BusFault
    vecs[6] = @ptrCast(&faultLoop); // UsageFault
    vecs[7] = @ptrCast(&faultLoop); // SecureFault
    vecs[8] = null;
    vecs[9] = null;
    vecs[10] = null;
    vecs[11] = @ptrCast(&faultLoop); // SVCall
    vecs[12] = @ptrCast(&faultLoop); // DebugMonitor
    vecs[13] = null;
    vecs[14] = @ptrCast(&faultLoop); // PendSV
    vecs[15] = @ptrCast(&systickHandler); // SysTick
    vecs[16] = @ptrCast(&ra8_m33_zcd_irq_handler); // NVIC IRQ0: P105/IRQ0 H11AA1 ZCD
    vecs[17] = @ptrCast(&ra8_m33_tach_irq_handler); // NVIC IRQ1: P113 BLDC tach capture
    break :blk vecs;
} else @splat(null);

comptime {
    if (is_freestanding) {
        @export(&resetHandler, .{ .name = "_start" });
        @export(&g_cpu1_vectors, .{ .name = "g_cpu1_vectors", .section = ".cpu1_vectors" });
        @export(&g_m33_ipc, .{ .name = "g_m33_mailbox", .section = ".ipc_mailbox" });
        @export(&g_mram_nvs_slots, .{ .name = "g_mram_nvs_slots", .section = ".mram_nvs" });
    }
}

test "CPU1 M33 safety core aligns shared-SRAM IPC base, uses calibrated 1.10 kg limits, and defaults to safe state" {
    try std.testing.expectEqual(@as(u32, 0x2218_0000), board.linker_contract.ipc_mailbox_base);
    try std.testing.expectEqual(@as(usize, board.linker_contract.ipc_mailbox_base), m33.ra8d2_hw.Ra8d2Base.shared_sram);
    try std.testing.expectEqual(@as(usize, board.linker_contract.ipc_mailbox_base), m33.ipc.shared_sram_base_addr);
    try std.testing.expectEqual(@as(f32, 105.0), calibrated_safety_cfg.max_brew_boiler_c);
    try std.testing.expectEqual(@as(f32, 150.0), calibrated_safety_cfg.max_steam_boiler_c);
    try std.testing.expectEqual(@as(f32, 152.0), calibrated_safety_cfg.abs_max_boiler_c);
    try std.testing.expect(calibrated_safety_cfg.abs_max_boiler_c < board.gaggia_e24.profile.series_thermostat_c);
    try std.testing.expect(calibrated_safety_cfg.max_steam_boiler_c <= 150.0);
    try std.testing.expect(calibrated_safety_cfg.dry_fire_rate_c_per_s <= 3.0);
    try std.testing.expectApproxEqAbs(@as(f32, 2.4), calibrated_safety_cfg.dry_fire_rate_c_per_s, 1e-6);
    try std.testing.expectEqual(@as(usize, 48), g_cpu1_vectors.len);

    var mb = m33.ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{
        .use_wdt_supervisor = false,
        .safety_cfg = calibrated_safety_cfg,
    }, .{}, 0, 1);
    const hw = BareMetalHw.ops();
    ctrl.start(hw, &mb);
    try std.testing.expectEqual(m33.ipc.MachineMode.standby, ctrl.mode);
    try std.testing.expect(!g_last_outputs.safety_relay_closed);
    try std.testing.expect(!g_last_outputs.boiler_ssr_on);
    try std.testing.expect(!g_last_outputs.ulka_triac_on);
    try std.testing.expect(!g_last_outputs.solenoid_open);
}
