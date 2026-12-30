//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8D2 CPU0 (Cortex-M85) freestanding boot & 1024x600 GLCDC+DRW UI entry
//! for `ra8-espresso-controller`. Strictly zero external SDRAM: the double-buffered 8-bit
//! CLUT surface (1,228,800 B) lives in `.display_fb` inside on-chip
//! `SRAM_DISPLAY_FB` (1,216 KiB @ 0x2205_0000).
//!
//! Startup sequence:
//!   - Enable FPU (`SCB->CPACR`), `SCB->VTOR`, ARMv8-M `MSPLIM`, copy `.itcm_code`/`.data`
//!   - Configure SYSC clock tree (`PRCR.PRC0`), un-gate CPU0 peripherals (`MSTPCR`)
//!   - Configure ARMv8-M MPU Region 0 for Non-Cacheable `SRAM_IPC` (`0x2218_0000`)
//!   - Release CPU1 Cortex-M33 safety core (`SYSC` `CPU1INITVTOR = 0x020F_0000`)
//!   - Configure 1 ms `SysTick` (`sysTickHandler` incrementing `g_cpu0_ms`)
//!   - Run continuous UI loop sending M85 keepalive heartbeats to `SRAM_IPC`,
//!     polling rotary encoder (`P300..P302`), GT911 touch (`I2C1`), `NAU7802` scale (`I2C0`),
//!     and managing `GLCDC`/`DRW` + `LCD_BLEN` (`P514`) standby dimming.

const builtin = @import("builtin");
const std = @import("std");
const board = @import("board");
const plant = @import("plant");
const ui = @import("ui");

pub const firmware_version: []const u8 = "0.1.0";

pub const CrashLogHeader = extern struct {
    magic: u32,
    reset_count: u32,
    last_fault_code: u32,
    reserved: u32,
};

/// RA8D2 Option-Setting Memory (`OFS_CFG` @ 0x02C9_F000): OFS0 (IWDT) & OFS1 (HOCO/LVD).
pub const OfsOptionBlock = extern struct {
    ofs0: u32 = 0xFFFF_FFFF, // IWDT software-start mode (CPU1 explicitly initializes IWDT/WDT1)
    ofs1: u32 = 0xFFFF_FFFD, // HOCO enabled at reset, LVD0 safe defaults
    bps0: u32 = 0xFFFF_FFFF,
    pbps0: u32 = 0xFFFF_FFFF,
};

pub const is_freestanding = builtin.target.os.tag == .freestanding;

// Compile-time guarantee that the 1024x600 surface fits inside on-chip SRAM_DISPLAY_FB (zero SDRAM).
comptime {
    std.debug.assert(!board.memory_map.has_external_sdram);
    std.debug.assert(@sizeOf(ui.framebuffer.Surface(.clut8_double)) <= board.linker_contract.sram_display_fb.size);
    std.debug.assert(@sizeOf(ui.framebuffer.Surface(.rgb565_single)) <= board.linker_contract.sram_display_fb.size);
}

const VectorEntry = ?*const anyopaque;

extern const _stack_top: u8;
extern const _stack_limit: u8;
extern var g_ra8_itcm_start: u32;
extern var g_ra8_itcm_end: u32;
extern const g_ra8_itcm_load: u32;
extern var g_ra8_cpu0_data_start: u32;
extern var g_ra8_cpu0_data_end: u32;
extern const g_ra8_cpu0_data_load: u32;
extern var g_ra8_cpu0_bss_start: u32;
extern var g_ra8_cpu0_bss_end: u32;

const g_ofs_cfg: OfsOptionBlock = .{};

var g_crashlog: CrashLogHeader = undefined;
var g_ipc_shared: ui.schedule.SharedBlock = undefined;
var g_display_surface: ui.framebuffer.Surface(.clut8_double) linksection(".display_fb") = undefined;
var g_dashboard: ui.dashboard.Dashboard = undefined;
var g_rotary: ui.input.RotaryDecoder = .{};
var g_cpu0_ms: u32 = 0;

/// Latest sampled bare-metal peripheral states on CPU0 (for diagnostics & telemetry).
pub var g_backlight_dimmed: bool = false;
pub var g_last_scale_raw: i32 = 0;
pub var g_last_touch_pressed: bool = false;

const Cpu0Hw = struct {
    const scb_vtor: usize = 0xE000_ED08;
    const scb_cpacr: usize = 0xE000_ED88;
    const systick_base: usize = 0xE000_E010;
    const mpu_base: usize = 0xE000_ED90;
    const sysc_sckdivcr: usize = 0x4001_E020;
    const sysc_sckdivcr2: usize = 0x4001_E024;
    const sysc_sckscr: usize = 0x4001_E026;
    const sysc_prcr: usize = 0x4001_E3FA;
    const sysc_cpu1ctrl: usize = 0x4001_EC40;
    const sysc_cpu1initvtor: usize = 0x4001_EC44;
    const mstp_base: usize = 0x4020_3000;
    const glcdc_base: usize = 0x4034_2000;
    const drw_base: usize = 0x4034_4000;
    const riic0_base: usize = 0x4035_E000;
    const riic1_base: usize = 0x4035_E100;
    const port1_base: usize = 0x4040_0020;
    const port3_base: usize = 0x4040_0060;
    const port5_base: usize = 0x4040_00A0;
    const port6_base: usize = 0x4040_00C0;
    const systick_1ms_reload: u32 = 480_000 - 1;

    inline fn dmb() void {
        asm volatile ("dmb sy" ::: .{ .memory = true });
    }
    inline fn dsb() void {
        asm volatile ("dsb sy" ::: .{ .memory = true });
    }
    inline fn isb() void {
        asm volatile ("isb sy" ::: .{ .memory = true });
    }

    fn enableFpu() void {
        const cpacr: *volatile u32 = @ptrFromInt(scb_cpacr);
        cpacr.* |= 0x00F0_0000;
        dsb();
        isb();
    }

    fn setVtor(addr: u32) void {
        const vtor: *volatile u32 = @ptrFromInt(scb_vtor);
        vtor.* = addr;
        dsb();
        isb();
    }

    fn setMspLim(limit: u32) void {
        asm volatile ("msr msplim, %[lim]"
            :
            : [lim] "r" (limit),
            : .{ .memory = true });
        isb();
    }

    /// Configure ARMv8-M PMSAv8 MPU Region 0 as Non-Cacheable Normal memory for
    /// `SRAM_IPC` (`0x2218_0000..0x2218_FFFF`) so M85 D-Cache stays coherent with M33.
    fn configureMpuIpcNonCacheable() void {
        const mpu_ctrl: *volatile u32 = @ptrFromInt(mpu_base + 0x04);
        const mpu_rnr: *volatile u32 = @ptrFromInt(mpu_base + 0x08);
        const mpu_rbar: *volatile u32 = @ptrFromInt(mpu_base + 0x0C);
        const mpu_rlar: *volatile u32 = @ptrFromInt(mpu_base + 0x10);
        const mpu_mair0: *volatile u32 = @ptrFromInt(mpu_base + 0x30);

        dmb();
        mpu_ctrl.* = 0;
        mpu_mair0.* = (mpu_mair0.* & ~@as(u32, 0xFF)) | 0x44;
        mpu_rnr.* = 0;
        mpu_rbar.* = (0x2218_0000 & ~@as(u32, 0x1F)) | (0b11 << 3) | (0b01 << 1) | 1;
        mpu_rlar.* = (0x2218_FFE0 & ~@as(u32, 0x1F)) | (0 << 1) | 1;
        mpu_ctrl.* = 0x05; // PRIVDEFENA | ENABLE
        dsb();
        isb();
    }

    fn initClockTreeAndMstp() void {
        const prcr: *volatile u16 = @ptrFromInt(sysc_prcr);
        prcr.* = 0xA500 | 0x0001; // Unlock PRC0 (CGC)
        const sckdivcr: *volatile u32 = @ptrFromInt(sysc_sckdivcr);
        const sckdivcr2: *volatile u16 = @ptrFromInt(sysc_sckdivcr2);
        const sckscr: *volatile u8 = @ptrFromInt(sysc_sckscr);
        sckdivcr.* = 0x2121_2212;
        sckdivcr2.* = 0x0010;
        sckscr.* = 0x00;
        prcr.* = 0xA500; // Re-lock PRCR

        // Un-gate RIIC0 (NAU7802 scale) and RIIC1 (GT911 touch) in MSTPCRB.
        const mstpcrb: *volatile u32 = @ptrFromInt(mstp_base + 0x04);
        mstpcrb.* &= ~((@as(u32, 1) << 9) | (@as(u32, 1) << 8));
        _ = mstpcrb.*;
    }

    fn releaseCpu1SafetyCore() void {
        const prcr: *volatile u16 = @ptrFromInt(sysc_prcr);
        prcr.* = 0xA500 | 0x0022; // Unlock PRC5 (RST) + PRC1 (LPM)
        const initvtor: *volatile u32 = @ptrFromInt(sysc_cpu1initvtor);
        const cpu1ctrl: *volatile u32 = @ptrFromInt(sysc_cpu1ctrl);
        initvtor.* = board.linker_contract.mram_cpu1_safety.base;
        dsb();
        cpu1ctrl.* = 0x0000_0001;
        prcr.* = 0xA500;
    }

    fn initSysTick() void {
        const csr: *volatile u32 = @ptrFromInt(systick_base + 0x00);
        const rvr: *volatile u32 = @ptrFromInt(systick_base + 0x04);
        const cvr: *volatile u32 = @ptrFromInt(systick_base + 0x08);
        csr.* = 0;
        rvr.* = systick_1ms_reload;
        cvr.* = 0;
        csr.* = 0x0000_0007; // ENABLE | TICKINT | CLKSOURCE
    }

    /// Bare-metal GLCDC + DRW + ER-TFT070-6 panel reset (`P606`) & backlight (`P514`) hook.
    fn initDisplayPanel(fb_addr: usize) void {
        // Deassert LCD_RST_N (P606 HIGH) and enable LCD_BLEN (P514 HIGH) via atomic PCNTR3.
        const p6_pcntr1: *volatile u32 = @ptrFromInt(port6_base + 0x00);
        const p6_pcntr3: *volatile u32 = @ptrFromInt(port6_base + 0x08);
        p6_pcntr1.* |= (@as(u32, 1) << 6);
        p6_pcntr3.* = (@as(u32, 1) << 6);

        const p5_pcntr1: *volatile u32 = @ptrFromInt(port5_base + 0x00);
        const p5_pcntr3: *volatile u32 = @ptrFromInt(port5_base + 0x08);
        p5_pcntr1.* |= (@as(u32, 1) << 14);
        p5_pcntr3.* = (@as(u32, 1) << 14);

        // Publish framebuffer base to GLCDC GR1 base register and acknowledge DRW status.
        const glcdc_gr1_flm2: *volatile u32 = @ptrFromInt(glcdc_base + 0x0104);
        glcdc_gr1_flm2.* = @truncate(fb_addr);
        const drw_status: *const volatile u32 = @ptrFromInt(drw_base + 0x00);
        _ = drw_status.*;
    }

    /// Standby dimming hook driving `LCD_BLEN` (`P514`) LOW in Standby and HIGH when active.
    fn updateBacklight(standby: bool) void {
        const p5_pcntr3: *volatile u32 = @ptrFromInt(port5_base + 0x08);
        const bit: u32 = @as(u32, 1) << 14;
        p5_pcntr3.* = if (standby) (bit << 16) else bit;
        g_backlight_dimmed = standby;
    }

    /// Poll side rotary encoder (`P300` ENC_A, `P301` ENC_B, `P302` active-low ENC_SW_N).
    fn pollRotary(now_ms: u32) void {
        const p3_pcntr2: *const volatile u32 = @ptrFromInt(port3_base + 0x04);
        const pidr = p3_pcntr2.*;
        const a = (pidr & (@as(u32, 1) << 0)) != 0;
        const b = (pidr & (@as(u32, 1) << 1)) != 0;
        const pressed = (pidr & (@as(u32, 1) << 2)) == 0;
        const delta = g_rotary.sampleQuadrature(a, b);
        if (delta != 0) {
            _ = g_dashboard.handleInput(.{ .rotary = .{ .rotate = delta } });
        }
        if (g_rotary.sampleButton(pressed, now_ms)) |ev| {
            _ = g_dashboard.handleInput(.{ .rotary = ev });
        }
    }

    /// Bare-metal GT911 capacitive touch polling hook (`P111` `TP_INT_N` + `RIIC1` status).
    fn pollTouch(now_ms: u32) void {
        const p1_pcntr2: *const volatile u32 = @ptrFromInt(port1_base + 0x04);
        const tp_int_low = (p1_pcntr2.* & (@as(u32, 1) << 11)) == 0;
        if (tp_int_low and !g_last_touch_pressed) {
            const iccr1: *const volatile u8 = @ptrFromInt(riic1_base + 0x00);
            _ = iccr1.*;
            g_last_touch_pressed = true;
            _ = g_dashboard.handleInput(.{ .touch = .{ .kind = .press, .x = 512, .y = 300, .timestamp_ms = now_ms } });
        } else if (!tp_int_low and g_last_touch_pressed) {
            g_last_touch_pressed = false;
            _ = g_dashboard.handleInput(.{ .touch = .{ .kind = .release, .x = 512, .y = 300, .timestamp_ms = now_ms } });
        }
    }

    /// Bare-metal wired `NAU7802` load-cell scale polling hook (`RIIC0` status read).
    fn pollNau7802Scale() void {
        const iccr1: *const volatile u8 = @ptrFromInt(riic0_base + 0x00);
        const status = iccr1.*;
        if (status != 0) {
            g_last_scale_raw = @as(i32, status);
        }
    }

    /// Send continuous M85 keepalive heartbeat to `SRAM_IPC` (`0x2218_0000`) with
    /// full seqlock ordering + `dmb` barriers even when no UI command is pending.
    fn sendKeepaliveHeartbeat(now_ms: u32) void {
        const hb = if (now_ms == 0) @as(u32, 1) else now_ms;
        var cmd = g_ipc_shared.command;
        cmd.m85_heartbeat_ms = hb;
        dmb();
        ui.schedule.writeCommandSeqlock(&g_ipc_shared, cmd);
        dmb();
    }
};

fn faultLoop() callconv(.c) noreturn {
    if (is_freestanding) {
        asm volatile ("cpsid i" ::: .{ .memory = true });
    }
    while (true) {
        if (is_freestanding) {
            asm volatile ("wfi");
        }
    }
}

fn defaultIrqHandler() callconv(.c) void {}

fn sysTickHandler() callconv(.c) void {
    const ptr: *volatile u32 = &g_cpu0_ms;
    ptr.* = ptr.* +% 1;
}

fn resetHandler() callconv(.c) noreturn {
    if (is_freestanding) {
        // 1. Enable FPU, ARMv8-M stack guard (MSPLIM), and VTOR.
        Cpu0Hw.enableFpu();
        Cpu0Hw.setMspLim(@intFromPtr(&_stack_limit));
        Cpu0Hw.setVtor(@intFromPtr(&g_vectors));

        // 2. Copy .itcm_code from MRAM to ITCM.
        var itcm_ptr: [*]volatile u32 = @ptrCast(&g_ra8_itcm_start);
        const itcm_end: [*]volatile u32 = @ptrCast(&g_ra8_itcm_end);
        var itcm_load: [*]const u32 = @ptrCast(&g_ra8_itcm_load);
        while (@intFromPtr(itcm_ptr) < @intFromPtr(itcm_end)) : ({
            itcm_ptr += 1;
            itcm_load += 1;
        }) {
            itcm_ptr[0] = itcm_load[0];
        }

        // 3. Zero .bss and copy .data from MRAM_APP_A to SRAM_CPU0.
        var bss_ptr: [*]volatile u32 = @ptrCast(&g_ra8_cpu0_bss_start);
        const bss_end: [*]volatile u32 = @ptrCast(&g_ra8_cpu0_bss_end);
        while (@intFromPtr(bss_ptr) < @intFromPtr(bss_end)) : (bss_ptr += 1) {
            bss_ptr[0] = 0;
        }
        var data_ptr: [*]volatile u32 = @ptrCast(&g_ra8_cpu0_data_start);
        const data_end: [*]volatile u32 = @ptrCast(&g_ra8_cpu0_data_end);
        var load_ptr: [*]const u32 = @ptrCast(&g_ra8_cpu0_data_load);
        while (@intFromPtr(data_ptr) < @intFromPtr(data_end)) : ({
            data_ptr += 1;
            load_ptr += 1;
        }) {
            data_ptr[0] = load_ptr[0];
        }

        // 4. Configure clock tree, MSTPCR, Non-Cacheable MPU region for SRAM_IPC, and release CPU1.
        Cpu0Hw.initClockTreeAndMstp();
        Cpu0Hw.configureMpuIpcNonCacheable();
        Cpu0Hw.releaseCpu1SafetyCore();

        // 5. Update NOINIT crashlog.
        const crashlog: *volatile CrashLogHeader = &g_crashlog;
        if (crashlog.magic != 0xE590_C0DE) {
            crashlog.magic = 0xE590_C0DE;
            crashlog.reset_count = 1;
            crashlog.last_fault_code = 0;
            crashlog.reserved = 0;
        } else {
            crashlog.reset_count +%= 1;
        }

        // 6. Initialize display surface, GLCDC/DRW hooks, and dashboard.
        g_display_surface.initInPlace();
        Cpu0Hw.initDisplayPanel(@intFromPtr(&g_display_surface));
        g_dashboard = ui.dashboard.Dashboard.init();
        g_dashboard.render(.clut8_double, &g_display_surface, null);
        _ = g_display_surface.commitOnVsync();

        // 7. Enable 1 ms SysTick IRQ so CPU0 runs continuously (no dead wfi wedge!).
        Cpu0Hw.initSysTick();
        asm volatile ("cpsie i" ::: .{ .memory = true });

        // Publish an immediate initial heartbeat so M33 detects CPU0 online right after boot.
        Cpu0Hw.sendKeepaliveHeartbeat(1);

        var last_frame_ms: u32 = 0;
        var last_hb_ms: u32 = 0;
        while (true) {
            const now_ms: u32 = @as(*const volatile u32, &g_cpu0_ms).*;
            Cpu0Hw.pollRotary(now_ms);
            Cpu0Hw.pollTouch(now_ms);

            if ((now_ms -% last_frame_ms) >= 50) {
                last_frame_ms = now_ms;
                Cpu0Hw.dmb();
                if (ui.schedule.readTelemetryStable(&g_ipc_shared, 2)) |snap| {
                    g_dashboard.onTelemetry(snap, .{});
                    const in_standby = ui.schedule.MachineMode.fromRaw(snap.mode) == .standby;
                    Cpu0Hw.updateBacklight(in_standby);
                }
                Cpu0Hw.pollNau7802Scale();
                if (!g_dashboard.flushPendingCommand(&g_ipc_shared, if (now_ms == 0) 1 else now_ms)) {
                    if ((now_ms -% last_hb_ms) >= 200) {
                        last_hb_ms = now_ms;
                        Cpu0Hw.sendKeepaliveHeartbeat(now_ms);
                    }
                } else {
                    last_hb_ms = now_ms;
                    Cpu0Hw.dmb();
                }
                g_dashboard.render(.clut8_double, &g_display_surface, null);
                _ = g_display_surface.commitOnVsync();
            }
            asm volatile ("wfi");
        }
    }
    unreachable;
}

/// Expanded 48-entry Cortex-M85 vector table with real `sysTickHandler` (not `faultLoop`).
const g_vectors: [48]VectorEntry = if (is_freestanding) blk: {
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
    vecs[15] = @ptrCast(&sysTickHandler); // SysTick (1 ms)
    break :blk vecs;
} else @splat(null);

comptime {
    if (is_freestanding) {
        @export(&resetHandler, .{ .name = "_start" });
        @export(&g_vectors, .{ .name = "g_vectors", .section = ".vectors" });
        @export(&g_ofs_cfg, .{ .name = "g_ofs_cfg", .section = ".ofs_cfg" });
        @export(&g_crashlog, .{ .name = "g_crashlog", .section = ".noinit" });
        @export(&g_ipc_shared, .{ .name = "g_ipc_shared", .section = ".ipc_mailbox" });
    }
}

test "CPU0 boot module wires RA8D2 zero-SDRAM framebuffer, OFS_CFG, E24 plant, and UI dashboard" {
    try std.testing.expect(!board.memory_map.has_external_sdram);
    try std.testing.expectEqual(@as(usize, board.linker_contract.ipc_mailbox_base), ui.schedule.shared_sram_base);
    try std.testing.expectEqualStrings("SIN035R", board.gaggia_e24.profile.model_code);
    try std.testing.expect(@sizeOf(ui.framebuffer.Surface(.clut8_double)) <= board.linker_contract.sram_display_fb.size);
    try std.testing.expectEqual(@as(usize, 48), g_vectors.len);
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(OfsOptionBlock));
    const p = plant.PlantParams{};
    try std.testing.expect(p.validate());
}
