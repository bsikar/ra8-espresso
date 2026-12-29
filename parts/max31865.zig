//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Virtual MAX31865 PT1000 Class A RTD-to-Digital SPI IC model.
//!
//! Matches `src/board/m33/sensors.zig` bit-for-bit:
//!   - R_ref = 4300.0 Ohm, R0 = 1000.0 Ohm (PT1000)
//!   - IEC 60751 Callendar-Van Dusen quadratic: R(T) = R0 * (1 + A*T + B*T^2)
//!   - SPI read registers 0x00..0x07, write registers 0x80..0x86
//!   - Fault injection: open RTD, shorted RTD, SPI bus dead (0xFF), high/low threshold

const std = @import("std");

pub const Reg = struct {
    pub const config: u8 = 0x00;
    pub const rtd_msb: u8 = 0x01;
    pub const rtd_lsb: u8 = 0x02;
    pub const high_fault_msb: u8 = 0x03;
    pub const high_fault_lsb: u8 = 0x04;
    pub const low_fault_msb: u8 = 0x05;
    pub const low_fault_lsb: u8 = 0x06;
    pub const fault_status: u8 = 0x07;
    pub const write_mask: u8 = 0x80;
};

pub const FaultBits = struct {
    pub const rtd_high_thresh: u8 = 1 << 7;
    pub const rtd_low_thresh: u8 = 1 << 6;
    pub const refin_high: u8 = 1 << 5;
    pub const refin_low: u8 = 1 << 4;
    pub const rtdin_low: u8 = 1 << 3;
    pub const over_under_volt: u8 = 1 << 2;
};

pub const InjectedFault = enum(u8) {
    none = 0,
    open = 1,
    short = 2,
    spi_dead = 3,
    over_range = 4,
};

pub const Max31865 = struct {
    r_ref_ohm: f64 = 4300.0,
    r0_ohm: f64 = 1000.0,

    regs: [8]u8 = .{
        0xC0, // config: VBIAS=1, AUTO=1, 60Hz notch
        0x00, // rtd_msb
        0x00, // rtd_lsb
        0xFF, // high_fault_msb
        0xFF, // high_fault_lsb
        0x00, // low_fault_msb
        0x00, // low_fault_lsb
        0x00, // fault_status
    },

    injected_fault: InjectedFault = .none,
    temp_c: f64 = 22.0,
    drdy_low: bool = true,

    // SPI frame parser state (reset on CS deassert or new address phase).
    in_frame: bool = false,
    write_mode: bool = false,
    reg_cursor: u8 = 0,
    spi_transfers: u64 = 0,

    pub fn init(initial_temp_c: f64) Max31865 {
        var self = Max31865{};
        self.setTemperatureC(initial_temp_c);
        return self;
    }

    pub fn celsiusToRtdOhm(temp_c: f64, r0_ohm: f64) f64 {
        const a: f64 = 3.9083e-3;
        const b: f64 = -5.775e-7;
        return r0_ohm * (1.0 + a * temp_c + b * temp_c * temp_c);
    }

    pub fn encodeRtdWord(self: *const Max31865, temp_c: f64) u16 {
        const r_ohm = celsiusToRtdOhm(temp_c, self.r0_ohm);
        const raw_f = @round((r_ohm / self.r_ref_ohm) * 32768.0);
        const clamped = std.math.clamp(raw_f, 0.0, 32767.0);
        const adc15: u16 = @intFromFloat(clamped);
        return adc15 << 1;
    }

    pub fn setTemperatureC(self: *Max31865, temp_c: f64) void {
        self.temp_c = temp_c;
        self.refreshRegisters();
    }

    pub fn injectFault(self: *Max31865, fault: InjectedFault) void {
        self.injected_fault = fault;
        self.refreshRegisters();
    }

    pub fn refreshRegisters(self: *Max31865) void {
        switch (self.injected_fault) {
            .none => {
                const word = self.encodeRtdWord(self.temp_c);
                self.regs[Reg.rtd_msb] = @intCast((word >> 8) & 0xFF);
                self.regs[Reg.rtd_lsb] = @intCast(word & 0xFE);
                self.regs[Reg.fault_status] = 0x00;
                self.drdy_low = true;
            },
            .open => {
                // Open PT1000: full-scale 0x7FFF + fault bit (0xFFFF) + high threshold fault.
                self.regs[Reg.rtd_msb] = 0xFF;
                self.regs[Reg.rtd_lsb] = 0xFF;
                self.regs[Reg.fault_status] = FaultBits.rtd_high_thresh;
                self.drdy_low = true;
            },
            .short => {
                // Shorted PT1000: 0x0000 + fault bit (0x0001) + low threshold fault.
                self.regs[Reg.rtd_msb] = 0x00;
                self.regs[Reg.rtd_lsb] = 0x01;
                self.regs[Reg.fault_status] = FaultBits.rtd_low_thresh | FaultBits.rtdin_low;
                self.drdy_low = true;
            },
            .over_range => {
                const word = self.encodeRtdWord(190.0);
                self.regs[Reg.rtd_msb] = @intCast((word >> 8) & 0xFF);
                self.regs[Reg.rtd_lsb] = @intCast((word & 0xFE) | 0x01);
                self.regs[Reg.fault_status] = FaultBits.rtd_high_thresh;
                self.drdy_low = true;
            },
            .spi_dead => {
                self.regs[Reg.rtd_msb] = 0xFF;
                self.regs[Reg.rtd_lsb] = 0xFF;
                self.regs[Reg.fault_status] = 0xFF;
                self.drdy_low = false;
            },
        }
    }

    pub fn chipSelectDeassert(self: *Max31865) void {
        self.in_frame = false;
    }

    /// Exchange one SPI byte with the virtual MAX31865 (MSB-first register protocol).
    pub fn exchangeByte(self: *Max31865, tx: u8) u8 {
        self.spi_transfers += 1;
        if (self.injected_fault == .spi_dead) {
            return 0xFF;
        }
        if (!self.in_frame) {
            self.in_frame = true;
            self.write_mode = (tx & Reg.write_mask) != 0;
            self.reg_cursor = tx & 0x07;
            return 0x00;
        }
        const idx = self.reg_cursor & 0x07;
        self.reg_cursor = (self.reg_cursor + 1) & 0x07;
        if (self.write_mode) {
            if (idx == Reg.config) {
                if ((tx & (1 << 1)) != 0 and self.injected_fault == .none) {
                    self.regs[Reg.fault_status] = 0;
                }
                self.regs[Reg.config] = tx & ~@as(u8, (1 << 5) | (1 << 1));
            } else if (idx >= Reg.high_fault_msb and idx <= Reg.low_fault_lsb) {
                self.regs[idx] = tx;
            }
            return 0x00;
        }
        return self.regs[idx];
    }

    /// Convenience read snapshot for direct host/test inspection.
    pub fn sampleBytes(self: *const Max31865) struct { msb: u8, lsb: u8, fault_reg: u8, spi_ok: bool } {
        if (self.injected_fault == .spi_dead) {
            return .{ .msb = 0xFF, .lsb = 0xFF, .fault_reg = 0xFF, .spi_ok = false };
        }
        return .{
            .msb = self.regs[Reg.rtd_msb],
            .lsb = self.regs[Reg.rtd_lsb],
            .fault_reg = self.regs[Reg.fault_status],
            .spi_ok = true,
        };
    }
};

test "MAX31865 encodes 93 C PT1000 and serves SPI register bursts + open/short/dead faults" {
    var ic = Max31865.init(93.0);

    // Burst read starting at RTD MSB (0x01) -> [MSB, LSB, ...]
    ic.chipSelectDeassert();
    _ = ic.exchangeByte(Reg.rtd_msb);
    const msb = ic.exchangeByte(0x00);
    const lsb = ic.exchangeByte(0x00);
    ic.chipSelectDeassert();

    const adc15: u15 = @intCast(((@as(u16, msb) << 8) | lsb) >> 1);
    const r_ohm = (@as(f64, @floatFromInt(adc15)) * 4300.0) / 32768.0;
    try std.testing.expectApproxEqAbs(Max31865.celsiusToRtdOhm(93.0, 1000.0), r_ohm, 0.25);
    try std.testing.expectEqual(@as(u8, 0), lsb & 1);

    // Open fault -> 0xFF, 0xFF, fault_status = 0x80
    ic.injectFault(.open);
    _ = ic.exchangeByte(Reg.rtd_msb);
    try std.testing.expectEqual(@as(u8, 0xFF), ic.exchangeByte(0x00));
    try std.testing.expectEqual(@as(u8, 0xFF), ic.exchangeByte(0x00));
    ic.chipSelectDeassert();
    _ = ic.exchangeByte(Reg.fault_status);
    try std.testing.expectEqual(FaultBits.rtd_high_thresh, ic.exchangeByte(0x00));
    ic.chipSelectDeassert();

    // Short fault -> 0x00, 0x01, fault_status has rtd_low_thresh
    ic.injectFault(.short);
    _ = ic.exchangeByte(Reg.rtd_msb);
    try std.testing.expectEqual(@as(u8, 0x00), ic.exchangeByte(0x00));
    try std.testing.expectEqual(@as(u8, 0x01), ic.exchangeByte(0x00));
    ic.chipSelectDeassert();

    // SPI bus dead -> 0xFF everywhere
    ic.injectFault(.spi_dead);
    try std.testing.expectEqual(@as(u8, 0xFF), ic.exchangeByte(Reg.config));
    try std.testing.expectEqual(@as(u8, 0xFF), ic.exchangeByte(0x00));
}
