//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Dual-core RA8D2 MRAM, ITCM, DTCM, and 1,664 KiB on-chip SRAM partition contract
//! for `ra8-espresso-controller` (ZERO external SDRAM).
//!
//! Enforces compile-time non-overlap, alignment, parent-window containment,
//! symmetric 448 KiB A/B `fw_ota` MRAM slots, dedicated 16 KiB ping-pong MRAM NVS,
//! shared IPC mailbox agreement, and stack margins.

const std = @import("std");
const memory_map = @import("memory_map.zig");

pub const MemorySpace = enum(u8) {
    itcm,
    dtcm,
    mram,
    sram,
};

pub const Owner = enum(u8) {
    bootloader,
    cpu0_m85,
    cpu1_m33,
    shared_ipc,
};

pub const Partition = struct {
    name: []const u8,
    space: MemorySpace,
    owner: Owner,
    base: u32,
    size: u32,
    min_align: u32,
    access: memory_map.Access,

    pub fn endExclusive(self: Partition) u64 {
        return @as(u64, self.base) + @as(u64, self.size);
    }

    pub fn overlaps(a: Partition, b: Partition) bool {
        return @as(u64, a.base) < b.endExclusive() and @as(u64, b.base) < a.endExclusive();
    }

    pub fn contains(self: Partition, addr: u32) bool {
        const a: u64 = addr;
        return a >= self.base and a < self.endExclusive();
    }
};

pub const mram_align_bytes: u32 = 4 * 1024;
pub const dma_align_bytes: u32 = 32;
pub const stack_align_bytes: u32 = 8;

/// Shared IPC mailbox constants (must match CPU0 and CPU1 linker scripts).
pub const ipc_mailbox_base: u32 = 0x2218_0000;
pub const ipc_mailbox_size: u32 = 64 * 1024;

/// On-chip TCM partitions (Cortex-M85 64 KiB ITCM + 64 KiB DTCM).
pub const itcm_fast_isr: Partition = .{
    .name = "ITCM_FAST_ISR",
    .space = .itcm,
    .owner = .cpu0_m85,
    .base = 0x0000_0000,
    .size = 64 * 1024,
    .min_align = 4 * 1024,
    .access = .rwx,
};

pub const dtcm_stack_hot: Partition = .{
    .name = "DTCM_STACK_HOT",
    .space = .dtcm,
    .owner = .cpu0_m85,
    .base = 0x2000_0000,
    .size = 64 * 1024,
    .min_align = 4 * 1024,
    .access = .rwx,
};

/// CPU0 (Cortex-M85) 32 KiB DTCM stack contract (`0x2000_8000..0x2001_0000`).
pub const cpu0_default_stack_size: u32 = 32 * 1024;
pub const cpu0_stack_top: u32 = dtcm_stack_hot.base + dtcm_stack_hot.size;
pub const cpu0_stack_limit: u32 = cpu0_stack_top - cpu0_default_stack_size;
pub const cpu0_stack_worst_case_bytes: u32 = 12 * 1024;
pub const cpu0_stack_min_margin_bytes: u32 = 16 * 1024;

/// On-chip MRAM partitions (1 MiB total: 64 KiB bootloader + symmetric 448 KiB A/B
/// `fw_ota` slots + 48 KiB CPU1 safety core + 16 KiB ping-pong MRAM NVS).
pub const mram_bootloader: Partition = .{
    .name = "MRAM_BOOTLOADER",
    .space = .mram,
    .owner = .bootloader,
    .base = 0x0200_0000,
    .size = 64 * 1024,
    .min_align = mram_align_bytes,
    .access = .rx,
};

pub const mram_app_slot_a: Partition = .{
    .name = "MRAM_APP_SLOT_A",
    .space = .mram,
    .owner = .cpu0_m85,
    .base = 0x0201_0000,
    .size = 448 * 1024,
    .min_align = mram_align_bytes,
    .access = .rx,
};

pub const mram_app_slot_b: Partition = .{
    .name = "MRAM_APP_SLOT_B",
    .space = .mram,
    .owner = .cpu0_m85,
    .base = 0x0208_0000,
    .size = 448 * 1024,
    .min_align = mram_align_bytes,
    .access = .rx,
};

pub const mram_cpu1_safety: Partition = .{
    .name = "MRAM_CPU1_SAFETY",
    .space = .mram,
    .owner = .cpu1_m33,
    .base = 0x020F_0000,
    .size = 48 * 1024,
    .min_align = mram_align_bytes,
    .access = .rx,
};

/// Dedicated 16 KiB non-volatile MRAM NVS partition with dual 8 KiB ping-pong slots
/// (`0x020F_C000` Slot A and `0x020F_E000` Slot B) for wake schedules and settings.
pub const mram_nvs: Partition = .{
    .name = "MRAM_NVS",
    .space = .mram,
    .owner = .cpu1_m33,
    .base = 0x020F_C000,
    .size = 16 * 1024,
    .min_align = mram_align_bytes,
    .access = .rw,
};

pub const mram_nvs_slot_size: u32 = 8 * 1024;
pub const mram_nvs_slot_a_base: u32 = mram_nvs.base;
pub const mram_nvs_slot_b_base: u32 = mram_nvs.base + mram_nvs_slot_size;

/// On-chip 1,664 KiB contiguous system SRAM partitions (`0x2200_0000..0x221A_0000`, ZERO SDRAM).
pub const sram_cpu0_os: Partition = .{
    .name = "SRAM_CPU0_OS",
    .space = .sram,
    .owner = .cpu0_m85,
    .base = 0x2200_0000,
    .size = (320 * 1024) - 256,
    .min_align = 256,
    .access = .rwx,
};

pub const sram_noinit_crashlog: Partition = .{
    .name = "SRAM_NOINIT_CRASHLOG",
    .space = .sram,
    .owner = .cpu0_m85,
    .base = 0x2204_FF00,
    .size = 256,
    .min_align = 256,
    .access = .rw,
};

pub const sram_display_fb: Partition = .{
    .name = "SRAM_DISPLAY_FB",
    .space = .sram,
    .owner = .cpu0_m85,
    .base = 0x2205_0000,
    .size = 1216 * 1024,
    .min_align = 4 * 1024,
    .access = .rw,
};

pub const sram_ipc_mailbox: Partition = .{
    .name = "SRAM_IPC_MAILBOX",
    .space = .sram,
    .owner = .shared_ipc,
    .base = ipc_mailbox_base,
    .size = ipc_mailbox_size,
    .min_align = 4 * 1024,
    .access = .rw,
};

pub const sram_cpu1_safety: Partition = .{
    .name = "SRAM_CPU1_SAFETY",
    .space = .sram,
    .owner = .cpu1_m33,
    .base = 0x2219_0000,
    .size = 64 * 1024,
    .min_align = 4 * 1024,
    .access = .rwx,
};

/// CPU1 (Cortex-M33) 8 KiB stack at top of `SRAM_CPU1_SAFETY` (`0x2219_E000..0x221A_0000`).
pub const cpu1_default_stack_size: u32 = 8 * 1024;
pub const cpu1_stack_top: u32 = sram_cpu1_safety.base + sram_cpu1_safety.size;
pub const cpu1_stack_limit: u32 = cpu1_stack_top - cpu1_default_stack_size;

pub const all_partitions = [_]Partition{
    itcm_fast_isr,
    dtcm_stack_hot,
    mram_bootloader,
    mram_app_slot_a,
    mram_app_slot_b,
    mram_cpu1_safety,
    mram_nvs,
    sram_cpu0_os,
    sram_noinit_crashlog,
    sram_display_fb,
    sram_ipc_mailbox,
    sram_cpu1_safety,
};

pub const ContractError = error{
    EmptyPartition,
    InvalidAlignment,
    OutOfParentSpace,
    PartitionOverlap,
    DuplicatePartitionName,
    SpaceCapacityMismatch,
    AsymmetricAbSlots,
    InvalidNvsLayout,
    IpcMailboxMismatch,
    InvalidStackContract,
    ExternalSdramForbidden,
};

pub fn spaceBounds(space: MemorySpace) struct { base: u32, size: u32 } {
    return switch (space) {
        .itcm => .{ .base = memory_map.on_chip.itcm.base, .size = memory_map.on_chip.itcm.size },
        .dtcm => .{ .base = memory_map.on_chip.dtcm.base, .size = memory_map.on_chip.dtcm.size },
        .mram => .{ .base = memory_map.on_chip.mram.base, .size = memory_map.on_chip.mram.size },
        .sram => .{ .base = 0x2200_0000, .size = memory_map.on_chip.sram_total_bytes },
    };
}

pub fn validateStackWindow(parent: Partition, stack_limit: u32, stack_top: u32, expected_size: u32) ContractError!void {
    if (stack_limit >= stack_top) return error.InvalidStackContract;
    if ((stack_top - stack_limit) != expected_size) return error.InvalidStackContract;
    if ((stack_limit % stack_align_bytes) != 0 or (stack_top % stack_align_bytes) != 0) {
        return error.InvalidStackContract;
    }
    if (stack_limit < parent.base or @as(u64, stack_top) > parent.endExclusive()) {
        return error.InvalidStackContract;
    }
}

pub fn validatePartitions(parts: []const Partition) ContractError!void {
    for (parts, 0..) |p, i| {
        if (p.size == 0) return error.EmptyPartition;
        if (p.min_align == 0 or (p.min_align & (p.min_align - 1)) != 0) return error.InvalidAlignment;
        if ((p.base % p.min_align) != 0 or (p.size % p.min_align) != 0) return error.InvalidAlignment;

        const bounds = spaceBounds(p.space);
        const space_end: u64 = @as(u64, bounds.base) + @as(u64, bounds.size);
        if (p.base < bounds.base or p.endExclusive() > space_end) return error.OutOfParentSpace;

        for (parts[i + 1 ..]) |q| {
            if (std.mem.eql(u8, p.name, q.name)) return error.DuplicatePartitionName;
            if (p.overlaps(q)) return error.PartitionOverlap;
        }
    }
}

pub fn totalBytesForSpace(space: MemorySpace) u64 {
    var total: u64 = 0;
    for (all_partitions) |p| {
        if (p.space == space) total += p.size;
    }
    return total;
}

pub fn findByName(name: []const u8) ?Partition {
    for (all_partitions) |p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    return null;
}

pub fn validateAll() ContractError!void {
    if (memory_map.has_external_sdram or memory_map.external_sdram_bytes != 0) {
        return error.ExternalSdramForbidden;
    }
    try validatePartitions(&all_partitions);

    const all_spaces = [_]MemorySpace{ .itcm, .dtcm, .mram, .sram };
    for (all_spaces) |space| {
        const bounds = spaceBounds(space);
        if (totalBytesForSpace(space) != bounds.size) return error.SpaceCapacityMismatch;
    }

    if (mram_app_slot_a.size != mram_app_slot_b.size) return error.AsymmetricAbSlots;

    if (mram_nvs.size != 2 * mram_nvs_slot_size or
        mram_nvs.base != memory_map.on_chip.mram_nvs_base or
        mram_nvs_slot_b_base != memory_map.on_chip.mram_nvs_slot_b_base)
    {
        return error.InvalidNvsLayout;
    }

    if (sram_ipc_mailbox.base != ipc_mailbox_base or sram_ipc_mailbox.size != ipc_mailbox_size) {
        return error.IpcMailboxMismatch;
    }

    try validateStackWindow(dtcm_stack_hot, cpu0_stack_limit, cpu0_stack_top, cpu0_default_stack_size);
    if (cpu0_default_stack_size <= cpu0_stack_worst_case_bytes) return error.InvalidStackContract;
    if ((cpu0_default_stack_size - cpu0_stack_worst_case_bytes) < cpu0_stack_min_margin_bytes) {
        return error.InvalidStackContract;
    }

    try validateStackWindow(sram_cpu1_safety, cpu1_stack_limit, cpu1_stack_top, cpu1_default_stack_size);
}

comptime {
    @setEvalBranchQuota(50_000);
    validateAll() catch |err| @compileError("linker_contract invariant failed: " ++ @errorName(err));
}

test "RA8D2 linker contract accounts for 100% of MRAM, TCM, and 1664 KiB SRAM with symmetric A/B slots and MRAM NVS" {
    try validateAll();
    try std.testing.expectEqual(@as(u64, 1024 * 1024), totalBytesForSpace(.mram));
    try std.testing.expectEqual(@as(u64, 1664 * 1024), totalBytesForSpace(.sram));
    try std.testing.expectEqual(mram_app_slot_a.size, mram_app_slot_b.size);
    try std.testing.expectEqual(@as(u32, 0x020F_0000), mram_cpu1_safety.base);
    try std.testing.expectEqual(@as(u32, 48 * 1024), mram_cpu1_safety.size);
    try std.testing.expectEqual(@as(u32, 0x020F_C000), mram_nvs.base);
    try std.testing.expectEqual(@as(u32, 16 * 1024), mram_nvs.size);
    try std.testing.expectEqual(@as(u32, 0x2218_0000), sram_ipc_mailbox.base);
    try std.testing.expectEqual(@as(u32, 0x2219_0000), sram_cpu1_safety.base);
    try std.testing.expectEqual(@as(u32, 0x221A_0000), cpu1_stack_top);
    const slot_b = findByName("MRAM_APP_SLOT_B") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 448 * 1024), slot_b.size);
    const nvs = findByName("MRAM_NVS") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 16 * 1024), nvs.size);
}

test "linker negative checks reject overlap, misalignment, duplicate names, and out-of-bounds" {
    const overlap = [_]Partition{ sram_display_fb, .{
        .name = "BAD_OVERLAP",
        .space = .sram,
        .owner = .cpu0_m85,
        .base = sram_display_fb.base + 4096,
        .size = 4096,
        .min_align = 4096,
        .access = .rw,
    } };
    try std.testing.expectError(error.PartitionOverlap, validatePartitions(&overlap));

    const misaligned = [_]Partition{.{
        .name = "BAD_ALIGN",
        .space = .mram,
        .owner = .cpu0_m85,
        .base = 0x0201_0004,
        .size = 4096,
        .min_align = 4096,
        .access = .rx,
    }};
    try std.testing.expectError(error.InvalidAlignment, validatePartitions(&misaligned));

    const oob = [_]Partition{.{
        .name = "BAD_OOB",
        .space = .sram,
        .owner = .cpu1_m33,
        .base = 0x2219_0000,
        .size = 128 * 1024,
        .min_align = 4096,
        .access = .rwx,
    }};
    try std.testing.expectError(error.OutOfParentSpace, validatePartitions(&oob));

    const dup_name = [_]Partition{
        .{ .name = "SAME", .space = .sram, .owner = .cpu0_m85, .base = 0x2200_0000, .size = 4096, .min_align = 4096, .access = .rw },
        .{ .name = "SAME", .space = .sram, .owner = .cpu0_m85, .base = 0x2200_1000, .size = 4096, .min_align = 4096, .access = .rw },
    };
    try std.testing.expectError(error.DuplicatePartitionName, validatePartitions(&dup_name));
}
