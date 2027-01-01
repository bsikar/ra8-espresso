//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8D2 CPU1 (Cortex-M33 @ 250 MHz) zero-heap freestanding safety & AC-control core.
//! Physically isolated from Cortex-M85 UI/networking; owns:
//!   - ARMv8-M FPU (`CPACR`), `VTOR`, `MSPLIM`, `MSTPCR` ungating, and `PFS` pinmux
//!   - Atomic `PORT1.PCNTR3` (POSR/PORR) actuator & WDI updates + PRIMASK ISR locking
//!   - H11AA1 120 Hz zero-cross NVIC IRQ0 (`P105`) with hardware sub-ms microsecond clock
//!   - MAX31865 PT1000 RTD (`SPI0` Controller Mode 3 + `0x80 -> 0xC2` POR init) & `ADC_B`
//!     calibrated pressure (`AN000`), `VREF_5V_DIV` (`AN001`), and `BOARD_NTC` (`AN002`)
//!   - Dry-contact Brew/Steam/Power switches with IEC 60335-1 OFF->ON edge-arming
//!   - VBATT 32.768 kHz RTC init/read/write + ping-pong `MRAM_NVS` wake schedule persistence
//!   - Hard 60 s shot timeout, calibrated 1.10 kg brass dry-fire latch, M85 fallback
//!   - `POEG0` (`PIDE` on `P100/GTETRGA`) + `GPT0`/`GPT3 B` + `IWDT` + `WDT1` + `TPS3823`
//!   - Lock-free shared-SRAM IPC mailbox at `SRAM_IPC` (`0x2218_0000`)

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
        const st: *const volatile m33.ra8d2_hw.SysTickRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.systick);
        const raw_us = m33.ra8d2_hw.mmioReadMonotonicUs(&g_uptime_ms, st);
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
            m33.ra8d2_hw.mmioGpt3SetBldcDuty(m33.ra8d2_hw.Ra8d2Base.gpt, out.bldc_pwm_permille);
        }
    }

    fn refreshIwdt(_: *anyopaque) void {
        if (is_freestanding) {
            const iwdt: *volatile m33.ra8d2_hw.IwdtRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.iwdt);
            const wdt1: *volatile m33.ra8d2_hw.Wdt1Regs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.wdt1);
            m33.ra8d2_hw.mmioIwdtRefresh(iwdt);
            m33.ra8d2_hw.mmioWdt1Refresh(wdt1);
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

    fn writeRtc(_: *anyopaque, dt: m33.rtc_schedule.RtcDatetime) void {
        if (is_freestanding) {
            const rtc_regs: *volatile m33.ra8d2_hw.RtcRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.rtc_base);
            m33.ra8d2_hw.mmioRtcWriteDatetime(rtc_regs, dt);
        }
    }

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
        if (is_freestanding) {
            const slot_a: *volatile m33.rtc_schedule.MramScheduleRecord = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.mram_nvs_slot_a);
            const slot_b: *volatile m33.rtc_schedule.MramScheduleRecord = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.mram_nvs_slot_b);
            _ = m33.ra8d2_hw.mramNvsCommitSchedule(m33.ra8d2_hw.Ra8d2Base.mrms_code, slot_a, slot_b, rec);
        }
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

/// Hard safety fault trap for all Cortex-M33 CPU exceptions (NMI/HardFault/BusFault/
/// MemManage/UsageFault/SecureFault):
///   1. Immediately masks all interrupts (`cpsid i`)
///   2. Atomically clears all mains actuator outputs (`PORT1.PCNTR3` PORR on `P101..P104`)
///   3. Zeros `GPT3 B` BLDC PWM and asserts `POEG0.SSF`
///   4. Halts in `wfi` so external `TPS3823` and `IWDT` unconditionally drop `HV_EN`.
fn faultLoop() callconv(.c) noreturn {
    if (is_freestanding) {
        asm volatile ("cpsid i" ::: .{ .memory = true });
        const port1: *volatile m33.ra8d2_hw.PortRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.port1);
        m33.ra8d2_hw.mmioPortClearAllActuators(port1);
        m33.ra8d2_hw.mmioGpt3SetBldcDuty(m33.ra8d2_hw.Ra8d2Base.gpt, 0);
        const poeg: *volatile m33.ra8d2_hw.PoegRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.poeg0);
        m33.ra8d2_hw.mmioPoegAssertShutoff(poeg);
        m33.ra8d2_hw.dsb();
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

/// Exported H11AA1 120 Hz zero-cross external IRQ0 handler (NVIC slot 0, O(1), zero heap).
pub export fn ra8_m33_zcd_irq_handler() callconv(.c) void {
    m33.ra8d2_hw.mmioIcuClearIrFlag(0);
    const now_ms: u32 = @as(*const volatile u32, &g_uptime_ms).*;
    const now_us: u32 = readMonotonicUs();
    _ = g_m33_ctrl.onZeroCrossIsr(now_us, now_ms, BareMetalHw.ops());
}

/// Exported BLDC pump tachometer pulse capture IRQ handler (NVIC slot 1, `P113`).
pub export fn ra8_m33_tach_irq_handler() callconv(.c) void {
    m33.ra8d2_hw.mmioIcuClearIrFlag(1);
    g_m33_ctrl.onTachPulseIsr(readMonotonicUs());
}

fn resetHandler() callconv(.c) noreturn {
    if (is_freestanding) {
        // 1. Mask IRQs & guarantee all mains actuators are OFF before touching RAM.
        asm volatile ("cpsid i" ::: .{ .memory = true });
        const port1: *volatile m33.ra8d2_hw.PortRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.port1);
        m33.ra8d2_hw.mmioPortConfigureOutputs(port1, m33.ra8d2_hw.port1_output_pdr_mask);
        m33.ra8d2_hw.mmioPortClearAllActuators(port1);

        // 2. Enable Cortex-M33 FPU, hardware stack limit (MSPLIM), and VTOR.
        m33.ra8d2_hw.mmioEnableFpu();
        m33.ra8d2_hw.mmioSetMspLim(@intFromPtr(&_stack_limit));
        m33.ra8d2_hw.mmioSetVtor(@intFromPtr(&g_cpu1_vectors));

        // 3. Zero .bss and copy .data from MRAM_CPU1 to SRAM_CPU1.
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

        // 4. Un-gate peripherals (MSTPCR) and configure PFS pinmux.
        const mstp: *volatile m33.ra8d2_hw.MstpRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.mstp);
        m33.ra8d2_hw.mmioMstpUngateCpu1(mstp);
        m33.ra8d2_hw.mmioPinmuxInitCpu1();
        m33.ra8d2_hw.mmioPortConfigureOutputs(port1, m33.ra8d2_hw.port1_output_pdr_mask);
        m33.ra8d2_hw.mmioPortClearAllActuators(port1);

        // 5. Initialize POEG0 (PIDE + active-low INV on P100/GTETRGA), GPT0 POEG link, GPT3 B BLDC PWM.
        const poeg0: *volatile m33.ra8d2_hw.PoegRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.poeg0);
        m33.ra8d2_hw.mmioPoegInit(poeg0, true);
        m33.ra8d2_hw.mmioGpt0InitPoegLinked(m33.ra8d2_hw.Ra8d2Base.gpt);
        m33.ra8d2_hw.mmioGpt3InitBldcPwm(m33.ra8d2_hw.Ra8d2Base.gpt, 1000);

        // 6. Initialize SPI0 Controller Mode 3 and transmit MAX31865 POR config (0x80 -> 0xC2).
        const spi0: *volatile m33.ra8d2_hw.SpiBRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.spi0);
        const port7: *volatile m33.ra8d2_hw.PortRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.port7);
        m33.ra8d2_hw.mmioSpi0Init(spi0, port7);
        const cfg_frame = m33.sensors.buildMax31865ConfigFrame(.{}, true);
        g_diag_rtd_cfg_readback = m33.ra8d2_hw.mmioSpi0InitMax31865(spi0, port7, cfg_frame[1]);

        // 7. Initialize ADC_B (clock + self-calibration) and sample diagnostic channels.
        m33.ra8d2_hw.mmioAdcBInit(m33.ra8d2_hw.Ra8d2Base.adc_b);
        g_diag_vref_5v_adc = m33.ra8d2_hw.mmioAdcBScanVref5vDiv(m33.ra8d2_hw.Ra8d2Base.adc_b);
        g_diag_board_ntc_adc = m33.ra8d2_hw.mmioAdcBScanBoardNtc(m33.ra8d2_hw.Ra8d2Base.adc_b);

        // 8. Initialize VBATT RTC (SOSC / 24h / START) and AGT0 free-running timer.
        const rtc_regs: *volatile m33.ra8d2_hw.RtcRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.rtc_base);
        m33.ra8d2_hw.mmioRtcInit(rtc_regs);
        const agt0: *volatile m33.ra8d2_hw.AgtRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.agt0);
        m33.ra8d2_hw.mmioAgt0Init(agt0);

        // 9. Route external ICU IRQs (P105/IRQ0 both-edges -> NVIC 0; P113 tach -> NVIC 1).
        m33.ra8d2_hw.mmioIcuConfigureIrqPin(0, 2, true); // IRQ0 both edges + digital filter
        m33.ra8d2_hw.mmioIcuConfigureIrqPin(1, 1, true); // IRQ1 rising edge + digital filter
        m33.ra8d2_hw.mmioIcuRouteEventToCpu1(0, m33.ra8d2_hw.IcuEvent.irq0_zcd);
        m33.ra8d2_hw.mmioIcuRouteEventToCpu1(1, m33.ra8d2_hw.IcuEvent.irq1_tach);

        // 10. Load CRC32-sealed schedule from MRAM_NVS ping-pong slots and init safety controller.
        const nvs_a: *const volatile m33.rtc_schedule.MramScheduleRecord = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.mram_nvs_slot_a);
        const nvs_b: *const volatile m33.rtc_schedule.MramScheduleRecord = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.mram_nvs_slot_b);
        g_mram_schedule = m33.ra8d2_hw.mramNvsLoadSchedule(nvs_a, nvs_b);

        const hw = BareMetalHw.ops();
        g_m33_ctrl = m33.EspressoM33Controller.init(.{
            .safety_cfg = calibrated_safety_cfg,
        }, g_mram_schedule, 0, 1);
        g_m33_ctrl.attachSharedIpcMemory(&g_m33_ipc);
        g_m33_ctrl.start(hw, &g_m33_ipc.mailbox);

        // 11. Initialize IWDT, WDT1, and 1 ms SysTick, then unmask interrupts.
        const iwdt: *volatile m33.ra8d2_hw.IwdtRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.iwdt);
        const wdt1: *volatile m33.ra8d2_hw.Wdt1Regs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.wdt1);
        m33.ra8d2_hw.mmioIwdtInit(iwdt);
        m33.ra8d2_hw.mmioWdt1Init(wdt1);

        const systick: *volatile m33.ra8d2_hw.SysTickRegs = @ptrFromInt(m33.ra8d2_hw.Ra8d2Base.systick);
        m33.ra8d2_hw.mmioSysTickInit(systick, m33.ra8d2_hw.m33_systick_1ms_reload);
        asm volatile ("cpsie i" ::: .{ .memory = true });

        var last_tick_ms: u32 = 0;
        var diag_div: u8 = 0;
        while (true) {
            const now_ms: u32 = @as(*const volatile u32, &g_uptime_ms).*;
            if ((now_ms -% last_tick_ms) >= g_m33_ctrl.cfg.control_tick_ms) {
                last_tick_ms = now_ms;
                // Critical section guards AcActuatorEngine, WdtSupervisor, and timestamps
                // against preemption by the 120 Hz ZCD ISR (eliminates stale overwrite & wrap races).
                const pm = m33.ra8d2_hw.mmioIrqDisable();
                const tick_ms: u32 = @as(*const volatile u32, &g_uptime_ms).*;
                const tick_us: u32 = readMonotonicUs();
                _ = g_m33_ctrl.stepControlTick(tick_ms, tick_us, hw, &g_m33_ipc.mailbox);
                m33.ra8d2_hw.mmioIrqRestore(pm);

                diag_div +%= 1;
                if (diag_div >= 20) {
                    diag_div = 0;
                    g_diag_hv_en_high = m33.ra8d2_hw.mmioPortReadHvEnSense(port1);
                    g_diag_vref_5v_adc = m33.ra8d2_hw.mmioAdcBScanVref5vDiv(m33.ra8d2_hw.Ra8d2Base.adc_b);
                    g_diag_board_ntc_adc = m33.ra8d2_hw.mmioAdcBScanBoardNtc(m33.ra8d2_hw.Ra8d2Base.adc_b);
                }
            }
            asm volatile ("wfi");
        }
    }
    unreachable;
}

/// Expanded 48-entry Cortex-M33 vector table: 16 core exceptions + 32 NVIC IRQ slots.
///   - NVIC IRQ0 (vector 16): H11AA1 120 Hz AC zero-cross (`P105/IRQ0`)
///   - NVIC IRQ1 (vector 17): Optional BLDC pump tachometer capture (`P113`)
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
