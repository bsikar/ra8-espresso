//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8D2 on-chip memory map for `ra8-espresso-controller`:
//! - ZERO external SDRAM (`has_external_sdram = false`, `external_sdram_bytes = 0`)
//! - 1,664 KiB contiguous on-chip system SRAM (`0x2200_0000..0x221A_0000`, SRAM0 1024 KiB +
//!   SRAM1 640 KiB per R01UH1065EJ) partitioned across CPU0 M85 OS, NOINIT crashlog,
//!   on-chip display framebuffers, shared IPC mailbox, and CPU1 M33 safety core.
//! - 1 MiB on-chip MRAM (`0x0200_0000..0x0210_0000`) with symmetric 448 KiB A/B slots for
//!   `fw_ota`, dedicated 48 KiB CPU1 M33 safety firmware slot, and 16 KiB MRAM NVS
//!   (dual 8 KiB ping-pong persistence slots at `0x020F_C000..0x0210_0000`).
//! - Cortex-M85 64 KiB ITCM + 64 KiB DTCM.

const std = @import("std");

pub const has_external_sdram: bool = false;
pub const external_sdram_bytes: u32 = 0;

pub const Access = enum(u8) { rx, rw, rwx, r };

pub const RegionKind = enum(u8) {
    internal_tcm,
    internal_mram,
    internal_sram,
    internal_noinit,
    internal_option_memory,
    non_secure_alias,
};

pub const Region = struct {
    name: []const u8,
    base: u32,
    size: u32,
    access: Access,
    kind: RegionKind,
    is_alias: bool = false,

    pub fn endExclusive(self: Region) u64 {
        return @as(u64, self.base) + @as(u64, self.size);
    }

    pub fn contains(self: Region, addr: u32) bool {
        const a: u64 = addr;
        return a >= self.base and a < self.endExclusive();
    }

    pub fn containsRange(self: Region, addr: u32, len: u32) bool {
        if (len == 0) return self.contains(addr);
        const start: u64 = addr;
        const end: u64 = start + @as(u64, len);
        return start >= self.base and end <= self.endExclusive();
    }

    pub fn overlaps(a: Region, b: Region) bool {
        return @as(u64, a.base) < b.endExclusive() and @as(u64, b.base) < a.endExclusive();
    }
};

pub const on_chip = struct {
    pub const m85_itcm_bytes: u32 = 64 * 1024;
    pub const m85_dtcm_bytes: u32 = 64 * 1024;
    pub const m85_icache_bytes: u32 = 16 * 1024;
    pub const m85_dcache_bytes: u32 = 16 * 1024;
    pub const mram_total_bytes: u32 = 1024 * 1024;
    pub const mram_nvs_bytes: u32 = 16 * 1024;
    pub const mram_nvs_base: u32 = 0x020F_C000;
    pub const mram_nvs_slot_bytes: u32 = 8 * 1024;
    pub const mram_nvs_slot_a_base: u32 = 0x020F_C000;
    pub const mram_nvs_slot_b_base: u32 = 0x020F_E000;
    pub const sram_total_bytes: u32 = 1664 * 1024;

    pub const itcm: Region = .{ .name = "ITCM", .base = 0x0000_0000, .size = m85_itcm_bytes, .access = .rwx, .kind = .internal_tcm };
    pub const mram: Region = .{ .name = "MRAM", .base = 0x0200_0000, .size = mram_total_bytes, .access = .rx, .kind = .internal_mram };
    pub const ofs_cfg: Region = .{ .name = "OFS_CFG", .base = 0x02C9_F000, .size = 2 * 1024, .access = .r, .kind = .internal_option_memory };
    pub const ofs_otp: Region = .{ .name = "OFS_OTP", .base = 0x02E0_7000, .size = 68 * 1024, .access = .r, .kind = .internal_option_memory };
    pub const dtcm: Region = .{ .name = "DTCM", .base = 0x2000_0000, .size = m85_dtcm_bytes, .access = .rwx, .kind = .internal_tcm };
    pub const sram_cpu0: Region = .{ .name = "SRAM_CPU0", .base = 0x2200_0000, .size = (320 * 1024) - 256, .access = .rwx, .kind = .internal_sram };
    pub const noinit_crashlog: Region = .{ .name = "NOINIT_CRASHLOG", .base = 0x2204_FF00, .size = 256, .access = .rw, .kind = .internal_noinit };
    pub const sram_display_fb: Region = .{ .name = "SRAM_DISPLAY_FB", .base = 0x2205_0000, .size = 1216 * 1024, .access = .rw, .kind = .internal_sram };
    pub const sram_ipc: Region = .{ .name = "SRAM_IPC", .base = 0x2218_0000, .size = 64 * 1024, .access = .rw, .kind = .internal_sram };
    pub const sram_cpu1: Region = .{ .name = "SRAM_CPU1", .base = 0x2219_0000, .size = 64 * 1024, .access = .rwx, .kind = .internal_sram };
    pub const ns_mram_alias: Region = .{ .name = "NS_MRAM_ALIAS", .base = 0x1208_0000, .size = 512 * 1024, .access = .rx, .kind = .non_secure_alias, .is_alias = true };
    pub const ns_sram_alias: Region = .{ .name = "NS_SRAM_ALIAS", .base = 0x3210_0000, .size = 640 * 1024, .access = .rwx, .kind = .non_secure_alias, .is_alias = true };
};

pub const physical_regions = [_]Region{
    on_chip.itcm,
    on_chip.mram,
    on_chip.ofs_cfg,
    on_chip.ofs_otp,
    on_chip.dtcm,
    on_chip.sram_cpu0,
    on_chip.noinit_crashlog,
    on_chip.sram_display_fb,
    on_chip.sram_ipc,
    on_chip.sram_cpu1,
};

pub fn findPhysicalRegion(addr: u32) ?Region {
    for (physical_regions) |reg| {
        if (reg.contains(addr)) return reg;
    }
    return null;
}

test "RA8D2 physical memory map is strictly ordered, non-overlapping, 1664 KiB SRAM, zero SDRAM" {
    try std.testing.expect(!has_external_sdram);
    try std.testing.expectEqual(@as(u32, 0), external_sdram_bytes);

    var sram_sum: u64 = 0;
    for (physical_regions, 0..) |reg, i| {
        try std.testing.expect(reg.size > 0);
        try std.testing.expect(!reg.is_alias);
        if (reg.kind == .internal_sram or reg.kind == .internal_noinit) {
            sram_sum += reg.size;
        }
        if (i + 1 < physical_regions.len) {
            try std.testing.expect(reg.endExclusive() <= physical_regions[i + 1].base);
        }
    }
    try std.testing.expectEqual(@as(u64, 1664 * 1024), sram_sum);
    try std.testing.expectEqual(@as(u64, 0x221A_0000), on_chip.sram_cpu1.endExclusive());
    try std.testing.expect(on_chip.mram.containsRange(on_chip.mram_nvs_base, on_chip.mram_nvs_bytes));
    try std.testing.expectEqual(@as(?Region, null), findPhysicalRegion(0x221A_0000));
    try std.testing.expectEqual(@as(?Region, null), findPhysicalRegion(0x6800_0000));
    const ipc = findPhysicalRegion(0x2218_0000) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("SRAM_IPC", ipc.name);
}
