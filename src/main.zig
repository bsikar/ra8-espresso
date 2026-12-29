//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8D2 CPU0 (Cortex-M85) freestanding boot & 1024x600 GLCDC+DRW UI entry
//! for `ra8-espresso` (RA8FW-2085). Strictly zero external SDRAM: the
//! double-buffered 8-bit CLUT surface (1,228,800 B) lives in `.display_fb`
//! inside on-chip `SRAM_DISPLAY_FB` (1,216 KiB @ 0x2205_0000).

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

pub const is_freestanding = builtin.target.os.tag == .freestanding;

// Compile-time guarantee that the 1024x600 surface fits inside on-chip SRAM_DISPLAY_FB (zero SDRAM).
comptime {
    std.debug.assert(!board.memory_map.has_external_sdram);
    std.debug.assert(@sizeOf(ui.framebuffer.Surface(.clut8_double)) <= board.linker_contract.sram_display_fb.size);
    std.debug.assert(@sizeOf(ui.framebuffer.Surface(.rgb565_single)) <= board.linker_contract.sram_display_fb.size);
}

const VectorEntry = ?*const anyopaque;

extern const _stack_top: u8;
extern var g_ra8_cpu0_data_start: u32;
extern var g_ra8_cpu0_data_end: u32;
extern const g_ra8_cpu0_data_load: u32;
extern var g_ra8_cpu0_bss_start: u32;
extern var g_ra8_cpu0_bss_end: u32;

var g_crashlog: CrashLogHeader = undefined;
var g_ipc_shared: ui.schedule.SharedBlock = undefined;
var g_display_surface: ui.framebuffer.Surface(.clut8_double) linksection(".display_fb") = undefined;
var g_dashboard: ui.dashboard.Dashboard = undefined;

fn faultLoop() callconv(.c) noreturn {
    while (true) {
        if (is_freestanding) {
            asm volatile ("wfi");
        }
    }
}

fn resetHandler() callconv(.c) noreturn {
    if (is_freestanding) {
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

        const crashlog: *volatile CrashLogHeader = &g_crashlog;
        if (crashlog.magic != 0xE590_C0DE) {
            crashlog.magic = 0xE590_C0DE;
            crashlog.reset_count = 1;
            crashlog.last_fault_code = 0;
            crashlog.reserved = 0;
        } else {
            crashlog.reset_count +%= 1;
        }

        g_display_surface.initInPlace();
        g_dashboard = ui.dashboard.Dashboard.init();
        g_dashboard.render(.clut8_double, &g_display_surface, null);
        _ = g_display_surface.commitOnVsync();

        var tick_ms: u32 = 0;
        while (true) {
            if (ui.schedule.readTelemetryStable(&g_ipc_shared, 2)) |snap| {
                g_dashboard.onTelemetry(snap, .{});
            }
            _ = g_dashboard.flushPendingCommand(&g_ipc_shared, tick_ms);
            g_dashboard.render(.clut8_double, &g_display_surface, null);
            _ = g_display_surface.commitOnVsync();
            tick_ms +%= 50;
            asm volatile ("wfi");
        }
    }
    unreachable;
}

const g_vectors: [16]VectorEntry = if (is_freestanding) .{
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
    @ptrCast(&faultLoop), // SysTick
} else .{ null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null };

comptime {
    if (is_freestanding) {
        @export(&resetHandler, .{ .name = "_start" });
        @export(&g_vectors, .{ .name = "g_vectors", .section = ".vectors" });
        @export(&g_crashlog, .{ .name = "g_crashlog", .section = ".noinit" });
        @export(&g_ipc_shared, .{ .name = "g_ipc_shared", .section = ".ipc_mailbox" });
    }
}

test "CPU0 boot module wires RA8D2 zero-SDRAM framebuffer, E24 plant, and UI dashboard" {
    try std.testing.expect(!board.memory_map.has_external_sdram);
    try std.testing.expectEqual(@as(usize, board.linker_contract.ipc_mailbox_base), ui.schedule.shared_sram_base);
    try std.testing.expectEqualStrings("SIN035R", board.gaggia_e24.profile.model_code);
    try std.testing.expect(@sizeOf(ui.framebuffer.Surface(.clut8_double)) <= board.linker_contract.sram_display_fb.size);
    const p = plant.PlantParams{};
    try std.testing.expect(p.validate());
}
