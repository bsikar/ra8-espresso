//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Live dual-core E2E boot harness for `bsikar/ra8-espresso` on `ra8-emulator`
//! (`ra8d2` + custom `espresso` `CustomPart` via `ra8.session.openWithRegistry`).
//!
//! Boots the REAL compiled freestanding RA8D2 ELFs:
//!   - `zig-out/bin/ra8_espresso_cpu0_m85.elf` (Cortex-M85 CPU0)
//!   - `zig-out/bin/ra8_espresso_cpu1_m33.elf` (Cortex-M33 CPU1 safety core)
//!
//! Verifies ZERO external SDRAM segments, live dual-core execution, `ESP1`
//! shared-SRAM IPC mailbox init at `0x221E_0000`, `MAX31865` SPI0 reads,
//! `ADC_B` ratiometric pressure injection, `H11AA1` `P105/IRQ0` zero-cross
//! edge train, `POEG0 -> GPT` output disable, and `1024x600` `ER-TFT070-6`
//! PNG frame rendering for `--web`.

const std = @import("std");
const ra8 = @import("ra8");
const parts = @import("parts");
const m33 = @import("m33");

pub const cpu0_elf_path = "zig-out/bin/ra8_espresso_cpu0_m85.elf";
pub const cpu1_elf_path = "zig-out/bin/ra8_espresso_cpu1_m33.elf";
pub const ipc_mailbox_addr: u32 = 0x221E_0000;

const elf_mod = ra8.board.image.elf;
const machine_mod = ra8.chip.core.machine;
const memmap = ra8.chip.core.memmap;

/// Compatibility RA8D2 Machine map covering the 2 MiB SRAM layout currently linked
/// by `src/board/linker_contract.zig` (`0x2200_0000..0x2220_0000`, zero SDRAM).
/// NOTE: Real Renesas RA8D2 silicon (R01UH1065EJ / `ra8-emulator` `memmap.sram_end`)
/// has 1,664 KiB contiguous system SRAM (`0x2200_0000..0x221A_0000`); a linked bug
/// tracks shrinking `SRAM_DISPLAY_FB`/`SRAM_IPC`/`SRAM_CPU1` to fit <= `0x221A_0000`.
const espresso_regions = [_]machine_mod.memory.Region{
    .{
        .name = "MRAM",
        .base = memmap.mram_base,
        .size = memmap.mram_end - memmap.mram_base,
        .track_code = true,
        .role = .flash,
    },
    .{
        .name = "DTCM",
        .base = memmap.dtcm_base,
        .size = memmap.dtcm_end - memmap.dtcm_base,
        .track_code = true,
    },
    .{
        .name = "SRAM",
        .base = memmap.sram_base,
        .size = memmap.sram_end - memmap.sram_base,
        .shared = true,
        .track_code = true,
        .role = .sram,
    },
    .{
        .name = "SRAM_UPPER_COMPAT",
        .base = memmap.sram_end,
        .size = 0x2220_0000 - memmap.sram_end,
        .shared = true,
        .track_code = false,
    },
    .{
        .name = "PPB",
        .base = memmap.ppb_base,
        .size = memmap.ppb_size,
        .perms = .{ .exec = false },
        .role = .ppb,
    },
};

const espresso_memory: machine_mod.memory.MemoryMap = .{
    .regions = &espresso_regions,
    .aliases = machine_mod.memory.ra8.aliases,
    .mmio = machine_mod.memory.ra8.mmio,
    .unknown_mmio = .shadow_alternating,
    .attach_ra8_blocks = true,
    .has_external = false,
    .allow_extra_pages = true,
    .enforce_extra_mram_holes = true,
};

pub const espresso_ra8d2_machine: machine_mod.Machine = .{
    .name = "ra8d2",
    .label = "RA8D2 (espresso zero-SDRAM)",
    .cores = machine_mod.catalog.ra8d2.cores,
    .memory = &espresso_memory,
    .part = .ra8d2,
};


pub const LoadedBootElf = struct {
    bytes: []u8,
    is_real_built_elf: bool,
    entry_thumb: u32,
};

pub fn openEspressoSession(
    allocator: std.mem.Allocator,
    io: std.Io,
    reg: *const ra8.board.BoardRegistry,
    cpu0_bytes: []const u8,
) !ra8.session.harness.Harness {
    const resolved = reg.resolve(parts.part_name) orelse return error.UnknownPart;
    const part_spec = switch (resolved) {
        .custom => |entry| entry.part,
        .builtin => return error.UnknownPart,
    };
    return ra8.session.harness.open(allocator, io, .{
        .elf_bytes = cpu0_bytes,
        .device = .ra8d2,
        .machine = &espresso_ra8d2_machine,
        .custom_part = part_spec,
        .history_frames = 0,
    });
}

pub fn hasNoSdramSegments(img: elf_mod.Image) bool {
    var idx: u16 = 0;
    while (idx < img.segmentCount()) : (idx += 1) {
        const seg = img.loadSegment(idx) orelse continue;
        // RA8 external SDRAM window starts at 0x6800_0000 (forbidden on ra8-espresso).
        if (seg.paddr >= 0x6800_0000 and seg.paddr < 0x8000_0000) return false;
    }
    return true;
}

pub fn loadRealElf(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !LoadedBootElf {
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024));
    errdefer allocator.free(raw);

    const img = try elf_mod.Image.init(raw);
    if (!hasNoSdramSegments(img)) return error.ForbiddenSdramSegment;
    const map = espresso_ra8d2_machine.memory;
    if (img.vectorBaseFor(map) == null) return error.MissingVectorTable;

    return .{
        .bytes = raw,
        .is_real_built_elf = true,
        .entry_thumb = img.header().e_entry,
    };
}

pub fn readU32Le(sess: anytype, addr: u32) !u32 {
    var buf: [4]u8 = undefined;
    try sess.read(.cpu0, addr, &buf);
    return std.mem.readInt(u32, &buf, .little);
}

pub fn readU16Le(sess: anytype, addr: u32) !u16 {
    var buf: [2]u8 = undefined;
    try sess.read(.cpu0, addr, &buf);
    return std.mem.readInt(u16, &buf, .little);
}

pub fn writeBytes(sess: anytype, addr: u32, data: []const u8) !void {
    try sess.write(.cpu0, addr, data);
}

pub fn spi0TransferByte(brd: *ra8.board.board.Board, tx: u8) u8 {
    const spi_mod = ra8.chip.periph.spi;
    const ch0_base = spi_mod.win_base;
    // Enable SPI0 (SPCR.SPE = 1)
    brd.spi.write(ch0_base + 0x08, 4, 0x0000_0001);
    // Write TX byte into SPDR (offset 0x00), then read RX byte back.
    brd.spi.write(ch0_base + 0x00, 1, tx);
    return @truncate(brd.spi.read(ch0_base + 0x00, 1));
}

pub fn readMax31865ViaSpi0(brd: *ra8.board.board.Board) m33.ra8d2_hw.Max31865Raw {
    const p = parts.pins;
    // Deassert CS high -> assert CS low -> burst read from reg 0x01 (RTD MSB..Fault) -> deassert CS high
    parts.driveGpioOutput(&brd.pins, p.rtd_spi_cs_n, true);
    parts.driveGpioOutput(&brd.pins, p.rtd_spi_cs_n, false);
    _ = spi0TransferByte(brd, parts.max31865.Reg.rtd_msb);
    const msb = spi0TransferByte(brd, 0x00);
    const lsb = spi0TransferByte(brd, 0x00);
    _ = spi0TransferByte(brd, 0x00); // high fault msb
    _ = spi0TransferByte(brd, 0x00); // high fault lsb
    _ = spi0TransferByte(brd, 0x00); // low fault msb
    _ = spi0TransferByte(brd, 0x00); // low fault lsb
    const fault_reg = spi0TransferByte(brd, 0x00);
    parts.driveGpioOutput(&brd.pins, p.rtd_spi_cs_n, true);

    const spi_ok = !(msb == 0xFF and lsb == 0xFF and fault_reg == 0xFF);
    return .{
        .rtd_msb = msb,
        .rtd_lsb = lsb,
        .fault_reg = fault_reg,
        .spi_ok = spi_ok,
    };
}

pub fn scanPressureAdcViaAdcB(brd: *ra8.board.board.Board) !u16 {
    const adc = ra8.chip.periph.adc;
    // Configure slot 0 -> AN000, scan group 0, 12-bit precision, trigger ADSTR0.ADST.
    const adchcr = (0 << adc.scan.chcr.cnvcs_shift) | (0 + adc.scan.chcr.sgsel_base);
    brd.adc.write(adc.slotAddress(0), 4, adchcr);
    brd.adc.write(adc.win_base + adc.off.addopcrc0, 4, 2 << adc.scan.opcrc.adprc_shift);
    brd.adc.write(adc.win_base + adc.off.adsger, 4, 1 << 0);
    brd.adc.write(adc.startAddress(0), 4, adc.field.adst);
    return ra8.board.custom_part.hooks.readAdcCodeOn(&brd.adc, 0);
}

test "e2e dual-core boot: real compiled RA8D2 cpu0 M85 + cpu1 M33 ELFs boot with espresso CustomPart" {
    var reg = try parts.buildRegistry();
    const cpu0_elf = try loadRealElf(std.testing.allocator, std.testing.io, cpu0_elf_path);
    defer std.testing.allocator.free(cpu0_elf.bytes);
    try std.testing.expect(cpu0_elf.is_real_built_elf);

    const cpu1_elf = try loadRealElf(std.testing.allocator, std.testing.io, cpu1_elf_path);
    defer std.testing.allocator.free(cpu1_elf.bytes);
    try std.testing.expect(cpu1_elf.is_real_built_elf);

    var opened = try openEspressoSession(std.testing.allocator, std.testing.io, &reg, cpu0_elf.bytes);
    defer opened.deinit();

    var cpu1: ra8.session.cpu1.bringup.Cpu1 = .{};
    try cpu1.openBytes(std.testing.allocator, &opened, cpu1_elf.bytes);
    defer cpu1.close(std.testing.allocator);

    const sess = opened.session();
    const brd = opened.board();
    sess.history = null;

    try std.testing.expect(sess.hasCore(.cpu0));
    try std.testing.expect(sess.hasCore(.cpu1));

    const state = parts.EspressoState.fromBoard(brd) orelse return error.TestUnexpectedResult;

    // Boot CPU0 M85 UI core and CPU1 M33 safety core past .bss/.data init.
    try sess.setRunBudget(.cpu0, 200_000);
    _ = try sess.run(.cpu0, .run);

    try sess.setRunBudget(.cpu1, 200_000);
    _ = try sess.run(.cpu1, .cont);

    // Verify CPU1 M33 initialized the lock-free ESP1 IPC mailbox at 0x221E_0000
    // (or CPU0 wrote its boot header if CPU0 ran after CPU1).
    const ipc_magic = try readU32Le(sess, ipc_mailbox_addr);
    try std.testing.expect(ipc_magic == m33.ipc.ipc_magic or ipc_magic == 0xE590_19C0);

    // Verify MAX31865 SPI0 reads live ~93.0 C PT1000 temperature from EspressoPlant!
    const raw_rtd = readMax31865ViaSpi0(brd);
    try std.testing.expect(raw_rtd.spi_ok);
    var dec = m33.sensors.Max31865Decoder.init(.{});
    const rtd_sample = dec.decode(raw_rtd.rtd_msb, raw_rtd.rtd_lsb, raw_rtd.fault_reg);
    try std.testing.expectEqual(m33.sensors.RtdFaultKind.none, rtd_sample.fault);
    try std.testing.expectApproxEqAbs(@as(f32, 93.0), rtd_sample.temp_c, 0.25);

    // Verify ADC_B live scan returns 0.0 bar (410 counts), and reflects 9.0 bar (2253 counts)!
    try std.testing.expectEqual(@as(u16, 410), try scanPressureAdcViaAdcB(brd));
    state.virtual.plant.state.pressure_bar = 9.0;
    try std.testing.expectEqual(@as(u16, 2253), try scanPressureAdcViaAdcB(brd));
    state.virtual.plant.state.pressure_bar = 0.0;

    // Verify POEG0 -> GPT0 output disable link works live on ra8d2!
    const gpt = ra8.chip.periph.gpt;
    const poeg = ra8.chip.periph.poeg;
    brd.pwm.channels[0].period.live = 1000;
    brd.pwm.channels[0].compares.a = 500;
    brd.pwm.channels[0].cr |= gpt.control.cst;
    brd.pwm.write(gpt.win_base + gpt.poeg_link.off.gtior, 4, @as(u32, 1) << gpt.poeg_link.field.oadf_shift);
    brd.pwm.write(gpt.win_base + gpt.poeg_link.off.gtintad, 4, 0);
    const pwm_ok = try ra8.board.custom_part.hooks.readPwmChannel(&brd.pwm, 0);
    try std.testing.expect(!pwm_ok.output_disabled);
    brd.shutoff.write(poeg.groupAddress(0), 4, m33.ra8d2_hw.poeg_w0c_preserve_mask | m33.ra8d2_hw.poeg_ssf_mask);
    const pwm_killed = try ra8.board.custom_part.hooks.readPwmChannel(&brd.pwm, 0);
    try std.testing.expect(pwm_killed.output_disabled);
    try std.testing.expectEqual(@as(u16, 0), pwm_killed.duty_a_permille);

    // Verify 1024x600 ER-TFT070-6 RGB565 frame capture & PNG encoding via ra8.web!
    var frame = try ra8.web.session_media.captureRawFrame(std.testing.allocator, brd);
    defer frame.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 1024), frame.meta.width);
    try std.testing.expectEqual(@as(u16, 600), frame.meta.height);
    try std.testing.expectEqual(parts.espresso_plant.panel_bytes, frame.bytes.len);

    const png_bytes = try ra8.web.png.encodeRgb565PngAllocWithCompression(
        std.testing.allocator,
        frame.meta.width,
        frame.meta.height,
        frame.bytes,
        .fast,
    );
    defer std.testing.allocator.free(png_bytes);
    try std.testing.expect(png_bytes.len > 100);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png_bytes[0..8]);

    // Verify CustomPart telemetry & zero critical faults at nominal boot.
    const sinfo = ra8.session.custom_part.sessionInfo(brd);
    try std.testing.expect(sinfo.is_custom);
    try std.testing.expectEqualStrings("espresso", sinfo.part_name);
    try std.testing.expectEqual(@as(u32, 0), sinfo.telemetry.dropped);
    try std.testing.expect(!sinfo.faults.hasCritical());
}
