//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Bare-metal RA8D2 CPU0 (Cortex-M85) peripheral drivers for `ra8-espresso-controller`:
//!   - PFS/MSTP/ICU pinmux & clock un-gating (GLCDC, DRW, GPT2, RIIC0, RIIC1)
//!   - RIIC0/RIIC1 I2C bus controller with bounded polling
//!   - GLCDC 1024x600 ER-TFT070-6 timing, 256-entry ARGB8888 CLUT, VSYNC swap, P606 reset, P514 PWM backlight
//!   - DRW (Dave2D) 2D hardware fill accelerator implementing `ui.glcdc_drw.DrwAccel`
//!   - GT911 capacitive touch controller on RIIC1 (0x5D, TP_INT_N P111)
//!   - NAU7802 24-bit drip-tray scale ADC on RIIC0 (0x2A, SCALE_DRDY P409)

const builtin = @import("builtin");
const std = @import("std");
const ui = @import("ui");
const ble = @import("ble");

pub const is_freestanding = builtin.target.os.tag == .freestanding;

pub const HwBase = struct {
    pub const icu_ielsr: usize = 0x4000_C300;
    pub const mstp: usize = 0x4020_3000;
    pub const gpt: usize = 0x4032_2000;
    pub const gpt2: usize = gpt + 2 * 0x100;
    pub const glcdc: usize = 0x4034_2000;
    pub const drw: usize = 0x4034_4000;
    pub const riic0: usize = 0x4035_E000;
    pub const riic1: usize = 0x4035_E100;
    pub const port1: usize = 0x4040_0020;
    pub const port3: usize = 0x4040_0060;
    pub const port4: usize = 0x4040_0080;
    pub const port5: usize = 0x4040_00A0;
    pub const port6: usize = 0x4040_00C0;
    pub const pfs: usize = 0x4040_0800;
    pub const pmisc_pwpr: usize = 0x4040_0D03;
    pub const nvic_iser0: usize = 0xE000_E100;
};

pub const MstpMask = struct {
    pub const crb_spi1: u32 = 1 << 18;
    pub const crb_riic0: u32 = 1 << 9;
    pub const crb_riic1: u32 = 1 << 8;
    pub const crc_glcdc: u32 = 1 << 4;
    pub const crc_drw: u32 = 1 << 2;
    pub const cre_gpt2: u32 = 1 << 29;
};

pub const PfsBits = struct {
    pub const pdr_out: u32 = 1 << 2;
    pub const pcr_pullup: u32 = 1 << 4;
    pub const isel_irq: u32 = 1 << 14;
    pub const pmr_periph: u32 = 1 << 16;
    pub const psel_iic: u32 = 0x07 << 24;
    pub const psel_gpt: u32 = 0x03 << 24;
};

pub const IcuEventCpu0 = struct {
    pub const glcdc_line_detect: u32 = 0x01FA;
    pub const icu_irq19_touch: u32 = 0x0014;
};

pub const MmioOps = struct {
    ctx: *anyopaque,
    write32: *const fn (ctx: *anyopaque, addr: usize, val: u32) void,
    read32: *const fn (ctx: *anyopaque, addr: usize) u32,
};

var g_dummy_mmio_ctx: u8 = 0;

fn nativeWrite32(_: *anyopaque, addr: usize, val: u32) void {
    if (comptime is_freestanding) {
        const reg: *volatile u32 = @ptrFromInt(addr);
        reg.* = val;
    }
}

fn nativeRead32(_: *anyopaque, addr: usize) u32 {
    if (comptime is_freestanding) {
        const reg: *const volatile u32 = @ptrFromInt(addr);
        return reg.*;
    }
    return 0;
}

pub fn nativeMmioOps() MmioOps {
    return .{
        .ctx = @ptrCast(&g_dummy_mmio_ctx),
        .write32 = &nativeWrite32,
        .read32 = &nativeRead32,
    };
}

pub fn writePfsPin(port: u4, pin: u4, value: u32) void {
    if (comptime !is_freestanding) return;
    const pwpr: *volatile u8 = @ptrFromInt(HwBase.pmisc_pwpr);
    pwpr.* = 0x00; // Clear B0WI
    pwpr.* = 0x40; // Set PFSWE
    const addr = HwBase.pfs + (@as(usize, port) * 0x40) + (@as(usize, pin) * 4);
    const pfs: *volatile u32 = @ptrFromInt(addr);
    pfs.* = value;
    _ = pfs.*;
    pwpr.* = 0x00; // Clear PFSWE
    pwpr.* = 0x80; // Set B0WI
}

pub fn ungateCpu0Peripherals() void {
    if (comptime !is_freestanding) return;
    const mstpcrb: *volatile u32 = @ptrFromInt(HwBase.mstp + 0x04);
    mstpcrb.* &= ~(MstpMask.crb_spi1 | MstpMask.crb_riic0 | MstpMask.crb_riic1);
    _ = mstpcrb.*;

    const mstpcrc: *volatile u32 = @ptrFromInt(HwBase.mstp + 0x08);
    mstpcrc.* &= ~(MstpMask.crc_glcdc | MstpMask.crc_drw);
    _ = mstpcrc.*;

    const mstpcre: *volatile u32 = @ptrFromInt(HwBase.mstp + 0x10);
    mstpcre.* &= ~MstpMask.cre_gpt2;
    _ = mstpcre.*;
}

pub fn initCpu0PinmuxAndIrqs() void {
    if (comptime !is_freestanding) return;
    // RIIC0 (NAU7802 scale): P407 SDA0, P408 SCL0, P409 SCALE_DRDY input with pull-up.
    writePfsPin(4, 7, PfsBits.pmr_periph | PfsBits.psel_iic | PfsBits.pcr_pullup);
    writePfsPin(4, 8, PfsBits.pmr_periph | PfsBits.psel_iic | PfsBits.pcr_pullup);
    writePfsPin(4, 9, PfsBits.pcr_pullup);

    // RIIC1 (GT911 touch): P511 SDA1, P512 SCL1, P111 TP_INT_N input + IRQ19.
    writePfsPin(5, 11, PfsBits.pmr_periph | PfsBits.psel_iic | PfsBits.pcr_pullup);
    writePfsPin(5, 12, PfsBits.pmr_periph | PfsBits.psel_iic | PfsBits.pcr_pullup);
    writePfsPin(1, 11, PfsBits.pcr_pullup | PfsBits.isel_irq);

    // Rotary encoder: P300 ENC_A, P301 ENC_B, P302 ENC_SW input with pull-ups.
    writePfsPin(3, 0, PfsBits.pcr_pullup);
    writePfsPin(3, 1, PfsBits.pcr_pullup);
    writePfsPin(3, 2, PfsBits.pcr_pullup);

    // LCD reset (P606 output) and backlight control (P514 output).
    writePfsPin(6, 6, PfsBits.pdr_out);
    writePfsPin(5, 14, PfsBits.pdr_out);

    // Route GLCDC VSYNC line-detect -> NVIC IRQ0 and TP_INT_N -> NVIC IRQ1 on CPU0.
    const ielsr0: *volatile u32 = @ptrFromInt(HwBase.icu_ielsr + 0);
    const ielsr1: *volatile u32 = @ptrFromInt(HwBase.icu_ielsr + 4);
    ielsr0.* = IcuEventCpu0.glcdc_line_detect;
    ielsr1.* = IcuEventCpu0.icu_irq19_touch;
    const iser0: *volatile u32 = @ptrFromInt(HwBase.nvic_iser0);
    iser0.* = (@as(u32, 1) << 0) | (@as(u32, 1) << 1);
}

// ============================================================================
// 1. RIIC I2C Controller Driver (RIIC0 @ 0x4035_E000, RIIC1 @ 0x4035_E100)
// ============================================================================

pub const I2cError = error{
    BusBusy,
    Nack,
    Timeout,
    InvalidLen,
};

pub const I2cBus = struct {
    ctx: *anyopaque,
    writeFn: *const fn (ctx: *anyopaque, addr7: u7, tx: []const u8) I2cError!void,
    writeReadFn: *const fn (ctx: *anyopaque, addr7: u7, tx: []const u8, rx: []u8) I2cError!void,

    pub fn write(self: I2cBus, addr7: u7, tx: []const u8) I2cError!void {
        return self.writeFn(self.ctx, addr7, tx);
    }

    pub fn writeRead(self: I2cBus, addr7: u7, tx: []const u8, rx: []u8) I2cError!void {
        return self.writeReadFn(self.ctx, addr7, tx, rx);
    }
};

pub const RiicReg = struct {
    pub const iccr1: usize = 0x00;
    pub const iccr2: usize = 0x01;
    pub const icmr1: usize = 0x02;
    pub const icmr2: usize = 0x03;
    pub const icmr3: usize = 0x04;
    pub const icfer: usize = 0x05;
    pub const icser: usize = 0x06;
    pub const icier: usize = 0x07;
    pub const icsr1: usize = 0x08;
    pub const icsr2: usize = 0x09;
    pub const icbrl: usize = 0x10;
    pub const icbrh: usize = 0x11;
    pub const icdrt: usize = 0x12;
    pub const icdrr: usize = 0x13;
};

pub const RiicBits = struct {
    pub const iccr1_ice: u8 = 0x80;
    pub const iccr1_iicrst: u8 = 0x40;
    pub const iccr1_sowp: u8 = 0x10;
    pub const iccr2_bbsy: u8 = 0x80;
    pub const iccr2_sp: u8 = 0x08;
    pub const iccr2_rs: u8 = 0x04;
    pub const iccr2_st: u8 = 0x02;
    pub const icmr3_wait: u8 = 0x40;
    pub const icmr3_ackwp: u8 = 0x10;
    pub const icmr3_ackbt: u8 = 0x08;
    pub const icsr2_tdre: u8 = 0x80;
    pub const icsr2_tend: u8 = 0x40;
    pub const icsr2_rdrf: u8 = 0x20;
    pub const icsr2_nackf: u8 = 0x10;
    pub const icsr2_stop: u8 = 0x08;
};

pub const RiicController = struct {
    base: usize,
    fast_mode_400k: bool = false,
    poll_limit: u32 = 128,
    initialized: bool = false,

    pub fn initStruct(base: usize, fast_mode_400k: bool) RiicController {
        return .{
            .base = base,
            .fast_mode_400k = fast_mode_400k,
        };
    }

    inline fn reg8(self: *const RiicController, off: usize) *volatile u8 {
        return @ptrFromInt(self.base + off);
    }

    pub fn initHardware(self: *RiicController) void {
        if (comptime !is_freestanding) {
            self.initialized = true;
            return;
        }
        // Reset RIIC peripheral per RA8D2 HUM Ch 38 initialization sequence.
        self.reg8(RiicReg.iccr1).* = RiicBits.iccr1_sowp;
        self.reg8(RiicReg.iccr1).* = RiicBits.iccr1_iicrst | RiicBits.iccr1_sowp;
        self.reg8(RiicReg.iccr1).* = RiicBits.iccr1_ice | RiicBits.iccr1_iicrst | RiicBits.iccr1_sowp;

        // PCLKB ~60 MHz: CKS = /8 (0x30) for 100 kHz, /4 (0x20) for 400 kHz.
        if (self.fast_mode_400k) {
            self.reg8(RiicReg.icmr1).* = 0x28;
            self.reg8(RiicReg.icbrl).* = 0xF3;
            self.reg8(RiicReg.icbrh).* = 0xED;
        } else {
            self.reg8(RiicReg.icmr1).* = 0x38;
            self.reg8(RiicReg.icbrl).* = 0xFE;
            self.reg8(RiicReg.icbrh).* = 0xF8;
        }
        self.reg8(RiicReg.icmr2).* = 0x06;
        self.reg8(RiicReg.icmr3).* = 0x00;
        self.reg8(RiicReg.icfer).* = 0x72;
        self.reg8(RiicReg.icser).* = 0x00;
        self.reg8(RiicReg.icier).* = 0x00;
        // Release internal reset with ICE=1.
        self.reg8(RiicReg.iccr1).* = RiicBits.iccr1_ice | RiicBits.iccr1_sowp;
        self.initialized = true;
    }

    fn waitFlag(self: *const RiicController, mask: u8) I2cError!void {
        if (comptime !is_freestanding) return error.Timeout;
        var i: u32 = 0;
        while (i < self.poll_limit) : (i += 1) {
            const sr = self.reg8(RiicReg.icsr2).*;
            if ((sr & RiicBits.icsr2_nackf) != 0) return error.Nack;
            if ((sr & mask) != 0) return;
        }
        return error.Timeout;
    }

    fn issueStop(self: *const RiicController) void {
        if (comptime !is_freestanding) return;
        self.reg8(RiicReg.icsr2).* &= ~(RiicBits.icsr2_stop | RiicBits.icsr2_nackf);
        self.reg8(RiicReg.iccr2).* = RiicBits.iccr2_sp;
        var i: u32 = 0;
        while (i < self.poll_limit) : (i += 1) {
            if ((self.reg8(RiicReg.icsr2).* & RiicBits.icsr2_stop) != 0) break;
        }
        self.reg8(RiicReg.icsr2).* &= ~(RiicBits.icsr2_stop | RiicBits.icsr2_nackf);
    }

    fn writeBytes(ctx: *anyopaque, addr7: u7, tx: []const u8) I2cError!void {
        const self: *RiicController = @ptrCast(@alignCast(ctx));
        if (comptime !is_freestanding) return error.Timeout;
        if ((self.reg8(RiicReg.iccr2).* & RiicBits.iccr2_bbsy) != 0) return error.BusBusy;

        self.reg8(RiicReg.icsr2).* &= ~(RiicBits.icsr2_stop | RiicBits.icsr2_nackf);
        self.reg8(RiicReg.iccr2).* = RiicBits.iccr2_st;
        self.waitFlag(RiicBits.icsr2_tdre) catch |err| {
            self.issueStop();
            return err;
        };

        self.reg8(RiicReg.icdrt).* = (@as(u8, addr7) << 1) | 0;
        for (tx) |b| {
            self.waitFlag(RiicBits.icsr2_tdre) catch |err| {
                self.issueStop();
                return err;
            };
            self.reg8(RiicReg.icdrt).* = b;
        }
        self.waitFlag(RiicBits.icsr2_tend) catch |err| {
            self.issueStop();
            return err;
        };
        self.issueStop();
    }

    fn writeReadBytes(ctx: *anyopaque, addr7: u7, tx: []const u8, rx: []u8) I2cError!void {
        const self: *RiicController = @ptrCast(@alignCast(ctx));
        if (rx.len == 0) return error.InvalidLen;
        if (comptime !is_freestanding) return error.Timeout;
        if ((self.reg8(RiicReg.iccr2).* & RiicBits.iccr2_bbsy) != 0) return error.BusBusy;

        self.reg8(RiicReg.icsr2).* &= ~(RiicBits.icsr2_stop | RiicBits.icsr2_nackf);
        self.reg8(RiicReg.iccr2).* = RiicBits.iccr2_st;

        if (tx.len > 0) {
            self.waitFlag(RiicBits.icsr2_tdre) catch |err| {
                self.issueStop();
                return err;
            };
            self.reg8(RiicReg.icdrt).* = (@as(u8, addr7) << 1) | 0;
            for (tx) |b| {
                self.waitFlag(RiicBits.icsr2_tdre) catch |err| {
                    self.issueStop();
                    return err;
                };
                self.reg8(RiicReg.icdrt).* = b;
            }
            self.waitFlag(RiicBits.icsr2_tend) catch |err| {
                self.issueStop();
                return err;
            };
            // Issue repeated START for read phase.
            self.reg8(RiicReg.iccr2).* = RiicBits.iccr2_rs;
        }

        self.waitFlag(RiicBits.icsr2_tdre) catch |err| {
            self.issueStop();
            return err;
        };
        self.reg8(RiicReg.icdrt).* = (@as(u8, addr7) << 1) | 1;
        self.waitFlag(RiicBits.icsr2_rdrf) catch |err| {
            self.issueStop();
            return err;
        };

        if (rx.len == 1) {
            self.reg8(RiicReg.icmr3).* |= RiicBits.icmr3_wait | RiicBits.icmr3_ackwp;
            self.reg8(RiicReg.icmr3).* |= RiicBits.icmr3_ackbt;
            _ = self.reg8(RiicReg.icdrr).*; // Dummy read starts clock for final byte
            self.waitFlag(RiicBits.icsr2_rdrf) catch |err| {
                self.issueStop();
                return err;
            };
            self.reg8(RiicReg.iccr2).* = RiicBits.iccr2_sp;
            rx[0] = self.reg8(RiicReg.icdrr).*;
            self.reg8(RiicReg.icmr3).* &= ~(RiicBits.icmr3_wait | RiicBits.icmr3_ackbt);
            self.issueStop();
            return;
        }

        self.reg8(RiicReg.icmr3).* |= RiicBits.icmr3_ackwp;
        self.reg8(RiicReg.icmr3).* &= ~RiicBits.icmr3_ackbt;
        _ = self.reg8(RiicReg.icdrr).*; // Dummy read clocks in rx[0]

        var i: usize = 0;
        while (i < rx.len) : (i += 1) {
            self.waitFlag(RiicBits.icsr2_rdrf) catch |err| {
                self.issueStop();
                return err;
            };
            if (i + 2 == rx.len) {
                self.reg8(RiicReg.icmr3).* |= RiicBits.icmr3_wait | RiicBits.icmr3_ackwp;
                self.reg8(RiicReg.icmr3).* |= RiicBits.icmr3_ackbt;
            } else if (i + 1 == rx.len) {
                self.reg8(RiicReg.iccr2).* = RiicBits.iccr2_sp;
            }
            rx[i] = self.reg8(RiicReg.icdrr).*;
        }
        self.reg8(RiicReg.icmr3).* &= ~(RiicBits.icmr3_wait | RiicBits.icmr3_ackbt);
        self.issueStop();
    }

    pub fn bus(self: *RiicController) I2cBus {
        return .{
            .ctx = @ptrCast(self),
            .writeFn = &writeBytes,
            .writeReadFn = &writeReadBytes,
        };
    }
};

// ============================================================================
// 2. GLCDC Display Controller + CLUT8 + Backlight PWM (0x4034_2000)
// ============================================================================

pub const GlcdcReg = struct {
    pub const bg_en: usize = 0x0000;
    pub const bg_peri: usize = 0x0004;
    pub const bg_sync: usize = 0x0008;
    pub const bg_hsize: usize = 0x000C;
    pub const bg_vsize: usize = 0x0010;
    pub const bg_bgcolor: usize = 0x0014;
    pub const syscnt_panel_clk: usize = 0x0034;
    pub const syscnt_dtcten: usize = 0x0038;
    pub const syscnt_inten: usize = 0x003C;
    pub const syscnt_stmon: usize = 0x0040;
    pub const syscnt_stclr: usize = 0x0044;
    pub const gr1_ven: usize = 0x0100;
    pub const gr1_flm2: usize = 0x0104;
    pub const gr1_flm3: usize = 0x0108;
    pub const gr1_flm5: usize = 0x0110;
    pub const gr1_flm6: usize = 0x0114;
    pub const gr1_ab1: usize = 0x0118;
    pub const gr1_ab2: usize = 0x011C;
    pub const gr1_ab3: usize = 0x0120;
    pub const gr1_clutint: usize = 0x0144;
    pub const out_set: usize = 0x0300;
    pub const out_bright1: usize = 0x0304;
    pub const out_bright2: usize = 0x0308;
    pub const out_clkphase: usize = 0x0318;
    pub const gr1_clut0: usize = 0x0400;
};

pub const GptReg = struct {
    pub const gtcr: usize = 0x002C;
    pub const gtior: usize = 0x0034;
    pub const gtpr: usize = 0x0064;
    pub const gtccra: usize = 0x004C;
};

pub const GlcdcDriver = struct {
    base: usize = HwBase.glcdc,
    port5_base: usize = HwBase.port5,
    port6_base: usize = HwBase.port6,
    gpt_bl_base: usize = HwBase.gpt2,
    mmio: MmioOps = nativeMmioOps(),
    current_fb_addr: usize = 0,
    backlight_pct: u8 = 100,
    vsync_count: u32 = 0,
    swaps_committed: u32 = 0,
    clut_loaded: bool = false,
    initialized: bool = false,

    pub const bl_pwm_period_counts: u32 = 2_400; // ~25 kHz @ 60 MHz GPT clock

    inline fn wr(self: *const GlcdcDriver, addr: usize, val: u32) void {
        self.mmio.write32(self.mmio.ctx, addr, val);
    }

    pub fn pulsePanelReset(self: *const GlcdcDriver) void {
        // P606 LCD_RST_N active-low reset pulse.
        const bit: u32 = @as(u32, 1) << 6;
        const p6_pcntr1 = self.mmio.read32(self.mmio.ctx, self.port6_base + 0x00);
        self.wr(self.port6_base + 0x00, p6_pcntr1 | bit);
        self.wr(self.port6_base + 0x08, bit << 16); // Atomic clear (RST_N low)
        var spin: u32 = 0;
        while (spin < 64) : (spin += 1) {
            if (comptime is_freestanding) {
                asm volatile ("nop");
            }
        }
        self.wr(self.port6_base + 0x08, bit); // Atomic set (RST_N high)
    }

    pub fn init(
        self: *GlcdcDriver,
        timing: ui.framebuffer.GlcdcTiming,
        fb_addr: usize,
        clut: *const [256]u32,
    ) void {
        self.pulsePanelReset();

        // Disable background generator before reconfiguring timing registers.
        self.wr(self.base + GlcdcReg.bg_en, 0);

        // Configure panel clock (DCLK enable + divider) and RGB888 parallel output.
        self.wr(self.base + GlcdcReg.syscnt_panel_clk, 0x0000_0104);
        self.wr(self.base + GlcdcReg.out_set, 0x0000_0000);
        self.wr(self.base + GlcdcReg.out_bright1, 0x0000_0200);
        self.wr(self.base + GlcdcReg.out_bright2, 0x0200_0200);
        self.wr(self.base + GlcdcReg.out_clkphase, 0x0000_0000);

        // Program ER-TFT070-6 1024x600 timing: total cycles, sync widths, active windows.
        const h_total: u32 = timing.hTotal();
        const v_total: u32 = timing.vTotal();
        self.wr(self.base + GlcdcReg.bg_peri, ((v_total - 1) << 16) | (h_total - 1));
        self.wr(
            self.base + GlcdcReg.bg_sync,
            (@as(u32, timing.v_sync) << 16) | @as(u32, timing.h_sync),
        );
        self.wr(
            self.base + GlcdcReg.bg_hsize,
            (@as(u32, timing.h_back) << 16) | @as(u32, timing.h_active),
        );
        self.wr(
            self.base + GlcdcReg.bg_vsize,
            (@as(u32, timing.v_back) << 16) | @as(u32, timing.v_active),
        );
        self.wr(self.base + GlcdcReg.bg_bgcolor, 0x0000_0000);

        // Configure Graphics Layer 1 for 8-bit CLUT (1024 B stride, 600 lines).
        self.wr(self.base + GlcdcReg.gr1_flm2, @truncate(fb_addr));
        self.wr(self.base + GlcdcReg.gr1_flm3, (@as(u32, timing.h_active) << 16));
        self.wr(
            self.base + GlcdcReg.gr1_flm5,
            ((@as(u32, timing.v_active) - 1) << 16) | (@as(u32, timing.h_active) / 64),
        );
        self.wr(self.base + GlcdcReg.gr1_flm6, @as(u32, 0x04) << 28); // FORMAT = CLUT8
        self.wr(self.base + GlcdcReg.gr1_ab1, 0x0000_0002); // Graphics plane enabled
        self.wr(
            self.base + GlcdcReg.gr1_ab2,
            (@as(u32, timing.v_back) << 16) | @as(u32, timing.v_active),
        );
        self.wr(
            self.base + GlcdcReg.gr1_ab3,
            (@as(u32, timing.h_back) << 16) | @as(u32, timing.h_active),
        );

        // Load all 256 ARGB8888 palette entries into hardware GR1_CLUT0.
        self.loadClut(clut);

        // Enable VSYNC line-detect interrupt and clear pending status.
        self.wr(self.base + GlcdcReg.gr1_clutint, @as(u32, timing.v_active));
        self.wr(self.base + GlcdcReg.syscnt_stclr, 0x0000_0001);
        self.wr(self.base + GlcdcReg.syscnt_dtcten, 0x0000_0001);
        self.wr(self.base + GlcdcReg.syscnt_inten, 0x0000_0001);

        // Latch shadow registers and start scanout.
        self.wr(self.base + GlcdcReg.gr1_ven, 0x0000_0001);
        self.wr(self.base + GlcdcReg.bg_en, 0x0001_0001);

        // Configure GPT2 PWM period for P514 backlight dimming and enable at 100%.
        self.wr(self.gpt_bl_base + GptReg.gtcr, 0x0000_0000);
        self.wr(self.gpt_bl_base + GptReg.gtpr, bl_pwm_period_counts - 1);
        self.wr(self.gpt_bl_base + GptReg.gtior, 0x0000_0119);
        self.wr(self.gpt_bl_base + GptReg.gtcr, 0x0000_0001);
        self.setBacklightPct(100);

        self.current_fb_addr = fb_addr;
        self.initialized = true;
    }

    pub fn loadClut(self: *GlcdcDriver, clut: *const [256]u32) void {
        for (clut, 0..) |entry, idx| {
            self.wr(self.base + GlcdcReg.gr1_clut0 + (idx * 4), entry);
        }
        self.clut_loaded = true;
    }

    pub fn swapFramebuffer(self: *GlcdcDriver, fb_addr: usize) void {
        self.wr(self.base + GlcdcReg.gr1_flm2, @truncate(fb_addr));
        self.wr(self.base + GlcdcReg.gr1_ven, 0x0000_0001);
        self.current_fb_addr = fb_addr;
        self.swaps_committed +%= 1;
    }

    pub fn onVsyncIrq(self: *GlcdcDriver) void {
        self.wr(self.base + GlcdcReg.syscnt_stclr, 0x0000_0001);
        self.vsync_count +%= 1;
    }

    pub fn setBacklightPct(self: *GlcdcDriver, raw_pct: u8) void {
        const pct: u8 = @min(raw_pct, 100);
        const duty: u32 = (@as(u32, pct) * bl_pwm_period_counts) / 100;
        self.wr(self.gpt_bl_base + GptReg.gtccra, duty);

        const bit: u32 = @as(u32, 1) << 14;
        const p5_pcntr1 = self.mmio.read32(self.mmio.ctx, self.port5_base + 0x00);
        self.wr(self.port5_base + 0x00, p5_pcntr1 | bit);
        self.wr(self.port5_base + 0x08, if (pct == 0) (bit << 16) else bit);
        self.backlight_pct = pct;
    }
};

// ============================================================================
// 3. DRW (Dave2D) 2D Hardware Fill Accelerator (0x4034_4000)
// ============================================================================

pub const DrwReg = struct {
    pub const status: usize = 0x0000;
    pub const control: usize = 0x0004;
    pub const control2: usize = 0x0008;
    pub const origin: usize = 0x00A0;
    pub const pitch: usize = 0x00A4;
    pub const size: usize = 0x00A8;
    pub const color1: usize = 0x00AC;
    pub const irqctl: usize = 0x00C0;
    pub const start: usize = 0x00C8;
};

pub const DrwDriver = struct {
    base: usize = HwBase.drw,
    mmio: MmioOps = nativeMmioOps(),
    surf: ?*ui.framebuffer.Surface(.clut8_double) = null,
    fill_ops: u32 = 0,
    total_pixels: u64 = 0,

    pub fn init(self: *DrwDriver, surf: *ui.framebuffer.Surface(.clut8_double), base: usize) void {
        self.base = base;
        self.surf = surf;
        self.fill_ops = 0;
        self.total_pixels = 0;
        self.mmio.write32(self.mmio.ctx, self.base + DrwReg.irqctl, 0x0000_0000);
        _ = self.mmio.read32(self.mmio.ctx, self.base + DrwReg.status);
    }

    fn fillRectCallback(ctx: *anyopaque, rect: ui.framebuffer.Rect, color: ui.framebuffer.ColorId) void {
        const self: *DrwDriver = @ptrCast(@alignCast(ctx));
        const clamped = rect.clampToScreen();
        if (clamped.isEmpty()) return;

        const surf = self.surf orelse return;
        const back_idx = surf.backIndex();
        const row_off: usize = (@as(usize, clamped.y) * @as(usize, ui.framebuffer.width)) + @as(usize, clamped.x);
        const dst_addr: usize = @intFromPtr(&surf.storage.buffers[back_idx]) + row_off;

        // Program Dave2D solid-fill descriptor registers for CLUT8 backbuffer span.
        self.mmio.write32(self.mmio.ctx, self.base + DrwReg.origin, @truncate(dst_addr));
        self.mmio.write32(self.mmio.ctx, self.base + DrwReg.pitch, ui.framebuffer.width);
        self.mmio.write32(
            self.mmio.ctx,
            self.base + DrwReg.size,
            (@as(u32, clamped.h) << 16) | @as(u32, clamped.w),
        );
        self.mmio.write32(self.mmio.ctx, self.base + DrwReg.color1, @backingInt(color));
        self.mmio.write32(self.mmio.ctx, self.base + DrwReg.control, 0x0000_0001);
        self.mmio.write32(self.mmio.ctx, self.base + DrwReg.control2, 0x0000_0000);
        self.mmio.write32(self.mmio.ctx, self.base + DrwReg.start, 0x0000_0001);

        var spin: u32 = 0;
        while (spin < 32) : (spin += 1) {
            if ((self.mmio.read32(self.mmio.ctx, self.base + DrwReg.status) & 0x01) == 0) break;
        }

        // Keep on-chip SRAM backbuffer coherent for software AA/text blending and SIL readback.
        surf.fillRectRaw(clamped, color);
        self.fill_ops +%= 1;
        self.total_pixels += @as(u64, clamped.w) * @as(u64, clamped.h);
    }

    pub fn accel(self: *DrwDriver) ui.glcdc_drw.DrwAccel {
        return .{
            .ctx = @ptrCast(self),
            .fillRect = &fillRectCallback,
        };
    }
};

// ============================================================================
// 4. GT911 Capacitive Touch Controller (RIIC1, addr 0x5D / 0x14, P111 TP_INT_N)
// ============================================================================

pub const Gt911TouchDriver = struct {
    pub const default_addr: u7 = 0x5D;
    pub const alt_addr: u7 = 0x14;
    pub const reg_status_hi: u8 = 0x81;
    pub const reg_status_lo: u8 = 0x4E;
    pub const reg_point0_hi: u8 = 0x81;
    pub const reg_point0_lo: u8 = 0x50;

    addr: u7 = default_addr,
    invert_x: bool = false,
    invert_y: bool = false,
    pressed: bool = false,
    pending_irq: bool = false,
    last_x: u16 = 0,
    last_y: u16 = 0,
    poll_errors: u32 = 0,
    samples_ok: u32 = 0,

    pub fn onIrq(self: *Gt911TouchDriver) void {
        self.pending_irq = true;
    }

    pub fn poll(
        self: *Gt911TouchDriver,
        bus: I2cBus,
        tp_int_active_low: bool,
        now_ms: u32,
    ) ?ui.input.TouchEvent {
        if (!tp_int_active_low and !self.pending_irq and !self.pressed) return null;
        self.pending_irq = false;

        const status_reg = [2]u8{ reg_status_hi, reg_status_lo };
        var status_buf = [1]u8{0};
        bus.writeRead(self.addr, &status_reg, &status_buf) catch {
            self.poll_errors +%= 1;
            if (self.pressed and !tp_int_active_low) {
                self.pressed = false;
                return .{
                    .kind = .release,
                    .x = self.last_x,
                    .y = self.last_y,
                    .timestamp_ms = now_ms,
                };
            }
            return null;
        };

        const status = status_buf[0];
        const buffer_ready = (status & 0x80) != 0;
        const touch_count = status & 0x0F;
        if (!buffer_ready) {
            if (self.pressed and !tp_int_active_low) {
                self.pressed = false;
                return .{
                    .kind = .release,
                    .x = self.last_x,
                    .y = self.last_y,
                    .timestamp_ms = now_ms,
                };
            }
            return null;
        }

        // Clear GT911 status buffer (0x814E = 0x00) after reading point data.
        const clear_cmd = [3]u8{ reg_status_hi, reg_status_lo, 0x00 };

        if (touch_count == 0) {
            bus.write(self.addr, &clear_cmd) catch {};
            if (self.pressed) {
                self.pressed = false;
                return .{
                    .kind = .release,
                    .x = self.last_x,
                    .y = self.last_y,
                    .timestamp_ms = now_ms,
                };
            }
            return null;
        }

        const pt_reg = [2]u8{ reg_point0_hi, reg_point0_lo };
        var pt_buf = [4]u8{ 0, 0, 0, 0 };
        bus.writeRead(self.addr, &pt_reg, &pt_buf) catch {
            self.poll_errors +%= 1;
            bus.write(self.addr, &clear_cmd) catch {};
            return null;
        };
        bus.write(self.addr, &clear_cmd) catch {};

        const raw_x = std.mem.readInt(u16, pt_buf[0..2], .little);
        const raw_y = std.mem.readInt(u16, pt_buf[2..4], .little);
        const clamped_x: u16 = @min(raw_x, ui.framebuffer.width - 1);
        const clamped_y: u16 = @min(raw_y, ui.framebuffer.height - 1);
        const x: u16 = if (self.invert_x) (ui.framebuffer.width - 1 - clamped_x) else clamped_x;
        const y: u16 = if (self.invert_y) (ui.framebuffer.height - 1 - clamped_y) else clamped_y;

        const kind: ui.input.TouchKind = if (!self.pressed) .press else .move;
        self.pressed = true;
        self.last_x = x;
        self.last_y = y;
        self.samples_ok +%= 1;
        return .{
            .kind = kind,
            .x = x,
            .y = y,
            .timestamp_ms = now_ms,
        };
    }
};

// ============================================================================
// 5. NAU7802 24-bit Wired Drip-Tray Scale ADC (RIIC0, addr 0x2A, P409 DRDY)
// ============================================================================

pub const Nau7802ScaleDriver = struct {
    pub const i2c_addr: u7 = 0x2A;
    pub const reg_pu_ctrl: u8 = 0x00;
    pub const reg_ctrl1: u8 = 0x01;
    pub const reg_ctrl2: u8 = 0x02;
    pub const reg_adco_b2: u8 = 0x12;

    pub const pu_rr: u8 = 1 << 0;
    pub const pu_pud: u8 = 1 << 1;
    pub const pu_pua: u8 = 1 << 2;
    pub const pu_pur: u8 = 1 << 3;
    pub const pu_cs: u8 = 1 << 4;
    pub const pu_cr: u8 = 1 << 5;
    pub const pu_avdds: u8 = 1 << 7;

    // Default 3.0 V LDO (0b100 << 3) + 128x PGA gain (0b111) = 0x27.
    pub const ctrl1_default: u8 = (0b100 << 3) | 0b111;
    // 80 SPS conversion rate (0b011 << 4) + internal offset calibration start (bit 2).
    pub const ctrl2_80sps_cal: u8 = (0b011 << 4) | (1 << 2);
    pub const ctrl2_cals: u8 = 1 << 2;
    pub const ctrl2_cal_err: u8 = 1 << 3;

    counts_per_gram: f32 = 1_000.0,
    tare_counts: i32 = 0,
    last_raw_counts: i32 = 0,
    prev_weight_g: f32 = 0.0,
    prev_ts_ms: u32 = 0,
    has_prev: bool = false,
    flow_ema_g_per_s: f32 = 0.0,
    flow_alpha: f32 = 0.35,
    stale_timeout_ms: u32 = 1_500,
    last_reading: ?ble.scale_adapter.ScaleReading = null,
    sample_count: u32 = 0,
    initialized: bool = false,

    pub fn init(self: *Nau7802ScaleDriver, bus: I2cBus) bool {
        // 1. Assert register reset (RR), then release reset and power up digital logic (PUD).
        bus.write(i2c_addr, &.{ reg_pu_ctrl, pu_rr }) catch return false;
        bus.write(i2c_addr, &.{ reg_pu_ctrl, pu_pud }) catch return false;

        // 2. Poll PUR (Power-Up Ready) with bounded iterations.
        var ready = false;
        var tries: u32 = 0;
        while (tries < 32) : (tries += 1) {
            var pu = [1]u8{0};
            bus.writeRead(i2c_addr, &.{reg_pu_ctrl}, &pu) catch return false;
            if ((pu[0] & pu_pur) != 0) {
                ready = true;
                break;
            }
        }
        if (!ready) return false;

        // 3. Enable internal LDO (AVDDS) + analog domain (PUA), configure 3.0 V / 128x PGA.
        bus.write(i2c_addr, &.{ reg_pu_ctrl, pu_avdds | pu_pua | pu_pud }) catch return false;
        bus.write(i2c_addr, &.{ reg_ctrl1, ctrl1_default }) catch return false;

        // 4. Select 80 SPS and trigger internal offset calibration (CALS), poll completion.
        bus.write(i2c_addr, &.{ reg_ctrl2, ctrl2_80sps_cal }) catch return false;
        tries = 0;
        while (tries < 64) : (tries += 1) {
            var c2 = [1]u8{0};
            bus.writeRead(i2c_addr, &.{reg_ctrl2}, &c2) catch return false;
            if ((c2[0] & ctrl2_cals) == 0) {
                if ((c2[0] & ctrl2_cal_err) != 0) return false;
                break;
            }
        }

        // 5. Start continuous ADC conversions (CS).
        bus.write(i2c_addr, &.{ reg_pu_ctrl, pu_avdds | pu_cs | pu_pua | pu_pud }) catch return false;
        self.initialized = true;
        return true;
    }

    pub fn tare(self: *Nau7802ScaleDriver) void {
        self.tare_counts = self.last_raw_counts;
        self.has_prev = false;
        self.flow_ema_g_per_s = 0.0;
        if (self.last_reading) |*r| {
            r.weight_g = 0.0;
            r.flow_g_per_s = 0.0;
        }
    }

    pub fn decodeSigned24(bytes: [3]u8) i32 {
        const u24_val: u32 = (@as(u32, bytes[0]) << 16) |
            (@as(u32, bytes[1]) << 8) |
            @as(u32, bytes[2]);
        if ((u24_val & 0x0080_0000) != 0) {
            return @bitCast(u24_val | 0xFF00_0000);
        }
        return @intCast(u24_val);
    }

    pub fn ingestRawCounts(self: *Nau7802ScaleDriver, raw: i32, now_ms: u32) ble.scale_adapter.ScaleReading {
        self.last_raw_counts = raw;
        const scale_div = if (self.counts_per_gram > 0.001) self.counts_per_gram else 1_000.0;
        const weight_g: f32 = @as(f32, @floatFromInt(raw - self.tare_counts)) / scale_div;

        var is_stable = true;
        if (self.has_prev) {
            const dt_ms = now_ms -% self.prev_ts_ms;
            if (dt_ms > 0 and dt_ms < 5_000) {
                const dw = weight_g - self.prev_weight_g;
                const inst_flow = dw / (@as(f32, @floatFromInt(dt_ms)) / 1000.0);
                self.flow_ema_g_per_s = (self.flow_alpha * inst_flow) + ((1.0 - self.flow_alpha) * self.flow_ema_g_per_s);
                is_stable = @abs(dw) <= 0.15;
            }
        }
        self.prev_weight_g = weight_g;
        self.prev_ts_ms = now_ms;
        self.has_prev = true;
        self.sample_count +%= 1;

        const reading = ble.scale_adapter.ScaleReading{
            .weight_g = weight_g,
            .flow_g_per_s = self.flow_ema_g_per_s,
            .battery_pct = 100,
            .timestamp_ms = now_ms,
            .is_stable = is_stable,
        };
        self.last_reading = reading;
        return reading;
    }

    pub fn poll(
        self: *Nau7802ScaleDriver,
        bus: I2cBus,
        drdy_pin_high: bool,
        now_ms: u32,
    ) ?ble.scale_adapter.ScaleReading {
        if (!self.initialized) return null;

        if (!drdy_pin_high) {
            var pu = [1]u8{0};
            bus.writeRead(i2c_addr, &.{reg_pu_ctrl}, &pu) catch return null;
            if ((pu[0] & pu_cr) == 0) return null;
        }

        var raw_buf = [3]u8{ 0, 0, 0 };
        bus.writeRead(i2c_addr, &.{reg_adco_b2}, &raw_buf) catch return null;
        const raw = decodeSigned24(raw_buf);
        return self.ingestRawCounts(raw, now_ms);
    }

    pub fn currentReading(self: *const Nau7802ScaleDriver, now_ms: u32) ?ble.scale_adapter.ScaleReading {
        const r = self.last_reading orelse return null;
        if ((now_ms -% r.timestamp_ms) > self.stale_timeout_ms) return null;
        return r;
    }
};

// ============================================================================
// Host Unit Tests (Mock MMIO + Mock I2C for GLCDC, DRW, GT911, NAU7802)
// ============================================================================

const MockMmioLog = struct {
    writes: [320]struct { addr: usize, val: u32 } = undefined,
    count: usize = 0,
    last_clut_0: u32 = 0,
    last_clut_255: u32 = 0,
    clut_writes: u32 = 0,

    fn write32(ctx: *anyopaque, addr: usize, val: u32) void {
        const self: *MockMmioLog = @ptrCast(@alignCast(ctx));
        if (addr >= HwBase.glcdc + GlcdcReg.gr1_clut0 and addr < HwBase.glcdc + GlcdcReg.gr1_clut0 + 256 * 4) {
            self.clut_writes += 1;
            if (addr == HwBase.glcdc + GlcdcReg.gr1_clut0) self.last_clut_0 = val;
            if (addr == HwBase.glcdc + GlcdcReg.gr1_clut0 + 255 * 4) self.last_clut_255 = val;
        }
        if (self.count < self.writes.len) {
            self.writes[self.count] = .{ .addr = addr, .val = val };
            self.count += 1;
        }
    }

    fn read32(_: *anyopaque, _: usize) u32 {
        return 0;
    }

    fn ops(self: *MockMmioLog) MmioOps {
        return .{
            .ctx = @ptrCast(self),
            .write32 = &write32,
            .read32 = &read32,
        };
    }

    fn lastVal(self: *const MockMmioLog, addr: usize) ?u32 {
        var i: usize = self.count;
        while (i > 0) {
            i -= 1;
            if (self.writes[i].addr == addr) return self.writes[i].val;
        }
        return null;
    }
};

test "GlcdcDriver programs ER-TFT070-6 timing, 256 CLUT entries, VSYNC swap, and P514 backlight" {
    var log: MockMmioLog = .{};
    var glcdc: GlcdcDriver = .{ .mmio = log.ops() };
    const clut = ui.framebuffer.buildGlcdcClut();
    const fb0: usize = 0x2205_0000;
    const fb1: usize = 0x220E_6000;

    glcdc.init(ui.framebuffer.er_tft070_6_timing, fb0, &clut);
    try std.testing.expect(glcdc.initialized);
    try std.testing.expect(glcdc.clut_loaded);
    try std.testing.expectEqual(@as(u32, 256), log.clut_writes);
    try std.testing.expectEqual(clut[0], log.last_clut_0);
    try std.testing.expectEqual(clut[255], log.last_clut_255);
    try std.testing.expectEqual(@as(u32, fb0), log.lastVal(HwBase.glcdc + GlcdcReg.gr1_flm2).?);
    try std.testing.expectEqual(@as(u32, 1), log.lastVal(HwBase.glcdc + GlcdcReg.gr1_ven).?);
    try std.testing.expectEqual(@as(u32, 0x0001_0001), log.lastVal(HwBase.glcdc + GlcdcReg.bg_en).?);

    glcdc.swapFramebuffer(fb1);
    try std.testing.expectEqual(@as(usize, fb1), glcdc.current_fb_addr);
    try std.testing.expectEqual(@as(u32, 1), glcdc.swaps_committed);

    glcdc.onVsyncIrq();
    try std.testing.expectEqual(@as(u32, 1), glcdc.vsync_count);

    glcdc.setBacklightPct(0);
    try std.testing.expectEqual(@as(u8, 0), glcdc.backlight_pct);
    try std.testing.expectEqual(@as(u32, 0), log.lastVal(HwBase.gpt2 + GptReg.gtccra).?);
    glcdc.setBacklightPct(50);
    try std.testing.expectEqual(@as(u8, 50), glcdc.backlight_pct);
    try std.testing.expectEqual(@as(u32, 1_200), log.lastVal(HwBase.gpt2 + GptReg.gtccra).?);
}

test "DrwDriver submits Dave2D fill registers and coherently fills CLUT8 backbuffer" {
    var surf: ui.framebuffer.Surface(.clut8_double) = undefined;
    surf.initInPlace();
    var log: MockMmioLog = .{};
    var drw: DrwDriver = .{ .mmio = log.ops() };
    drw.init(&surf, HwBase.drw);

    ui.glcdc_drw.fillRect(
        .clut8_double,
        &surf,
        .{ .x = 10, .y = 20, .w = 32, .h = 16 },
        .accent_crema,
        drw.accel(),
    );

    try std.testing.expectEqual(@as(u32, 1), drw.fill_ops);
    try std.testing.expectEqual(@as(u64, 512), drw.total_pixels);
    try std.testing.expectEqual(@as(u32, (16 << 16) | 32), log.lastVal(HwBase.drw + DrwReg.size).?);
    try std.testing.expectEqual(@as(u32, @backingInt(ui.framebuffer.ColorId.accent_crema)), log.lastVal(HwBase.drw + DrwReg.color1).?);
    try std.testing.expectEqual(@as(u32, 1), log.lastVal(HwBase.drw + DrwReg.start).?);

    const back = &surf.storage.buffers[surf.backIndex()];
    try std.testing.expectEqual(@as(u8, @backingInt(ui.framebuffer.ColorId.accent_crema)), back[20 * ui.framebuffer.width + 10]);
    try std.testing.expectEqual(@as(u8, @backingInt(ui.framebuffer.ColorId.accent_crema)), back[35 * ui.framebuffer.width + 41]);
    try std.testing.expectEqual(@as(u8, @backingInt(ui.framebuffer.ColorId.bg)), back[19 * ui.framebuffer.width + 10]);
}

test "Gt911TouchDriver decodes press, move, release, clamps coordinates, and clears 0x814E" {
    const MockGt911 = struct {
        status: u8 = 0,
        pt: [4]u8 = .{ 0, 0, 0, 0 },
        clears: u32 = 0,

        fn wr(ctx: *anyopaque, addr7: u7, tx: []const u8) I2cError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (addr7 != Gt911TouchDriver.default_addr) return error.Nack;
            if (tx.len == 3 and tx[0] == 0x81 and tx[1] == 0x4E and tx[2] == 0x00) {
                self.status = 0;
                self.clears += 1;
            }
        }

        fn wrRd(ctx: *anyopaque, addr7: u7, tx: []const u8, rx: []u8) I2cError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (addr7 != Gt911TouchDriver.default_addr) return error.Nack;
            if (tx.len == 2 and tx[0] == 0x81 and tx[1] == 0x4E) {
                rx[0] = self.status;
                return;
            }
            if (tx.len == 2 and tx[0] == 0x81 and tx[1] == 0x50 and rx.len == 4) {
                @memcpy(rx, &self.pt);
                return;
            }
            return error.Nack;
        }

        fn bus(self: *@This()) I2cBus {
            return .{ .ctx = @ptrCast(self), .writeFn = &wr, .writeReadFn = &wrRd };
        }
    };

    var dev = MockGt911{};
    var drv = Gt911TouchDriver{};

    // Touch down at (240, 180)
    dev.status = 0x81;
    std.mem.writeInt(u16, dev.pt[0..2], 240, .little);
    std.mem.writeInt(u16, dev.pt[2..4], 180, .little);
    const ev1 = drv.poll(dev.bus(), true, 100).?;
    try std.testing.expectEqual(ui.input.TouchKind.press, ev1.kind);
    try std.testing.expectEqual(@as(u16, 240), ev1.x);
    try std.testing.expectEqual(@as(u16, 180), ev1.y);
    try std.testing.expectEqual(@as(u32, 1), dev.clears);

    // Move beyond panel bounds -> clamped to (1023, 599)
    dev.status = 0x81;
    std.mem.writeInt(u16, dev.pt[0..2], 2000, .little);
    std.mem.writeInt(u16, dev.pt[2..4], 900, .little);
    const ev2 = drv.poll(dev.bus(), true, 120).?;
    try std.testing.expectEqual(ui.input.TouchKind.move, ev2.kind);
    try std.testing.expectEqual(@as(u16, 1023), ev2.x);
    try std.testing.expectEqual(@as(u16, 599), ev2.y);

    // Release (buffer ready with 0 touches)
    dev.status = 0x80;
    const ev3 = drv.poll(dev.bus(), false, 150).?;
    try std.testing.expectEqual(ui.input.TouchKind.release, ev3.kind);
    try std.testing.expectEqual(@as(u16, 1023), ev3.x);
    try std.testing.expectEqual(@as(u16, 599), ev3.y);
    try std.testing.expect(!drv.pressed);
}

test "Nau7802ScaleDriver initializes, decodes 24-bit signed ADC, tares, and estimates flow" {
    const MockNau = struct {
        pu_ctrl: u8 = 0,
        ctrl1: u8 = 0,
        ctrl2: u8 = 0,
        adc_bytes: [3]u8 = .{ 0, 0, 0 },

        fn wr(ctx: *anyopaque, addr7: u7, tx: []const u8) I2cError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (addr7 != Nau7802ScaleDriver.i2c_addr or tx.len < 2) return error.Nack;
            switch (tx[0]) {
                Nau7802ScaleDriver.reg_pu_ctrl => {
                    self.pu_ctrl = tx[1];
                    if ((tx[1] & Nau7802ScaleDriver.pu_pud) != 0) {
                        self.pu_ctrl |= Nau7802ScaleDriver.pu_pur | Nau7802ScaleDriver.pu_cr;
                    }
                },
                Nau7802ScaleDriver.reg_ctrl1 => self.ctrl1 = tx[1],
                Nau7802ScaleDriver.reg_ctrl2 => {
                    // Simulate calibration completing immediately with zero error.
                    self.ctrl2 = tx[1] & ~Nau7802ScaleDriver.ctrl2_cals;
                },
                else => {},
            }
        }

        fn wrRd(ctx: *anyopaque, addr7: u7, tx: []const u8, rx: []u8) I2cError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (addr7 != Nau7802ScaleDriver.i2c_addr or tx.len != 1) return error.Nack;
            switch (tx[0]) {
                Nau7802ScaleDriver.reg_pu_ctrl => rx[0] = self.pu_ctrl,
                Nau7802ScaleDriver.reg_ctrl1 => rx[0] = self.ctrl1,
                Nau7802ScaleDriver.reg_ctrl2 => rx[0] = self.ctrl2,
                Nau7802ScaleDriver.reg_adco_b2 => {
                    if (rx.len != 3) return error.InvalidLen;
                    @memcpy(rx, &self.adc_bytes);
                },
                else => return error.Nack,
            }
        }

        fn bus(self: *@This()) I2cBus {
            return .{ .ctx = @ptrCast(self), .writeFn = &wr, .writeReadFn = &wrRd };
        }
    };

    try std.testing.expectEqual(@as(i32, -1), Nau7802ScaleDriver.decodeSigned24(.{ 0xFF, 0xFF, 0xFF }));
    try std.testing.expectEqual(@as(i32, 36_000), Nau7802ScaleDriver.decodeSigned24(.{ 0x00, 0x8C, 0xA0 }));

    var dev = MockNau{};
    var scale = Nau7802ScaleDriver{ .counts_per_gram = 1_000.0 };
    try std.testing.expect(scale.init(dev.bus()));
    try std.testing.expectEqual(Nau7802ScaleDriver.ctrl1_default, dev.ctrl1);

    // Baseline tare at 10,000 counts (10.0 g cup).
    dev.adc_bytes = .{ 0x00, 0x27, 0x10 };
    _ = scale.poll(dev.bus(), true, 1_000).?;
    scale.tare();

    // Add 18.0 g (+18,000 counts -> 28,000 total) after 1.0 s -> 18.0 g!
    dev.adc_bytes = .{ 0x00, 0x6D, 0x60 };
    const r1 = scale.poll(dev.bus(), true, 2_000).?;
    try std.testing.expectApproxEqAbs(@as(f32, 18.0), r1.weight_g, 0.01);

    // Add 2.0 g over 1.0 s -> 20.0 g and positive EMA flow.
    dev.adc_bytes = .{ 0x00, 0x75, 0x30 };
    const r2 = scale.poll(dev.bus(), true, 3_000).?;
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), r2.weight_g, 0.01);
    try std.testing.expect(r2.flow_g_per_s > 0.5);
    try std.testing.expect(scale.currentReading(3_500) != null);
    try std.testing.expect(scale.currentReading(6_000) == null);
}
