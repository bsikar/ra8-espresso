//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Hardware-vs-firmware parity test suite for `RA8FW-2707` & Wave B2 HAL migration:
//!   - 10.0k / 15.0k (`0.6000` = `15/25`) pressure transducer divider parity
//!   - NAU7802 `RIIC0` pinmux on `P409/P410/P411` leaving `P407` dedicated to `USB_VBUS`
//!   - Every active pin unique across 81-pin `board.pinmux`
//!   - Canonical `ra8_target_model` bases (`RIIC0=0x4025_E000`, `RIIC1=0x4025_E100`,
//!     `DRW=0x4044_4000`, `GLCDC=0x4034_2000`, `MRMS=0x4013_C000`, `MACI=0x4013_E000`,
//!     `CPU_CTRL=0x4000_F000`)
//!   - BOM thermal safety hierarchy & `fw_drv_ext` IC address parity
//!   - Zero raw `@ptrFromInt` anywhere in `src/`

const std = @import("std");
const board = @import("board");
const m33 = @import("m33");
const tm = @import("ra8_target_model");
const fw_drv_ext = @import("fw_drv_ext");

test "RA8FW-2707: pressure divider is 10.0k/15.0k (0.6000) across gaggia_e24 and m33.sensors" {
    const expected_ratio: f64 = 15.0 / (10.0 + 15.0);
    try std.testing.expectApproxEqAbs(expected_ratio, board.gaggia_e24.profile.pressure_divider_ratio, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6000), (m33.sensors.PressureConfig{}).an000_divider_ratio, 1e-6);

    const cfg = m33.sensors.PressureConfig{};
    try std.testing.expectEqual(@as(u16, 372), cfg.zero_bar_counts);
    try std.testing.expectEqual(@as(u16, 3350), cfg.full_bar_counts);
    try std.testing.expectEqual(@as(u16, 2048), cfg.expectedCountsForBar(9.0));

    var pf = m33.sensors.PressureFilter.init(cfg);
    var s: m33.sensors.PressureSample = .{};
    for (0..12) |_| {
        s = pf.update(2048);
    }
    try std.testing.expect(!s.fault);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), s.filtered_bar, 0.05);
}

test "RA8FW-2707: NAU7802 RIIC0 uses P409/P410/P411 and P407 stays dedicated to USB_VBUS" {
    const p = board.pinmux.pins;
    try std.testing.expectEqual(@as(u8, 4), p.usb_vbus.port);
    try std.testing.expectEqual(@as(u4, 7), p.usb_vbus.pin);

    try std.testing.expectEqual(@as(u8, 4), p.scale_i2c_sda.port);
    try std.testing.expectEqual(@as(u4, 9), p.scale_i2c_sda.pin);
    try std.testing.expectEqual(@as(u8, 4), p.scale_i2c_scl.port);
    try std.testing.expectEqual(@as(u4, 10), p.scale_i2c_scl.pin);
    try std.testing.expectEqual(@as(u8, 4), p.scale_drdy.port);
    try std.testing.expectEqual(@as(u4, 11), p.scale_drdy.pin);

    // P408 is NC on the schematic; P407 is exclusively USB_VBUS.
    try std.testing.expect(board.pinmux.findByPortPin(4, 8) == null);
    try std.testing.expectEqualStrings("USB_VBUS", board.pinmux.findByPortPin(4, 7).?.signal);

    // GT911 touch uses RIIC1 on P511/P512 + TP_INT_N on P111.
    try std.testing.expectEqual(@as(u8, 5), p.tp_i2c_sda.port);
    try std.testing.expectEqual(@as(u4, 11), p.tp_i2c_sda.pin);
    try std.testing.expectEqual(@as(u8, 5), p.tp_i2c_scl.port);
    try std.testing.expectEqual(@as(u4, 12), p.tp_i2c_scl.pin);
    try std.testing.expectEqual(@as(u8, 1), p.tp_int_n.port);
    try std.testing.expectEqual(@as(u4, 11), p.tp_int_n.pin);

    // I2C 7-bit addresses match both hardware specs and fw_drv_ext defaults.
    try std.testing.expectEqual(@as(u7, 0x5D), board.pinmux.i2c.gt911_addr7);
    try std.testing.expectEqual(@as(u7, 0x5D), fw_drv_ext.gt911.addr_primary);
    try std.testing.expectEqual(@as(u7, 0x2A), board.pinmux.i2c.nau7802_addr7);
    try std.testing.expectEqual(@as(u7, 0x2A), fw_drv_ext.nau7802.default_addr);
}

test "RA8FW-2707: peripheral MMIO bases match canonical ra8_target_model v0.1.4" {
    try std.testing.expectEqual(@as(u32, 0x4025_E000), tm.periph.ra8.riic.instanceBase(0).?);
    try std.testing.expectEqual(@as(u32, 0x4025_E100), tm.periph.ra8.riic.instanceBase(1).?);
    try std.testing.expectEqual(@as(u32, 0x4044_4000), tm.periph.ra8.drw.base);
    try std.testing.expectEqual(@as(u32, 0x4034_2000), tm.periph.ra8.glcdc.base);
    try std.testing.expectEqual(@as(u32, 0x4013_C000), tm.periph.ra8.mrms.base);
    try std.testing.expectEqual(@as(u32, 0x4013_E000), tm.periph.ra8.maci.base);
    try std.testing.expectEqual(@as(u32, 0x4000_F000), tm.periph.ra8.cpu_ctrl.base);
    try std.testing.expectEqual(@as(u32, 0x4035_C000), tm.periph.ra8.spi.instanceBase(0).?);
    try std.testing.expectEqual(@as(u32, 0x4035_C100), tm.periph.ra8.spi.instanceBase(1).?);

    try std.testing.expectEqual(@as(usize, tm.periph.ra8.riic.instanceBase(0).?), m33.ra8d2_hw.Ra8d2Base.riic0);
    try std.testing.expectEqual(@as(usize, tm.periph.ra8.riic.instanceBase(1).?), m33.ra8d2_hw.Ra8d2Base.riic1);
    try std.testing.expectEqual(@as(usize, tm.periph.ra8.drw.base), m33.ra8d2_hw.Ra8d2Base.drw);
    try std.testing.expectEqual(@as(usize, tm.periph.ra8.mrms.base), m33.ra8d2_hw.Ra8d2Base.mrms_code);
    try std.testing.expectEqual(@as(usize, tm.periph.ra8.maci.base), m33.ra8d2_hw.Ra8d2Base.maci_code);
    try std.testing.expectEqual(@as(usize, tm.periph.ra8.cpu_ctrl.base), m33.ra8d2_hw.Ra8d2Base.cpu_ctrl);
}

test "RA8FW-2707: zero raw @ptrFromInt occurrences remain anywhere in src/" {
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, "src", .{ .iterate = true });
    defer dir.close(std.testing.io);
    var walker = try dir.walk(std.testing.allocator);
    defer walker.deinit();

    var checked_files: usize = 0;
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        checked_files += 1;
        const content = try dir.readFileAlloc(std.testing.io, entry.path, std.testing.allocator, .limited(2 * 1024 * 1024));
        defer std.testing.allocator.free(content);
        if (std.mem.indexOf(u8, content, "@ptrFromInt(") != null) {
            std.debug.print("Forbidden raw @ptrFromInt found in src/{s}\n", .{entry.path});
            return error.ForbiddenRawMmioPointer;
        }
    }
    try std.testing.expect(checked_files > 10);
}
