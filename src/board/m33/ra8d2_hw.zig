//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap RA8D2 Cortex-M33 peripheral MMIO constants and dependency-injected
//! hardware operations table.
//!
//! Hardware Reference:
//!   docs/reference/ra8d2-hardware-user-manual.pdf (R01UH1065EJ)
//!   - POEG (Port Output Enable for GPT): base 0x4021_2000, POEGG.SSF (bit 3)
//!     with W0C-preserving writes for PIDF/IOCF/OSTPF (bits 2:0)
//!   - IWDT (Independent Watchdog Timer): base 0x4020_2200, IWDTRR 0x00 -> 0xFF
//!   - WDT1 (Cortex-M33 Watchdog Timer): base 0x4020_2700, WDTRR 0x00 -> 0xFF
//!   - RTC  (Realtime Clock, VBATT 32.768 kHz): base 0x4020_2000, BCD calendar & alarm
//!   - ADC_B (12/16-bit SAR ADC): base 0x4033_8000, ratiometric pressure channel
//!   - SPI0 (MAX31865 PT1000 RTD): base 0x4035_C000
//!   - PORT (GPIO P0..P14): base 0x4040_0000, stride 0x20 (PCNTR1..PCNTR4)
//!   - SysTick (Cortex-M33 PPB): base 0xE000_E010 (1 ms @ 250 MHz)
//!   - IPC  (Dual-core M33 <-> M85): base 0x4002_0000, shared SRAM 0x2218_0000

const std = @import("std");
const ac = @import("ac_zero_cross.zig");
const rtc = @import("rtc_schedule.zig");
const switches = @import("switches.zig");

/// RA8D2 peripheral base addresses per R01UH1065EJ.
pub const Ra8d2Base = struct {
    pub const ipc: usize = 0x4002_0000;
    pub const rtc_base: usize = 0x4020_2000;
    pub const iwdt: usize = 0x4020_2200;
    pub const wdt1: usize = 0x4020_2700;
    pub const poeg0: usize = 0x4021_2000;
    pub const adc_b: usize = 0x4033_8000;
    pub const spi0: usize = 0x4035_C000;
    pub const port0: usize = 0x4040_0000;
    pub const port_stride: usize = 0x20;
    pub const port1: usize = port0 + 1 * port_stride;
    pub const port7: usize = port0 + 7 * port_stride;
    pub const systick: usize = 0xE000_E010;
    pub const shared_sram: usize = 0x2218_0000;
};

/// Locked RA8D2 BGA-289 M33 pin bit indices (`ra8-espresso/specs/pinmux.json` & `parts/espresso_plant.zig`).
pub const PinBits = struct {
    pub const p0_sw_brew_n: u4 = 4; // P004
    pub const p0_sw_steam_n: u4 = 5; // P005
    pub const p0_sw_power_n: u4 = 6; // P006

    pub const p1_poeg_hv_fault_n: u4 = 0; // P100
    pub const p1_boiler_ssr_ctrl: u4 = 1; // P101
    pub const p1_pump_triac_ctrl: u4 = 2; // P102
    pub const p1_solenoid_triac_ctrl: u4 = 3; // P103
    pub const p1_safety_relay_en: u4 = 4; // P104
    pub const p1_wdt_heartbeat_out: u4 = 6; // P106

    pub const p7_rtd_spi_cs_n: u4 = 3; // P703
};

/// RA8D2 GPIO PORT register block (HUM Ch 20.2: PCNTR1={PODR[31:16],PDR[15:0]}, PCNTR2={EIDR[31:16],PIDR[15:0]}).
pub const PortRegs = extern struct {
    PCNTR1: u32,
    PCNTR2: u32,
    PCNTR3: u32,
    PCNTR4: u32,
};

/// RA8D2 SPI_B channel register subset (HUM: SPDR +0x00, SPCR +0x08).
pub const SpiBRegs = extern struct {
    SPDR_BYTE: u8,
    _r0: [7]u8,
    SPCR: u32,
};

pub const spi_spcr_spe: u32 = 0x0000_0001;

/// RA8D2 ADC_B register offsets (HUM Ch 53) relative to `Ra8d2Base.adc_b`.
pub const AdcBOff = struct {
    pub const adsger: usize = 0x0048;
    pub const adchcr0: usize = 0x0600;
    pub const addopcrc0: usize = 0x060C;
    pub const adstr0: usize = 0x0C20;
    pub const addr0: usize = 0x2000;
    pub const chcr_an000_sg0: u32 = (0 << 8) | 1; // CNVCS=0 (AN000), SGSEL=1 (group 0)
    pub const opcrc_12bit: u32 = 2 << 16; // ADPRC=2 (12-bit unsigned)
    pub const adst: u32 = 0x0000_0001;
};

/// ARMv8-M SysTick registers (0xE000_E010).
pub const SysTickRegs = extern struct {
    CSR: u32,
    RVR: u32,
    CVR: u32,
    CALIB: u32,
};

pub const systick_csr_enable_irq_core: u32 = 0x0000_0007; // ENABLE | TICKINT | CLKSOURCE
pub const m33_systick_1ms_reload: u32 = 250_000 - 1; // 250 MHz / 1000 Hz - 1

/// POEG register layout (R01UH1065EJ, POEG section).
pub const PoegRegs = extern struct {
    POEGG: u32,
};

pub const poeg_pidf_mask: u32 = 1 << 0;
pub const poeg_iocf_mask: u32 = 1 << 1;
pub const poeg_ostpf_mask: u32 = 1 << 2;
/// Bits [2:0] are Write-0-to-Clear (W0C); writing 1 preserves pending HW fault flags.
pub const poeg_w0c_preserve_mask: u32 = poeg_pidf_mask | poeg_iocf_mask | poeg_ostpf_mask;
pub const poeg_ssf_mask: u32 = 1 << 3;
pub const poeg_st_mask: u32 = 1 << 16;

/// IWDT / WDT1 register layout (R01UH1065EJ, IWDT and WDT sections).
pub const IwdtRegs = extern struct {
    IWDTRR: u8,
    _r0: u8,
    IWDTCR: u16,
    IWDTSR: u16,
    IWDTRCR: u8,
    _r1: u8,
    IWDTCSTPR: u8,
    _r2: u8,
    _r3: u16,
};

pub const Wdt1Regs = extern struct {
    WDTRR: u8,
    _r0: u8,
    WDTCR: u16,
    WDTSR: u16,
    WDTRCR: u8,
    _r1: u8,
    WDTCSTPR: u8,
    _r2: u8,
    _r3: u16,
};

pub const iwdt_refresh_first: u8 = 0x00;
pub const iwdt_refresh_second: u8 = 0xFF;

/// RA8D2 VBATT Hardware RTC register subset (R01UH1065EJ, RTC section).
pub const RtcRegs = extern struct {
    R64CNT: u8,
    _r0: u8,
    RSECCNT: u8,
    _r1: u8,
    RMINCNT: u8,
    _r2: u8,
    RHRCNT: u8,
    _r3: u8,
    RWKCNT: u8,
    _r4: u8,
    RDAYCNT: u8,
    _r5: u8,
    RMONCNT: u8,
    _r6: u8,
    RYRCNT: u16,
    RSECAR: u8,
    _r7: u8,
    RMINAR: u8,
    _r8: u8,
    RHRAR: u8,
    _r9: u8,
    RWKAR: u8,
    _ra: u8,
    RDAYAR: u8,
    _rb: u8,
    RMONAR: u8,
    _rc: u8,
    RYRAR: u16,
    RYRAREN: u8,
    _rd: u8,
    _r10: [2]u8,
    RCR1: u8,
    _r11: u8,
    RCR2: u8,
};

pub const rtc_alarm_enb: u8 = 1 << 7;
pub const rtc_rcr1_aie: u8 = 1 << 0;

/// Perform the mandatory RA8D2 IWDT two-write refresh sequence (R01UH1065EJ).
pub inline fn mmioIwdtRefresh(regs: *volatile IwdtRegs) void {
    regs.IWDTRR = iwdt_refresh_first;
    regs.IWDTRR = iwdt_refresh_second;
}

/// Perform the mandatory RA8D2 WDT1 (0x4020_2700) two-write refresh sequence
/// directly against CPU1's WDT1 block (R01UH1065EJ, WDT section).
pub inline fn mmioWdt1Refresh(regs: *volatile Wdt1Regs) void {
    regs.WDTRR = iwdt_refresh_first;
    regs.WDTRR = iwdt_refresh_second;
}

/// Assert software output-disable (SSF) on a RA8D2 POEG group while writing 1s
/// to W0C status bits [2:0] so concurrent hardware trip flags are never wiped
/// (R01UH1065EJ, POEG section).
pub inline fn mmioPoegAssertShutoff(regs: *volatile PoegRegs) void {
    const cur = regs.POEGG;
    regs.POEGG = cur | poeg_w0c_preserve_mask | poeg_ssf_mask;
}

/// Clear software output-disable (SSF) on a RA8D2 POEG group while writing 1s
/// to W0C status bits [2:0] so pending hardware fault flags are preserved.
pub inline fn mmioPoegClearShutoff(regs: *volatile PoegRegs) void {
    const cur = regs.POEGG;
    regs.POEGG = (cur | poeg_w0c_preserve_mask) & ~poeg_ssf_mask;
}

/// Explicitly clear only the selected W0C status flags (`flag_mask & 0x07`)
/// without disturbing unselected W0C flags or configuration bits.
pub inline fn mmioPoegClearFlags(regs: *volatile PoegRegs, flag_mask: u32) void {
    const cur = regs.POEGG;
    const clear_bits = flag_mask & poeg_w0c_preserve_mask;
    regs.POEGG = (cur | poeg_w0c_preserve_mask) & ~clear_bits;
}

/// Program RA8D2 VBATT RTC weekly alarm (`RWKAR`/`RHRAR`/`RMINAR`/`RSECAR`,
/// R01UH1065EJ RTC section) for unattended Wake-on-Schedule.
pub fn mmioRtcProgramAlarm(regs: *volatile RtcRegs, alarm: rtc.NextAlarm) void {
    regs.RSECAR = rtc.binToBcd(alarm.second) | rtc_alarm_enb;
    regs.RMINAR = rtc.binToBcd(alarm.minute) | rtc_alarm_enb;
    regs.RHRAR = rtc.binToBcd(alarm.hour) | rtc_alarm_enb;
    regs.RWKAR = (alarm.weekday & 0x07) | rtc_alarm_enb;
    regs.RDAYAR = 0;
    regs.RMONAR = 0;
    regs.RYRAREN = 0;
    regs.RCR1 |= rtc_rcr1_aie;
}

/// Read calendar datetime from RA8D2 VBATT RTC registers (R01UH1065EJ).
pub fn mmioRtcReadDatetime(regs: *const volatile RtcRegs) rtc.RtcDatetime {
    const yr_bcd = regs.RYRCNT;
    const yr_ones = yr_bcd & 0x0F;
    const yr_tens = (yr_bcd >> 4) & 0x0F;
    return .{
        .year = 2000 + yr_tens * 10 + yr_ones,
        .month = rtc.bcdToBin(regs.RMONCNT & 0x1F),
        .day = rtc.bcdToBin(regs.RDAYCNT & 0x3F),
        .weekday = regs.RWKCNT & 0x07,
        .hour = rtc.bcdToBin(regs.RHRCNT & 0x3F),
        .minute = rtc.bcdToBin(regs.RMINCNT & 0x7F),
        .second = rtc.bcdToBin(regs.RSECCNT & 0x7F),
    };
}

/// Drive a single PORT output pin (sets PDR bit=1 and PODR bit=high).
pub inline fn mmioPortSetOutputPin(port: *volatile PortRegs, pin: u4, high: bool) void {
    const pdr_mask: u32 = @as(u32, 1) << pin;
    const podr_mask: u32 = @as(u32, 1) << (@as(u5, pin) + 16);
    var v = port.PCNTR1 | pdr_mask;
    if (high) {
        v |= podr_mask;
    } else {
        v &= ~podr_mask;
    }
    port.PCNTR1 = v;
}

/// Toggle a single PORT output pin (sets PDR bit=1 and flips PODR bit).
pub inline fn mmioPortToggleOutputPin(port: *volatile PortRegs, pin: u4) void {
    const pdr_mask: u32 = @as(u32, 1) << pin;
    const podr_mask: u32 = @as(u32, 1) << (@as(u5, pin) + 16);
    port.PCNTR1 = (port.PCNTR1 | pdr_mask) ^ podr_mask;
}

/// Read live external pin input level from PORT.PCNTR2.PIDR[15:0].
pub inline fn mmioPortReadPin(port: *const volatile PortRegs, pin: u4) bool {
    const mask: u32 = @as(u32, 1) << pin;
    return (port.PCNTR2 & mask) != 0;
}

/// Read active-low dry-contact Brew/Steam/Power rocker switches from PORT0 (P004..P006).
pub inline fn mmioPortReadSwitches(port0: *const volatile PortRegs) switches.RawSwitchLevels {
    const pidr = port0.PCNTR2;
    return .{
        .brew = (pidr & (@as(u32, 1) << PinBits.p0_sw_brew_n)) == 0,
        .steam = (pidr & (@as(u32, 1) << PinBits.p0_sw_steam_n)) == 0,
        .power = (pidr & (@as(u32, 1) << PinBits.p0_sw_power_n)) == 0,
    };
}

/// Atomically drive heater SSR, pump TRIAC, solenoid TRIAC, and 16 A safety relay on PORT1 (P101..P104),
/// preserving all other PORT1 pins (including P106 TPS3823 WDI).
pub inline fn mmioPortApplyActuators(port1: *volatile PortRegs, out: ac.ActuatorOutputs) void {
    const pdr_all: u32 =
        (@as(u32, 1) << PinBits.p1_boiler_ssr_ctrl) |
        (@as(u32, 1) << PinBits.p1_pump_triac_ctrl) |
        (@as(u32, 1) << PinBits.p1_solenoid_triac_ctrl) |
        (@as(u32, 1) << PinBits.p1_safety_relay_en);
    const podr_all: u32 = pdr_all << 16;
    var v = (port1.PCNTR1 | pdr_all) & ~podr_all;
    if (out.boiler_ssr_on) v |= @as(u32, 1) << (@as(u5, PinBits.p1_boiler_ssr_ctrl) + 16);
    if (out.ulka_triac_on) v |= @as(u32, 1) << (@as(u5, PinBits.p1_pump_triac_ctrl) + 16);
    if (out.solenoid_open) v |= @as(u32, 1) << (@as(u5, PinBits.p1_solenoid_triac_ctrl) + 16);
    if (out.safety_relay_closed) v |= @as(u32, 1) << (@as(u5, PinBits.p1_safety_relay_en) + 16);
    port1.PCNTR1 = v;
}

/// Single 8-bit full-duplex transfer on RA8D2 SPI_B channel 0 (`SPI0`).
pub inline fn mmioSpi0TransferByte(spi0: *volatile SpiBRegs, tx: u8) u8 {
    if ((spi0.SPCR & spi_spcr_spe) == 0) {
        spi0.SPCR |= spi_spcr_spe;
    }
    spi0.SPDR_BYTE = tx;
    return spi0.SPDR_BYTE;
}

/// Read MAX31865 RTD MSB, RTD LSB, and Fault Status over SPI0 with PORT7 P703 active-low CS.
pub inline fn mmioSpi0ReadMax31865(spi0: *volatile SpiBRegs, port7: *volatile PortRegs) Max31865Raw {
    mmioPortSetOutputPin(port7, PinBits.p7_rtd_spi_cs_n, true);
    mmioPortSetOutputPin(port7, PinBits.p7_rtd_spi_cs_n, false);
    _ = mmioSpi0TransferByte(spi0, 0x01); // MAX31865 RTD_MSB start register
    const msb = mmioSpi0TransferByte(spi0, 0x00);
    const lsb = mmioSpi0TransferByte(spi0, 0x00);
    _ = mmioSpi0TransferByte(spi0, 0x00); // high fault threshold MSB
    _ = mmioSpi0TransferByte(spi0, 0x00); // high fault threshold LSB
    _ = mmioSpi0TransferByte(spi0, 0x00); // low fault threshold MSB
    _ = mmioSpi0TransferByte(spi0, 0x00); // low fault threshold LSB
    const fault_reg = mmioSpi0TransferByte(spi0, 0x00);
    mmioPortSetOutputPin(port7, PinBits.p7_rtd_spi_cs_n, true);
    const spi_ok = !(msb == 0xFF and lsb == 0xFF and fault_reg == 0xFF);
    return .{
        .rtd_msb = msb,
        .rtd_lsb = lsb,
        .fault_reg = fault_reg,
        .spi_ok = spi_ok,
    };
}

/// Trigger and read a 12-bit single scan on RA8D2 ADC_B slot 0 / AN000 (pressure transducer).
pub inline fn mmioAdcBScanPressure(adc_base: usize) u16 {
    const adchcr0: *volatile u32 = @ptrFromInt(adc_base + AdcBOff.adchcr0);
    const addopcrc0: *volatile u32 = @ptrFromInt(adc_base + AdcBOff.addopcrc0);
    const adsger: *volatile u32 = @ptrFromInt(adc_base + AdcBOff.adsger);
    const adstr0: *volatile u32 = @ptrFromInt(adc_base + AdcBOff.adstr0);
    const addr0: *const volatile u32 = @ptrFromInt(adc_base + AdcBOff.addr0);

    adchcr0.* = AdcBOff.chcr_an000_sg0;
    addopcrc0.* = AdcBOff.opcrc_12bit;
    adsger.* = 1;
    adstr0.* = AdcBOff.adst;
    return @truncate(addr0.* & 0x0FFF);
}

/// Configure ARMv8-M SysTick for 1 ms periodic interrupts on Cortex-M33 @ 250 MHz.
pub inline fn mmioSysTickInit(st: *volatile SysTickRegs, reload: u32) void {
    st.CSR = 0;
    st.RVR = reload & 0x00FF_FFFF;
    st.CVR = 0;
    st.CSR = systick_csr_enable_irq_core;
}

/// Raw MAX31865 SPI readback (RTD MSB, RTD LSB, Fault Status).
pub const Max31865Raw = struct {
    rtd_msb: u8,
    rtd_lsb: u8,
    fault_reg: u8,
    spi_ok: bool = true,
};

/// Zero-heap hardware operations table allowing `EspressoM33Controller` to run
/// identically on bare-metal RA8D2 M33 MMIO, `ra8-emulator` SIL, and host tests.
pub const HardwareOps = struct {
    ctx: *anyopaque,
    read_max31865: *const fn (ctx: *anyopaque) Max31865Raw,
    read_pressure_adc: *const fn (ctx: *anyopaque) u16,
    read_switches: *const fn (ctx: *anyopaque) switches.RawSwitchLevels,
    apply_actuators: *const fn (ctx: *anyopaque, out: ac.ActuatorOutputs) void,
    refresh_iwdt: *const fn (ctx: *anyopaque) void,
    strobe_tps3823_wdi: *const fn (ctx: *anyopaque) void,
    set_poeg_shutoff: *const fn (ctx: *anyopaque, shutoff: bool) void,
    read_rtc: *const fn (ctx: *anyopaque) rtc.RtcDatetime,
    write_rtc: *const fn (ctx: *anyopaque, dt: rtc.RtcDatetime) void,
    program_rtc_alarm: *const fn (ctx: *anyopaque, alarm: ?rtc.NextAlarm) void,
    save_mram_schedule: *const fn (ctx: *anyopaque, rec: rtc.MramScheduleRecord) void,
};

test "MMIO helpers match RA8D2 POEG W0C, IWDT, WDT1, and RTC register semantics" {
    var poeg = PoegRegs{ .POEGG = 0 };
    mmioPoegAssertShutoff(&poeg);
    // SSF asserted AND W0C bits written as 1 to preserve hardware trip flags.
    try std.testing.expectEqual(poeg_ssf_mask | poeg_w0c_preserve_mask, poeg.POEGG);
    mmioPoegClearShutoff(&poeg);
    try std.testing.expectEqual(poeg_w0c_preserve_mask, poeg.POEGG);
    mmioPoegClearFlags(&poeg, poeg_pidf_mask);
    try std.testing.expectEqual(poeg_iocf_mask | poeg_ostpf_mask, poeg.POEGG);

    var iwdt = std.mem.zeroes(IwdtRegs);
    iwdt.IWDTRR = 0xAA;
    mmioIwdtRefresh(&iwdt);
    try std.testing.expectEqual(iwdt_refresh_second, iwdt.IWDTRR);

    var wdt1 = std.mem.zeroes(Wdt1Regs);
    wdt1.WDTRR = 0x55;
    mmioWdt1Refresh(&wdt1);
    try std.testing.expectEqual(iwdt_refresh_second, wdt1.WDTRR);
    try std.testing.expectEqual(@as(usize, 0x4020_2700), Ra8d2Base.wdt1);

    var rtc_regs = std.mem.zeroes(RtcRegs);
    rtc_regs.RYRCNT = 0x26; // 2026
    rtc_regs.RMONCNT = rtc.binToBcd(12);
    rtc_regs.RDAYCNT = rtc.binToBcd(29);
    rtc_regs.RWKCNT = 2;
    rtc_regs.RHRCNT = rtc.binToBcd(6);
    rtc_regs.RMINCNT = rtc.binToBcd(15);
    rtc_regs.RSECCNT = rtc.binToBcd(30);

    const dt = mmioRtcReadDatetime(&rtc_regs);
    try std.testing.expectEqual(@as(u16, 2026), dt.year);
    try std.testing.expectEqual(@as(u8, 12), dt.month);
    try std.testing.expectEqual(@as(u8, 29), dt.day);
    try std.testing.expectEqual(@as(u8, 6), dt.hour);
    try std.testing.expectEqual(@as(u8, 15), dt.minute);
    try std.testing.expectEqual(@as(u8, 30), dt.second);

    mmioRtcProgramAlarm(&rtc_regs, .{ .weekday = 1, .hour = 6, .minute = 15, .second = 0 });
    try std.testing.expectEqual(@as(u8, 0x01 | rtc_alarm_enb), rtc_regs.RWKAR);
    try std.testing.expectEqual(@as(u8, 0x06 | rtc_alarm_enb), rtc_regs.RHRAR);
    try std.testing.expectEqual(@as(u8, 0x15 | rtc_alarm_enb), rtc_regs.RMINAR);
    try std.testing.expect((rtc_regs.RCR1 & rtc_rcr1_aie) != 0);

    // PORT0 active-low switch decode (P004=Brew LOW, P005=Steam HIGH, P006=Power LOW)
    var p0 = std.mem.zeroes(PortRegs);
    p0.PCNTR2 = (@as(u32, 1) << PinBits.p0_sw_steam_n);
    const sw = mmioPortReadSwitches(&p0);
    try std.testing.expect(sw.brew);
    try std.testing.expect(!sw.steam);
    try std.testing.expect(sw.power);

    // PORT1 actuator atomic write preserves P106 WDI
    var p1 = std.mem.zeroes(PortRegs);
    mmioPortToggleOutputPin(&p1, PinBits.p1_wdt_heartbeat_out);
    try std.testing.expect((p1.PCNTR1 & (@as(u32, 1) << (@as(u5, PinBits.p1_wdt_heartbeat_out) + 16))) != 0);
    mmioPortApplyActuators(&p1, .{
        .boiler_ssr_on = true,
        .ulka_triac_on = false,
        .solenoid_open = true,
        .safety_relay_closed = true,
    });
    try std.testing.expect((p1.PCNTR1 & (@as(u32, 1) << (@as(u5, PinBits.p1_wdt_heartbeat_out) + 16))) != 0);
    try std.testing.expect((p1.PCNTR1 & (@as(u32, 1) << (@as(u5, PinBits.p1_boiler_ssr_ctrl) + 16))) != 0);
    try std.testing.expect((p1.PCNTR1 & (@as(u32, 1) << (@as(u5, PinBits.p1_pump_triac_ctrl) + 16))) == 0);
    try std.testing.expect((p1.PCNTR1 & (@as(u32, 1) << (@as(u5, PinBits.p1_solenoid_triac_ctrl) + 16))) != 0);
    try std.testing.expect((p1.PCNTR1 & (@as(u32, 1) << (@as(u5, PinBits.p1_safety_relay_en) + 16))) != 0);

    // SysTick 1 ms configuration
    var st = std.mem.zeroes(SysTickRegs);
    mmioSysTickInit(&st, m33_systick_1ms_reload);
    try std.testing.expectEqual(m33_systick_1ms_reload, st.RVR);
    try std.testing.expectEqual(systick_csr_enable_irq_core, st.CSR);
    try std.testing.expectEqual(@as(usize, 0x2218_0000), Ra8d2Base.shared_sram);
}
