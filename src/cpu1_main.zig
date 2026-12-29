//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8D2 CPU1 (Cortex-M33 @ 250 MHz) zero-heap freestanding safety & AC-control core.
//! Physically isolated from Cortex-M85 UI/networking; owns:
//!   - H11AA1 120 Hz zero-cross ISR & full-cycle Bresenham SSR/ULKA PSM
//!   - MAX31865 PT1000 RTD & ADC_B 0-16 bar ratiometric pressure sampling
//!   - Dry-contact Brew/Steam/Power switches with IEC 60335-1 OFF->ON edge-arming
//!   - VBATT 32.768 kHz RTC wake schedule + 16 A safety relay Standby cutoff
//!   - Hard 60 s shot timeout, dT/dt dry-fire latch, M85 hang House Default fallback
//!   - POEG + IWDT + WdtSupervisor feeding external TPS3823 HV_EN watchdog rail
//!   - Lock-free shared-SRAM IPC mailbox at `SRAM_IPC` (`0x2218_0000`)

const builtin = @import("builtin");
const std = @import("std");
const board = @import("board");
const m33 = @import("m33");

pub const is_freestanding = builtin.target.os.tag == .freestanding;

const VectorEntry = ?*const anyopaque;

extern const _stack_top: u8;
extern var g_ra8_cpu1_data_start: u32;
extern var g_ra8_cpu1_data_end: u32;
extern const g_ra8_cpu1_data_load: u32;
extern var g_ra8_cpu1_bss_start: u32;
extern var g_ra8_cpu1_bss_end: u32;

/// Lock-free M33 <-> M85 shared-SRAM mailbox placed in `.ipc_mailbox` (`0x2218_0000`).
var g_m33_mailbox: m33.ipc.SharedMailbox = .{};

/// Zero-heap static M33 safety controller instance.
var g_m33_ctrl: m33.EspressoM33Controller = .{};

/// Monotonic 1 ms tick counter incremented by SysTick ISR.
var g_uptime_ms: u32 = 0;

/// Last hardware actuator state applied on Cortex-M33.
var g_last_outputs: m33.ac_zero_cross.ActuatorOutputs = .{};

/// Last persisted MRAM schedule mirror (updated on schedule write).
var g_mram_schedule: m33.rtc_schedule.MramScheduleRecord = .{};

const BareMetalHw = struct {
    fn readMax31865(_: *anyopaque) m33.ra8d2_hw.Max31865Raw {
        if (is_freestanding) {
            const spi0: *volatile m33.ra8d2_hw.SpiBRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.spi0);
            const port7: *volatile m33.ra8d2_hw.PortRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.port7);
            return m33.ra8d2_hw.mmioSpi0ReadMax31865(spi0, port7);
        }
        // Host unit test fallback: safe fault-flagged default prevents blind heating.
        return .{ .rtd_msb = 0xFF, .rtd_lsb = 0xFE, .fault_reg = m33.sensors.Max31865FaultBits.rtd_high_thresh, .spi_ok = false };
    }

    fn readPressureAdc(_: *anyopaque) u16 {
        if (is_freestanding) {
            return m33.ra8d2_hw.mmioAdcBScanPressure(m33.ra8d2_hw.Ra8d2Base.adc_b);
        }
        return 0;
    }

    fn readSwitches(_: *anyopaque) m33.switches.RawSwitchLevels {
        if (is_freestanding) {
            const port0: *const volatile m33.ra8d2_hw.PortRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.port0);
            return m33.ra8d2_hw.mmioPortReadSwitches(port0);
        }
        return .{ .power = false, .brew = false, .steam = false };
    }

    fn applyActuators(_: *anyopaque, out: m33.ac_zero_cross.ActuatorOutputs) void {
        const ptr: *volatile m33.ac_zero_cross.ActuatorOutputs = &g_last_outputs;
        ptr.* = out;
        if (is_freestanding) {
            const port1: *volatile m33.ra8d2_hw.PortRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.port1);
            m33.ra8d2_hw.mmioPortApplyActuators(port1, out);
        }
    }

    fn refreshIwdt(_: *anyopaque) void {
        if (is_freestanding) {
            const regs: *volatile m33.ra8d2_hw.IwdtRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.iwdt);
            m33.ra8d2_hw.mmioIwdtRefresh(regs);
        }
    }

    fn strobeTps3823Wdi(_: *anyopaque) void {
        if (is_freestanding) {
            const port1: *volatile m33.ra8d2_hw.PortRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.port1);
            m33.ra8d2_hw.mmioPortToggleOutputPin(port1, m33.ra8d2_hw.PinBits.p1_wdt_heartbeat_out);
        }
    }

    fn setPoegShutoff(_: *anyopaque, shutoff: bool) void {
        if (is_freestanding) {
            const poeg: *volatile m33.ra8d2_hw.PoegRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.poeg0);
            if (shutoff) {
                m33.ra8d2_hw.mmioPoegAssertShutoff(poeg);
            } else {
                m33.ra8d2_hw.mmioPoegClearShutoff(poeg);
            }
        }
    }

    fn readRtc(_: *anyopaque) m33.rtc_schedule.RtcDatetime {
        if (is_freestanding) {
            const rtc_regs: *const volatile m33.ra8d2_hw.RtcRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.rtc_base);
            return m33.ra8d2_hw.mmioRtcReadDatetime(rtc_regs);
        }
        return .{};
    }

    fn writeRtc(_: *anyopaque, _: m33.rtc_schedule.RtcDatetime) void {}

    fn programRtcAlarm(_: *anyopaque, alarm: ?m33.rtc_schedule.NextAlarm) void {
        if (is_freestanding) {
            if (alarm) |a| {
                const rtc_regs: *volatile m33.ra8d2_hw.RtcRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.rtc_base);
                m33.ra8d2_hw.mmioRtcProgramAlarm(rtc_regs, a);
            }
        }
    }

    fn saveMramSchedule(_: *anyopaque, rec: m33.rtc_schedule.MramScheduleRecord) void {
        g_mram_schedule = rec;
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

fn faultLoop() callconv(.c) noreturn {
    if (is_freestanding) {
        const poeg: *volatile m33.ra8d2_hw.PoegRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.poeg0);
        m33.ra8d2_hw.mmioPoegAssertShutoff(poeg);
    }
    while (true) {
        if (is_freestanding) {
            asm volatile ("wfi");
        }
    }
}

fn systickHandler() callconv(.c) void {
    const ptr: *volatile u32 = &g_uptime_ms;
    ptr.* = ptr.* +% 1;
}

/// Exported H11AA1 120 Hz zero-cross external IRQ handler (O(1), zero heap).
pub export fn ra8_m33_zcd_irq_handler() callconv(.c) void {
    const now_ms: u32 = @as(*const volatile u32, &g_uptime_ms).*;
    const now_us: u32 = now_ms *% 1000;
    _ = g_m33_ctrl.onZeroCrossIsr(now_us, now_ms, BareMetalHw.ops());
}

fn resetHandler() callconv(.c) noreturn {
    if (is_freestanding) {
        var bss_ptr: [*]volatile u32 = @ptrCast(&g_ra8_cpu1_bss_start);
        const bss_end: [*]volatile u32 = @ptrCast(&g_ra8_cpu1_bss_end);
        while (@intFromPtr(bss_ptr) < @intFromPtr(bss_end)) : (bss_ptr += 1) {
            bss_ptr[0] = 0;
        }
        var data_ptr: [*]volatile u32 = @ptrCast(&g_ra8_cpu1_data_start);
        const data_end: [*]volatile u32 = @ptrCast(&g_ra8_cpu1_data_end);
        var load_ptr: [*]const u32 = @ptrCast(&g_ra8_cpu1_data_load);
        while (@intFromPtr(data_ptr) < @intFromPtr(data_end)) : ({
            data_ptr += 1;
            load_ptr += 1;
        }) {
            data_ptr[0] = load_ptr[0];
        }

        const systick: *volatile m33.ra8d2_hw.SysTickRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.systick);
        m33.ra8d2_hw.mmioSysTickInit(systick, m33.ra8d2_hw.m33_systick_1ms_reload);

        const hw = BareMetalHw.ops();
        g_m33_ctrl = m33.EspressoM33Controller.init(.{}, g_mram_schedule, 0, 1);
        g_m33_ctrl.start(hw, &g_m33_mailbox);

        var last_tick_ms: u32 = 0;
        while (true) {
            const now_ms: u32 = @as(*const volatile u32, &g_uptime_ms).*;
            if ((now_ms -% last_tick_ms) >= g_m33_ctrl.cfg.control_tick_ms) {
                last_tick_ms = now_ms;
                _ = g_m33_ctrl.stepControlTick(now_ms, now_ms *% 1000, hw, &g_m33_mailbox);
            }
            asm volatile ("wfi");
        }
    }
    unreachable;
}

const g_cpu1_vectors: [16]VectorEntry = if (is_freestanding) .{
    @ptrCast(&_stack_top),
    @ptrCast(&resetHandler),
    @ptrCast(&faultLoop), // NMI
    @ptrCast(&faultLoop), // HardFault
    @ptrCast(&faultLoop), // MemManage
    @ptrCast(&faultLoop), // BusFault
    @ptrCast(&faultLoop), // UsageFault
    @ptrCast(&faultLoop), // SecureFault
    null,
    null,
    null,
    @ptrCast(&faultLoop), // SVCall
    @ptrCast(&faultLoop), // DebugMonitor
    null,
    @ptrCast(&faultLoop), // PendSV
    @ptrCast(&systickHandler), // SysTick
} else .{ null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null };

comptime {
    if (is_freestanding) {
        @export(&resetHandler, .{ .name = "_start" });
        @export(&g_cpu1_vectors, .{ .name = "g_cpu1_vectors", .section = ".cpu1_vectors" });
        @export(&g_m33_mailbox, .{ .name = "g_m33_mailbox", .section = ".ipc_mailbox" });
    }
}

test "CPU1 M33 safety core aligns shared-SRAM IPC base and defaults to safe state" {
    try std.testing.expectEqual(@as(u32, 0x2218_0000), board.linker_contract.ipc_mailbox_base);
    try std.testing.expectEqual(@as(usize, board.linker_contract.ipc_mailbox_base), m33.ra8d2_hw.Ra8d2Base.shared_sram);
    try std.testing.expectEqual(@as(usize, board.linker_contract.ipc_mailbox_base), m33.ipc.shared_sram_base_addr);
    var mb = m33.ipc.SharedMailbox{};
    var ctrl = m33.EspressoM33Controller.init(.{ .use_wdt_supervisor = false }, .{}, 0, 1);
    const hw = BareMetalHw.ops();
    ctrl.start(hw, &mb);
    try std.testing.expectEqual(m33.ipc.MachineMode.standby, ctrl.mode);
    try std.testing.expect(!g_last_outputs.safety_relay_closed);
    try std.testing.expect(!g_last_outputs.boiler_ssr_on);
    try std.testing.expect(!g_last_outputs.ulka_triac_on);
    try std.testing.expect(!g_last_outputs.solenoid_open);
}
