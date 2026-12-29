//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8D2 CPU0 (Cortex-M85) freestanding boot stub for `ra8-espresso`.
//! Hosts UI, profile management, telemetry, and OTA orchestration in subsequent PRs.

const builtin = @import("builtin");
const std = @import("std");
const board = @import("board");
const plant = @import("plant");

pub const firmware_version: []const u8 = "0.1.0";

pub const CrashLogHeader = extern struct {
    magic: u32,
    reset_count: u32,
    last_fault_code: u32,
    reserved: u32,
};

pub const IpcMailboxHeader = extern struct {
    magic: u32,
    cpu0_heartbeat: u32,
    cpu1_heartbeat: u32,
    fault_flags: u32,
};

pub const is_freestanding = builtin.target.os.tag == .freestanding;

const VectorEntry = ?*const anyopaque;

extern const _stack_top: u8;
extern var g_ra8_cpu0_data_start: u32;
extern var g_ra8_cpu0_data_end: u32;
extern const g_ra8_cpu0_data_load: u32;
extern var g_ra8_cpu0_bss_start: u32;
extern var g_ra8_cpu0_bss_end: u32;

var g_crashlog: CrashLogHeader = undefined;
var g_ipc_mailbox: IpcMailboxHeader = undefined;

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

        const ipc: *volatile IpcMailboxHeader = &g_ipc_mailbox;
        ipc.magic = 0xE590_19C0;
        ipc.cpu0_heartbeat = 1;

        while (true) {
            ipc.cpu0_heartbeat +%= 1;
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
        @export(&g_ipc_mailbox, .{ .name = "g_ipc_mailbox", .section = ".ipc_mailbox" });
    }
}

test "CPU0 boot module wires RA8D2 board contract and E24 plant defaults" {
    try std.testing.expect(!board.memory_map.has_external_sdram);
    try std.testing.expectEqualStrings("SIN035R", board.gaggia_e24.profile.model_code);
    const p = plant.PlantParams{};
    try std.testing.expect(p.validate());
}
