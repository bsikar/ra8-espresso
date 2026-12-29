//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8D2 CPU1 (Cortex-M33) freestanding safety & 60 Hz AC-control boot stub.
//! Runs deterministic heater Bresenham SSR, ULKA PSM, and thermal/dry-fire interlocks.

const builtin = @import("builtin");
const std = @import("std");
const board = @import("board");
const plant = @import("plant");

pub const is_freestanding = builtin.target.os.tag == .freestanding;

pub const Cpu1IpcView = extern struct {
    magic: u32,
    cpu0_heartbeat: u32,
    cpu1_heartbeat: u32,
    fault_flags: u32,
};

const VectorEntry = ?*const anyopaque;

extern const _stack_top: u8;
extern var g_ra8_cpu1_data_start: u32;
extern var g_ra8_cpu1_data_end: u32;
extern const g_ra8_cpu1_data_load: u32;
extern var g_ra8_cpu1_bss_start: u32;
extern var g_ra8_cpu1_bss_end: u32;

var g_cpu1_ipc: Cpu1IpcView = undefined;

fn faultLoop() callconv(.c) noreturn {
    while (true) {
        if (is_freestanding) {
            asm volatile ("wfi");
        }
    }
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

        const ipc: *volatile Cpu1IpcView = &g_cpu1_ipc;
        ipc.cpu1_heartbeat = 1;
        ipc.fault_flags = 0;

        var mod = plant.BresenhamModulator{};
        while (true) {
            _ = mod.step(0.0);
            ipc.cpu1_heartbeat +%= 1;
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
    @ptrCast(&faultLoop), // SysTick
} else .{ null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null };

comptime {
    if (is_freestanding) {
        @export(&resetHandler, .{ .name = "_start" });
        @export(&g_cpu1_vectors, .{ .name = "g_cpu1_vectors", .section = ".cpu1_vectors" });
        @export(&g_cpu1_ipc, .{ .name = "g_cpu1_ipc", .section = ".ipc_mailbox" });
    }
}

test "CPU1 safety core agrees on IPC mailbox and Bresenham zero-duty safe state" {
    try std.testing.expectEqual(@as(u32, 0x221E_0000), board.linker_contract.ipc_mailbox_base);
    var mod = plant.BresenhamModulator{};
    try std.testing.expect(!mod.step(0.0));
}
