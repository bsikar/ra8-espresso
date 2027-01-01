//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap RA8D2 Cortex-M33 / Cortex-M85 peripheral MMIO constants, real-silicon
//! startup/driver helpers, and dependency-injected hardware operations table.
//!
//! Hardware Reference:
//!   Renesas RA8D2 Hardware User's Manual (R01UH1065EJ)
//!   - SYSC / PRCR / CGC: base 0x4001_E000 (clock tree, PRCR 0x4001_E3FA, CPU1 release)
//!   - ICU (Event Link / External IRQ / INTSELR): base 0x4000_6000, IELSR 0x4000_C300
//!   - MSTP (Module Stop Control A..E): base 0x4020_3000
//!   - POEG (Port Output Enable for GPT): base 0x4021_2000, POEGG.SSF (bit 3), PIDE (bit 4),
//!     INV (bit 28) with W0C-preserving writes for PIDF/IOCF/OSTPF (bits 2:0).
//!     NOTE (Silicon Safety): POEG0 hardware shutoff disables GPT GTIOC timer outputs and does
//!     NOT directly clear plain GPIO PODR pins; physical 120 V boards MUST gate mains loads via
//!     GPT GTIOC outputs linked to POEG0 or an external latched HV_EN AND gate (TPS3823 + POEG).
//!   - IWDT (Independent Watchdog Timer): base 0x4020_2200, IWDTRR 0x00 -> 0xFF
//!   - WDT1 (Cortex-M33 Watchdog Timer): base 0x4020_2700, WDTRR 0x00 -> 0xFF
//!   - RTC  (Realtime Clock, VBATT 32.768 kHz): base 0x4020_2000, BCD calendar & alarm
//!   - AGT0 (16-bit Async General Purpose Timer): base 0x4022_1000
//!   - GPT  (32-bit General PWM Timer): base 0x4032_2000 (GPT0 POEG safety, GPT3 B BLDC PWM)
//!   - ADC_B (12/16-bit SAR ADC): base 0x4033_8000 (AN000 pressure, AN001 Vref, AN002 board NTC)
//!   - SPI0 (MAX31865 PT1000 RTD): base 0x4035_C000 (Controller Mode 1/3, SPSR polling)
//!   - RIIC0/1 (NAU7802 scale / GT911 touch): base 0x4035_E000 / 0x4035_E100
//!   - GLCDC / DRW (Display & 2D Engine): base 0x4034_2000 / 0x4034_4000
//!   - PORT (GPIO P0..P14): base 0x4040_0000, stride 0x20 (atomic PCNTR3 POSR/PORR)
//!   - PFS / PMISC (Pin Function Select & PWPR/PWPRS): base 0x4040_0800 / 0x4040_0D00
//!   - MRMS Code-MRAM Control: base 0x4013_F000, MRAM NVS 0x020F_C000..0x0210_0000
//!   - ARMv8-M PPB (SCB, MPU, SysTick, NVIC): 0xE000_E000..0xE000_EFFF
//!   - IPC (Dual-core M33 <-> M85): base 0x4002_0000, shared SRAM 0x2218_0000

const builtin = @import("builtin");
const std = @import("std");
const ac = @import("ac_zero_cross.zig");
const rtc = @import("rtc_schedule.zig");
const switches = @import("switches.zig");

const is_freestanding = builtin.target.os.tag == .freestanding;

/// RA8D2 peripheral base addresses per R01UH1065EJ.
pub const Ra8d2Base = struct {
    pub const icu: usize = 0x4000_6000;
    pub const icu_intselr: usize = 0x4000_6040;
    pub const icu_ielsr: usize = 0x4000_C300;
    pub const sysc: usize = 0x4001_E000;
    pub const sysc_sckdivcr: usize = 0x4001_E020;
    pub const sysc_sckdivcr2: usize = 0x4001_E024;
    pub const sysc_sckscr: usize = 0x4001_E026;
    pub const sysc_pllcr: usize = 0x4001_E02A;
    pub const sysc_mosccr: usize = 0x4001_E032;
    pub const sysc_oscsf: usize = 0x4001_E03C;
    pub const sysc_pllccr2: usize = 0x4001_E04C;
    pub const sysc_moscwtcr: usize = 0x4001_E0A2;
    pub const sysc_pllccr: usize = 0x4001_E0AC;
    pub const sysc_prcr: usize = 0x4001_E3FA;
    pub const sysc_cpu1ctrl: usize = 0x4001_EC40;
    pub const sysc_cpu1initvtor: usize = 0x4001_EC44;
    pub const ipc: usize = 0x4002_0000;
    pub const mrms_code: usize = 0x4013_F000;
    pub const rtc_base: usize = 0x4020_2000;
    pub const iwdt: usize = 0x4020_2200;
    pub const wdt1: usize = 0x4020_2700;
    pub const mstp: usize = 0x4020_3000;
    pub const poeg0: usize = 0x4021_2000;
    pub const agt0: usize = 0x4022_1000;
    pub const gpt: usize = 0x4032_2000;
    pub const gpt_stride: usize = 0x100;
    pub const gpt3: usize = gpt + 3 * gpt_stride;
    pub const adc_b: usize = 0x4033_8000;
    pub const glcdc: usize = 0x4034_2000;
    pub const drw: usize = 0x4034_4000;
    pub const spi0: usize = 0x4035_C000;
    pub const riic0: usize = 0x4035_E000;
    pub const riic1: usize = 0x4035_E100;
    pub const port0: usize = 0x4040_0000;
    pub const port_stride: usize = 0x20;
    pub const port1: usize = port0 + 1 * port_stride;
    pub const port3: usize = port0 + 3 * port_stride;
    pub const port4: usize = port0 + 4 * port_stride;
    pub const port5: usize = port0 + 5 * port_stride;
    pub const port6: usize = port0 + 6 * port_stride;
    pub const port7: usize = port0 + 7 * port_stride;
    pub const pfs: usize = 0x4040_0800;
    pub const pmisc: usize = 0x4040_0D00;
    pub const pmisc_pwpr: usize = pmisc + 0x00C;
    pub const pmisc_pwprs: usize = pmisc + 0x014;
    pub const systick: usize = 0xE000_E010;
    pub const nvic_iser0: usize = 0xE000_E100;
    pub const nvic_icpr0: usize = 0xE000_E280;
    pub const scb: usize = 0xE000_ED00;
    pub const scb_vtor: usize = 0xE000_ED08;
    pub const scb_cpacr: usize = 0xE000_ED88;
    pub const mpu_base: usize = 0xE000_ED90;
    pub const shared_sram: usize = 0x2218_0000;
    pub const mram_nvs_slot_a: usize = 0x020F_C000;
    pub const mram_nvs_slot_b: usize = 0x020F_E000;
    pub const mram_nvs_slot_size: usize = 8 * 1024;
    pub const mram_cpu1_base: u32 = 0x020F_0000;
};

/// Locked RA8D2 BGA-289 pin bit indices (`ra8-espresso-controller/specs/pinmux.json` & `parts/espresso_plant.zig`).
pub const PinBits = struct {
    pub const p0_pressure_adc: u4 = 0; // P000 / AN000
    pub const p0_vref_5v_div: u4 = 1; // P001 / AN001
    pub const p0_board_ntc: u4 = 2; // P002 / AN002
    pub const p0_sw_brew_n: u4 = 4; // P004
    pub const p0_sw_steam_n: u4 = 5; // P005
    pub const p0_sw_power_n: u4 = 6; // P006

    pub const p1_poeg_hv_fault_n: u4 = 0; // P100 / GTETRGA
    pub const p1_boiler_ssr_ctrl: u4 = 1; // P101
    pub const p1_pump_triac_ctrl: u4 = 2; // P102
    pub const p1_solenoid_triac_ctrl: u4 = 3; // P103
    pub const p1_safety_relay_en: u4 = 4; // P104
    pub const p1_ac_zerocross_irq: u4 = 5; // P105 / IRQ0
    pub const p1_wdt_heartbeat_out: u4 = 6; // P106
    pub const p1_hv_en_sense_in: u4 = 7; // P107
    pub const p1_tp_int_n: u4 = 11; // P111 / IRQ19
    pub const p1_bldc_pwm_out: u4 = 12; // P112 / GTIOC3B
    pub const p1_bldc_tach_in: u4 = 13; // P113

    pub const p3_enc_a: u4 = 0; // P300
    pub const p3_enc_b: u4 = 1; // P301
    pub const p3_enc_sw_n: u4 = 2; // P302

    pub const p4_scale_sda: u4 = 7; // P407
    pub const p4_scale_scl: u4 = 8; // P408
    pub const p4_scale_drdy: u4 = 9; // P409

    pub const p5_lcd_blen: u4 = 14; // P514
    pub const p6_lcd_rst_n: u4 = 6; // P606

    pub const p7_rtd_spi_cipo: u4 = 0; // P700
    pub const p7_rtd_spi_copi: u4 = 1; // P701
    pub const p7_rtd_spi_sck: u4 = 2; // P702
    pub const p7_rtd_spi_cs_n: u4 = 3; // P703
    pub const p7_rtd_drdy_n: u4 = 4; // P704
};

/// Combined PORT1 bitmask for the 4 mains-load actuator pins (P101..P104).
pub const port1_actuator_mask: u32 =
    (@as(u32, 1) << PinBits.p1_boiler_ssr_ctrl) |
    (@as(u32, 1) << PinBits.p1_pump_triac_ctrl) |
    (@as(u32, 1) << PinBits.p1_solenoid_triac_ctrl) |
    (@as(u32, 1) << PinBits.p1_safety_relay_en);

/// Combined PORT1 output direction mask (actuators P101..P104 + TPS3823 WDI P106).
pub const port1_output_pdr_mask: u32 =
    port1_actuator_mask | (@as(u32, 1) << PinBits.p1_wdt_heartbeat_out);

/// RA8D2 GPIO PORT register block (HUM Ch 20.2):
///   PCNTR1 = {PODR[31:16], PDR[15:0]}
///   PCNTR2 = {EIDR[31:16], PIDR[15:0]}
///   PCNTR3 = {PORR[31:16], POSR[15:0]} (atomic clear / atomic set)
///   PCNTR4 = {EORR[31:16], EOSR[15:0]}
pub const PortRegs = extern struct {
    PCNTR1: u32,
    PCNTR2: u32,
    PCNTR3: u32,
    PCNTR4: u32,
};

/// RA8D2 Module Stop Control registers (HUM Ch 11.2.6..10, base 0x4020_3000).
/// Clearing a bit to 0 un-gates the peripheral clock.
pub const MstpRegs = extern struct {
    MSTPCRA: u32,
    MSTPCRB: u32,
    MSTPCRC: u32,
    MSTPCRD: u32,
    MSTPCRE: u32,
};

pub const MstpBits = struct {
    // MSTPCRB
    pub const spi0: u32 = 1 << 19;
    pub const riic0: u32 = 1 << 9;
    pub const riic1: u32 = 1 << 8;
    // MSTPCRD
    pub const agt0: u32 = 1 << 5;
    pub const poeg0: u32 = 1 << 14;
    pub const adc_b: u32 = 1 << 21;
    // MSTPCRE
    pub const gpt0: u32 = 1 << 31;
    pub const gpt3: u32 = 1 << 28;
};

/// PRCR write-protection key and group masks (HUM Ch 13.2.1, 0x4001_E3FA).
pub const PrcrBits = struct {
    pub const key: u16 = 0xA500;
    pub const prc0_cgc: u16 = 1 << 0;
    pub const prc1_lpm: u16 = 1 << 1;
    pub const prc3_pvd: u16 = 1 << 3;
    pub const prc4_sar: u16 = 1 << 4;
    pub const prc5_rst: u16 = 1 << 5;
};

/// PmnPFS bit fields (HUM Ch 20.2.5, 0x4040_0800).
pub const PfsBits = struct {
    pub const podr: u32 = 1 << 0;
    pub const pdr: u32 = 1 << 2;
    pub const pcr_pullup: u32 = 1 << 4;
    pub const isel_irq: u32 = 1 << 14;
    pub const asel_analog: u32 = 1 << 15;
    pub const pmr_periph: u32 = 1 << 16;
    pub const psel_shift: u5 = 24;
    pub const psel_gpt_poeg: u32 = 0x03 << 24;
    pub const psel_spi: u32 = 0x06 << 24;
    pub const psel_iic: u32 = 0x07 << 24;
};

/// RA8D2 SPI_B channel register block (HUM Ch 43, base 0x4035_C000).
pub const SpiBRegs = extern struct {
    SPDR_BYTE: u8, // +0x00
    _r0: [7]u8, // +0x01..0x07
    SPCR: u32, // +0x08
    SPCR2: u32, // +0x0C
    SPDCR: u32, // +0x10
    SPCMD0: u32, // +0x14
    _r1: [10]u32, // +0x18..0x3F
    SPBR: u32, // +0x40
    _r2: [3]u32, // +0x44..0x4F
    SPSR: u32, // +0x50
    _r3: [5]u32, // +0x54..0x67
    SPSRC: u32, // +0x68

    comptime {
        std.debug.assert(@offsetOf(SpiBRegs, "SPDR_BYTE") == 0x00);
        std.debug.assert(@offsetOf(SpiBRegs, "SPCR") == 0x08);
        std.debug.assert(@offsetOf(SpiBRegs, "SPCR2") == 0x0C);
        std.debug.assert(@offsetOf(SpiBRegs, "SPDCR") == 0x10);
        std.debug.assert(@offsetOf(SpiBRegs, "SPCMD0") == 0x14);
        std.debug.assert(@offsetOf(SpiBRegs, "SPBR") == 0x40);
        std.debug.assert(@offsetOf(SpiBRegs, "SPSR") == 0x50);
        std.debug.assert(@offsetOf(SpiBRegs, "SPSRC") == 0x68);
    }
};

pub const spi_spcr_spe: u32 = 0x0000_0001;
pub const spi_spcr_mstr: u32 = 1 << 30;
pub const spi_spcmd_cpha: u32 = 1 << 0;
pub const spi_spcmd_cpol: u32 = 1 << 1;
pub const spi_spcmd_spb_8bit: u32 = 0x07 << 16;
pub const spi_spsr_sptef: u32 = 0x2000_0000;
pub const spi_spsr_cendf: u32 = 0x4000_0000;
pub const spi_spsr_sprf: u32 = 0x8000_0000;

/// RA8D2 ADC_B register offsets (HUM Ch 53) relative to `Ra8d2Base.adc_b`.
pub const AdcBOff = struct {
    pub const adclkenr: usize = 0x0000;
    pub const adclksr: usize = 0x0004;
    pub const adclkcr: usize = 0x0008;
    pub const adsger: usize = 0x0048;
    pub const adchcr0: usize = 0x0600;
    pub const addopcrc0: usize = 0x060C;
    pub const adcalstr: usize = 0x0C00;
    pub const adstr0: usize = 0x0C20;
    pub const adsr: usize = 0x0C80;
    pub const adcalendsr: usize = 0x0C98;
    pub const adcalendscr: usize = 0x0C9C;
    pub const adscanendsr: usize = 0x0D50;
    pub const adscanendscr: usize = 0x0D54;
    pub const addr0: usize = 0x2000;
    pub const chcr_an000_sg0: u32 = (0 << 8) | 1; // CNVCS=0 (AN000), SGSEL=1 (group 0)
    pub const opcrc_12bit: u32 = 2 << 16; // ADPRC=2 (12-bit unsigned)
    pub const clken: u32 = 0x0000_0001;
    pub const cal_adc0: u32 = 0x0000_0003;
    pub const calend0: u32 = 0x0000_0001;
    pub const scend0: u32 = 0x0000_0001;
    pub const adst: u32 = 0x0000_0001;
    pub const adact0: u32 = 0x0000_0001;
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
pub const m85_systick_1ms_reload: u32 = 500_000 - 1; // 500 MHz (PLL1 1 GHz / 2) / 1000 Hz - 1

/// ARMv8-M PMSAv8 MPU registers (0xE000_ED90).
pub const MpuRegs = extern struct {
    TYPE: u32, // +0x00
    CTRL: u32, // +0x04
    RNR: u32, // +0x08
    RBAR: u32, // +0x0C
    RLAR: u32, // +0x10
    _r0: [7]u32, // +0x14..0x2F
    MAIR0: u32, // +0x30
    MAIR1: u32, // +0x34

    comptime {
        std.debug.assert(@offsetOf(MpuRegs, "CTRL") == 0x04);
        std.debug.assert(@offsetOf(MpuRegs, "RNR") == 0x08);
        std.debug.assert(@offsetOf(MpuRegs, "RBAR") == 0x0C);
        std.debug.assert(@offsetOf(MpuRegs, "RLAR") == 0x10);
        std.debug.assert(@offsetOf(MpuRegs, "MAIR0") == 0x30);
    }
};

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
pub const poeg_pide_mask: u32 = 1 << 4;
pub const poeg_st_mask: u32 = 1 << 16;
pub const poeg_inv_mask: u32 = 1 << 28;

/// RA8D2 AGT0 register layout (HUM Ch 24, base 0x4022_1000).
pub const AgtRegs = extern struct {
    AGT: u16, // +0x00
    AGTCMA: u16, // +0x02
    AGTCMB: u16, // +0x04
    _r0: u16, // +0x06
    AGTCR: u8, // +0x08
    AGTMR1: u8, // +0x09
    AGTMR2: u8, // +0x0A
    _r1: u8, // +0x0B
    AGTIOC: u8, // +0x0C
    AGTISR: u8, // +0x0D
    AGTCMSR: u8, // +0x0E

    comptime {
        std.debug.assert(@offsetOf(AgtRegs, "AGT") == 0x00);
        std.debug.assert(@offsetOf(AgtRegs, "AGTCR") == 0x08);
        std.debug.assert(@offsetOf(AgtRegs, "AGTMR1") == 0x09);
    }
};

pub const agt_cr_tstart: u8 = 0x01;
pub const agt_cr_tcstf: u8 = 0x02;
pub const agt_cr_tstop: u8 = 0x04;

/// RA8D2 GPT channel register offsets (HUM Ch 22, stride 0x100 from 0x4032_2000).
pub const GptOff = struct {
    pub const gtstr: usize = 0x04;
    pub const gtstp: usize = 0x08;
    pub const gtclr: usize = 0x0C;
    pub const gtcr: usize = 0x2C;
    pub const gtior: usize = 0x34;
    pub const gtintad: usize = 0x38;
    pub const gtcnt: usize = 0x48;
    pub const gtccra: usize = 0x4C;
    pub const gtccrb: usize = 0x50;
    pub const gtpr: usize = 0x64;
    pub const gtcr_cst: u32 = 0x0000_0001;
    pub const gtior_obe: u32 = 1 << 24;
    pub const gtior_oadf_low: u32 = 1 << 9;
    pub const gtior_obdf_low: u32 = 1 << 25;
};

/// RA8D2 Code-MRAM program-control page offsets (0x4013_F000).
pub const MrmsCodeOff = struct {
    pub const mrcpc0: usize = 0x00;
    pub const mrcpc1: usize = 0x04;
    pub const mrcps: usize = 0x10;
    pub const mrcps_prgbsyc: u32 = 0x01;
    pub const mrcps_abufemp: u32 = 0x20;
};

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
    R64CNT: u8, // +0x00
    _r0: u8,
    RSECCNT: u8, // +0x02
    _r1: u8,
    RMINCNT: u8, // +0x04
    _r2: u8,
    RHRCNT: u8, // +0x06
    _r3: u8,
    RWKCNT: u8, // +0x08
    _r4: u8,
    RDAYCNT: u8, // +0x0A
    _r5: u8,
    RMONCNT: u8, // +0x0C
    _r6: u8,
    RYRCNT: u16, // +0x0E
    RSECAR: u8, // +0x10
    _r7: u8,
    RMINAR: u8, // +0x12
    _r8: u8,
    RHRAR: u8, // +0x14
    _r9: u8,
    RWKAR: u8, // +0x16
    _ra: u8,
    RDAYAR: u8, // +0x18
    _rb: u8,
    RMONAR: u8, // +0x1A
    _rc: u8,
    RYRAR: u16, // +0x1C
    RYRAREN: u8, // +0x1E
    _rd: u8,
    _r10: [2]u8, // +0x20..0x21
    RCR1: u8, // +0x22
    _r11: u8,
    RCR2: u8, // +0x24
    _r12: [3]u8, // +0x25..0x27
    RCR4: u8, // +0x28

    comptime {
        std.debug.assert(@offsetOf(RtcRegs, "RCR1") == 0x22);
        std.debug.assert(@offsetOf(RtcRegs, "RCR2") == 0x24);
        std.debug.assert(@offsetOf(RtcRegs, "RCR4") == 0x28);
    }
};

pub const rtc_alarm_enb: u8 = 1 << 7;
pub const rtc_rcr1_aie: u8 = 1 << 0;
pub const rtc_rcr2_start: u8 = 1 << 0;
pub const rtc_rcr2_reset: u8 = 1 << 1;
pub const rtc_rcr2_hr24: u8 = 1 << 6;
pub const rtc_rcr4_sosc: u8 = 0x00;

/// ICU ELC event numbers for RA8D2 external IRQs (IRQn -> event n + 1).
pub const IcuEvent = struct {
    pub const irq0_zcd: u16 = 0x001; // P105 / IRQ0
    pub const irq1_tach: u16 = 0x002; // P113 tach capture
    pub const irq19_touch: u16 = 0x014; // P111 / IRQ19
};

/// ARMv8-M memory barriers (no-op on host unit tests).
pub inline fn dmb() void {
    if (is_freestanding) {
        asm volatile ("dmb sy" ::: .{ .memory = true });
    }
}

pub inline fn dsb() void {
    if (is_freestanding) {
        asm volatile ("dsb sy" ::: .{ .memory = true });
    }
}

pub inline fn isb() void {
    if (is_freestanding) {
        asm volatile ("isb sy" ::: .{ .memory = true });
    }
}

/// Save PRIMASK and disable maskable interrupts (`cpsid i`) for atomic ISR/main critical sections.
pub inline fn mmioIrqDisable() u32 {
    if (is_freestanding) {
        var primask: u32 = 0;
        asm volatile ("mrs %[pm], primask\ncpsid i"
            : [pm] "=r" (primask),
            :
            : .{ .memory = true });
        return primask;
    }
    return 0;
}

/// Restore PRIMASK captured by `mmioIrqDisable()`.
pub inline fn mmioIrqRestore(primask: u32) void {
    if (is_freestanding) {
        asm volatile ("msr primask, %[pm]"
            :
            : [pm] "r" (primask),
            : .{ .memory = true });
    }
}

/// Enable Cortex-M33 / Cortex-M85 FPU (SCB->CPACR CP10 & CP11 = Full Access) + DSB/ISB.
pub inline fn mmioEnableFpu() void {
    if (is_freestanding) {
        const cpacr: *volatile u32 = @ptrFromInt(Ra8d2Base.scb_cpacr);
        cpacr.* |= 0x00F0_0000;
        dsb();
        isb();
    }
}

/// Set ARMv8-M Vector Table Offset Register (`SCB->VTOR`) + DSB/ISB.
pub inline fn mmioSetVtor(vector_table_addr: u32) void {
    if (is_freestanding) {
        const vtor: *volatile u32 = @ptrFromInt(Ra8d2Base.scb_vtor);
        vtor.* = vector_table_addr;
        dsb();
        isb();
    }
}

/// Set ARMv8-M Main Stack Pointer Limit (`MSPLIM`) for hardware stack-overflow protection.
pub inline fn mmioSetMspLim(stack_limit_addr: u32) void {
    if (is_freestanding) {
        asm volatile ("msr msplim, %[lim]"
            :
            : [lim] "r" (stack_limit_addr),
            : .{ .memory = true });
        isb();
    }
}

/// Configure ARMv8-M PMSAv8 MPU on CPU0 (Cortex-M85) to mark `SRAM_IPC` (`0x2218_0000`, 64 KiB)
/// as Non-Cacheable Normal memory (MAIR0 attr0 = 0x44) with `PRIVDEFENA | ENABLE`.
pub fn mmioMpuConfigureIpcNonCacheable(mpu: *volatile MpuRegs) void {
    dmb();
    mpu.CTRL = 0; // Disable MPU while programming regions
    mpu.MAIR0 = (mpu.MAIR0 & ~@as(u32, 0xFF)) | 0x44; // Attr0: Normal Outer/Inner Non-Cacheable
    mpu.RNR = 0;
    // RBAR: BASE=0x2218_0000, SH=Inner Shareable (0b11 << 3), AP=RW Any (0b01 << 1), XN=1
    mpu.RBAR = (0x2218_0000 & ~@as(u32, 0x1F)) | (0b11 << 3) | (0b01 << 1) | 1;
    // RLAR: LIMIT=0x2218_FFE0 (64 KiB inclusive), AttrIdx=0, EN=1
    mpu.RLAR = (0x2218_FFE0 & ~@as(u32, 0x1F)) | (0 << 1) | 1;
    mpu.CTRL = 0x05; // PRIVDEFENA | ENABLE
    dsb();
    isb();
}

/// Unlock SYSC PRCR groups (0x4001_E3FA).
pub inline fn mmioPrcrUnlock(groups: u16) void {
    if (is_freestanding) {
        const prcr: *volatile u16 = @ptrFromInt(Ra8d2Base.sysc_prcr);
        prcr.* = PrcrBits.key | (groups & 0x003B);
    }
}

/// Lock all SYSC PRCR groups.
pub inline fn mmioPrcrLock() void {
    if (is_freestanding) {
        const prcr: *volatile u16 = @ptrFromInt(Ra8d2Base.sysc_prcr);
        prcr.* = PrcrBits.key;
    }
}

/// Configure RA8D2 clock dividers and system clock source under `PRCR.PRC0`.
pub fn mmioSyscInitClocks() void {
    if (is_freestanding) {
        mmioPrcrUnlock(0x0003); // PRC0 (clock) + PRC1 (LPM/CPU1)
        const moscwtcr: *volatile u8 = @ptrFromInt(Ra8d2Base.sysc_moscwtcr);
        const mosccr: *volatile u8 = @ptrFromInt(Ra8d2Base.sysc_mosccr);
        const oscsf: *const volatile u8 = @ptrFromInt(Ra8d2Base.sysc_oscsf);
        const pllccr: *volatile u32 = @ptrFromInt(Ra8d2Base.sysc_pllccr);
        const pllccr2: *volatile u16 = @ptrFromInt(Ra8d2Base.sysc_pllccr2);
        const pllcr: *volatile u8 = @ptrFromInt(Ra8d2Base.sysc_pllcr);
        const sckdivcr: *volatile u32 = @ptrFromInt(Ra8d2Base.sysc_sckdivcr);
        const sckdivcr2: *volatile u16 = @ptrFromInt(Ra8d2Base.sysc_sckdivcr2);
        const sckscr: *volatile u8 = @ptrFromInt(Ra8d2Base.sysc_sckscr);

        // 1. Start 24 MHz Main XTAL and wait for MOSCSF (bit 3).
        moscwtcr.* = 0x05;
        mosccr.* = 0x00;
        var spins: u32 = 0;
        while ((oscsf.* & 0x08) == 0 and spins < 100_000) : (spins += 1) {}

        // 2. Configure PLL1 while stopped: 24 MHz / 3 * 250 = 2 GHz VCO; PLODIVP=/2 -> 1 GHz.
        pllccr.* = 0x0000_FA02;
        pllccr2.* = 0x0451;
        pllcr.* = 0x00;
        spins = 0;
        while ((oscsf.* & 0x20) == 0 and spins < 100_000) : (spins += 1) {}

        // 3. Program bus dividers (FCLK/8, ICLK/4, PCLKE/4, BCLK/8, PCLKA/8, PCLKB/16, PCLKC/8, PCLKD/4)
        //    and core dividers (CPUCLK0=/2 = 500 MHz, CPUCLK1=/4 = 250 MHz, NPUCLK=/2, MRICLK=/4).
        sckdivcr.* = 0x3223_3432;
        sckdivcr2.* = 0x2121;

        // 4. Switch system clock source to PLL1 (CKSEL = 5) once locked.
        if ((oscsf.* & 0x20) != 0) {
            sckscr.* = 0x05;
        }
        mmioPrcrLock();
    }
}

/// Program CPU1 initial vector base (`0x020F_0000`) and release CPU1 from reset via SYSC.
pub fn mmioSyscReleaseCpu1(cpu1_vtor: u32) void {
    if (is_freestanding) {
        mmioPrcrUnlock(PrcrBits.prc5_rst | PrcrBits.prc1_lpm);
        const vtor_reg: *volatile u32 = @ptrFromInt(Ra8d2Base.sysc_cpu1initvtor);
        const ctrl_reg: *volatile u32 = @ptrFromInt(Ra8d2Base.sysc_cpu1ctrl);
        vtor_reg.* = cpu1_vtor;
        dsb();
        ctrl_reg.* = 0x0000_0001; // Release CPU1 from wait/reset
        mmioPrcrLock();
    }
}

/// Un-gate CPU1 safety peripherals in `MSTPCRB/D/E` (`SPI0`, `ADC_B`, `POEG0`, `AGT0`, `GPT0`, `GPT3`).
pub fn mmioMstpUngateCpu1(mstp: *volatile MstpRegs) void {
    mstp.MSTPCRB &= ~MstpBits.spi0;
    mstp.MSTPCRD &= ~(MstpBits.adc_b | MstpBits.poeg0 | MstpBits.agt0);
    mstp.MSTPCRE &= ~(MstpBits.gpt0 | MstpBits.gpt3);
    // Mandatory read-back to settle module-stop cancellation on silicon.
    _ = mstp.MSTPCRE;
}

/// Un-gate CPU0 UI/sensor peripherals in `MSTPCRB` (`RIIC0`, `RIIC1`).
pub fn mmioMstpUngateCpu0(mstp: *volatile MstpRegs) void {
    mstp.MSTPCRB &= ~(MstpBits.riic0 | MstpBits.riic1);
    _ = mstp.MSTPCRB;
}

/// Unlock RA8D2 `PFS` write protection (`PWPR` & `PWPRS`, HUM Ch 20.2.6-7).
pub fn mmioPfsUnlock() void {
    if (is_freestanding) {
        const pwpr: *volatile u8 = @ptrFromInt(Ra8d2Base.pmisc_pwpr);
        const pwprs: *volatile u8 = @ptrFromInt(Ra8d2Base.pmisc_pwprs);
        pwpr.* = 0x00; // Clear B0WI
        pwpr.* = 0x40; // Set PFSWE
        pwprs.* = 0x00; // Clear B0WI (Secure path)
        pwprs.* = 0x40; // Set PFSWE (Secure path)
    }
}

/// Re-lock RA8D2 `PFS` write protection (`PWPR` & `PWPRS`).
pub fn mmioPfsLock() void {
    if (is_freestanding) {
        const pwpr: *volatile u8 = @ptrFromInt(Ra8d2Base.pmisc_pwpr);
        const pwprs: *volatile u8 = @ptrFromInt(Ra8d2Base.pmisc_pwprs);
        pwpr.* = 0x00; // Clear PFSWE
        pwpr.* = 0x80; // Set B0WI
        pwprs.* = 0x00;
        pwprs.* = 0x80;
    }
}

/// Program one `PmnPFS` register cleanly (clears PMR first to avoid function-switch glitch).
pub fn mmioPfsWritePin(port: u8, pin: u4, val: u32) void {
    if (is_freestanding) {
        const addr = Ra8d2Base.pfs + (@as(usize, port) * 16 + @as(usize, pin)) * 4;
        const reg: *volatile u32 = @ptrFromInt(addr);
        reg.* = 0; // Return to GPIO before applying new peripheral routing
        reg.* = val;
    }
}

/// Configure all CPU1 safety/sensor/actuator pins via `PFS` (guarded with `PWPR`/`PWPRS`).
pub fn mmioPinmuxInitCpu1() void {
    mmioPfsUnlock();
    // PORT0: ADC_B analog inputs (AN000..AN002) and active-low rocker switches (P004..P006)
    mmioPfsWritePin(0, PinBits.p0_pressure_adc, PfsBits.asel_analog);
    mmioPfsWritePin(0, PinBits.p0_vref_5v_div, PfsBits.asel_analog);
    mmioPfsWritePin(0, PinBits.p0_board_ntc, PfsBits.asel_analog);
    mmioPfsWritePin(0, PinBits.p0_sw_brew_n, PfsBits.pcr_pullup);
    mmioPfsWritePin(0, PinBits.p0_sw_steam_n, PfsBits.pcr_pullup);
    mmioPfsWritePin(0, PinBits.p0_sw_power_n, PfsBits.pcr_pullup);

    // PORT1: POEG_HV_FAULT_N (P100/GTETRGA), actuators (P101..P104), ZCD (P105/IRQ0),
    // TPS3823 WDI (P106), HV_EN_SENSE_IN (P107), BLDC PWM (P112/GTIOC3B), BLDC TACH (P113)
    mmioPfsWritePin(1, PinBits.p1_poeg_hv_fault_n, PfsBits.pmr_periph | PfsBits.psel_gpt_poeg | PfsBits.pcr_pullup);
    mmioPfsWritePin(1, PinBits.p1_boiler_ssr_ctrl, PfsBits.pdr);
    mmioPfsWritePin(1, PinBits.p1_pump_triac_ctrl, PfsBits.pdr);
    mmioPfsWritePin(1, PinBits.p1_solenoid_triac_ctrl, PfsBits.pdr);
    mmioPfsWritePin(1, PinBits.p1_safety_relay_en, PfsBits.pdr);
    mmioPfsWritePin(1, PinBits.p1_ac_zerocross_irq, PfsBits.isel_irq | PfsBits.pcr_pullup);
    mmioPfsWritePin(1, PinBits.p1_wdt_heartbeat_out, PfsBits.pdr);
    mmioPfsWritePin(1, PinBits.p1_hv_en_sense_in, 0);
    mmioPfsWritePin(1, PinBits.p1_bldc_pwm_out, PfsBits.pmr_periph | PfsBits.psel_gpt_poeg);
    mmioPfsWritePin(1, PinBits.p1_bldc_tach_in, PfsBits.isel_irq | PfsBits.pcr_pullup);

    // PORT7: MAX31865 SPI0 (P700..P702), manual active-low CS (P703 HIGH), DRDY_N (P704)
    mmioPfsWritePin(7, PinBits.p7_rtd_spi_cipo, PfsBits.pmr_periph | PfsBits.psel_spi);
    mmioPfsWritePin(7, PinBits.p7_rtd_spi_copi, PfsBits.pmr_periph | PfsBits.psel_spi);
    mmioPfsWritePin(7, PinBits.p7_rtd_spi_sck, PfsBits.pmr_periph | PfsBits.psel_spi);
    mmioPfsWritePin(7, PinBits.p7_rtd_spi_cs_n, PfsBits.pdr | PfsBits.podr);
    mmioPfsWritePin(7, PinBits.p7_rtd_drdy_n, PfsBits.pcr_pullup);
    mmioPfsLock();
}

/// Configure external IRQ pin sense (`IRQCRi`: 0=falling, 1=rising, 2=both edges, 3=low)
/// BEFORE linking the event in `ICU.IELSR` (per HUM Ch 14.2.12).
pub fn mmioIcuConfigureIrqPin(irq_channel: u5, sense: u2, filter_enable: bool) void {
    if (is_freestanding) {
        const off: usize = if (irq_channel < 16)
            @as(usize, irq_channel)
        else
            0x14 + @as(usize, irq_channel - 16);
        const reg: *volatile u8 = @ptrFromInt(Ra8d2Base.icu + off);
        const flt: u8 = if (filter_enable) 0x80 else 0x00;
        reg.* = @as(u8, sense) | flt;
    }
}

/// Route an ICU event to CPU1 via `INTSELR`, bind `ICU1.IELSR[slot]`, and enable NVIC `slot`.
pub fn mmioIcuRouteEventToCpu1(slot: u8, event_num: u16) void {
    if (is_freestanding) {
        // 1. Select CPU1 in COMMON_ICU.INTSELR
        const word_idx: usize = @as(usize, event_num) / 32;
        const bit_shift: u5 = @intCast(event_num % 32);
        const intsel: *volatile u32 = @ptrFromInt(Ra8d2Base.icu_intselr + word_idx * 4);
        intsel.* |= (@as(u32, 1) << bit_shift);

        // 2. Program CPU1 IELSR[slot] = event_num (clears IR bit 16 as well)
        const ielsr: *volatile u32 = @ptrFromInt(Ra8d2Base.icu_ielsr + @as(usize, slot) * 4);
        ielsr.* = @as(u32, event_num & 0x03FF);

        // 3. Clear any stale NVIC pending bit and enable NVIC IRQ slot
        const nvic_word: usize = @as(usize, slot) / 32;
        const nvic_bit: u32 = @as(u32, 1) << @as(u5, @intCast(slot % 32));
        const icpr: *volatile u32 = @ptrFromInt(Ra8d2Base.nvic_icpr0 + nvic_word * 4);
        const iser: *volatile u32 = @ptrFromInt(Ra8d2Base.nvic_iser0 + nvic_word * 4);
        icpr.* = nvic_bit;
        iser.* = nvic_bit;
    }
}

/// Clear latched `ICU.IELSR[slot].IR` interrupt status flag (W0C bit 16).
pub inline fn mmioIcuClearIrFlag(slot: u8) void {
    if (is_freestanding) {
        const ielsr: *volatile u32 = @ptrFromInt(Ra8d2Base.icu_ielsr + @as(usize, slot) * 4);
        ielsr.* &= ~@as(u32, 1 << 16);
    }
}

/// Initialize IWDT control register and perform initial refresh sequence.
pub fn mmioIwdtInit(regs: *volatile IwdtRegs) void {
    // 2048-cycle timeout, PCLK/128, 0%-100% refresh window, reset on underflow.
    regs.IWDTCR = 0x3332;
    regs.IWDTRCR = 0x80; // RSTIRQS = 1 (reset output)
    mmioIwdtRefresh(regs);
}

/// Initialize WDT1 control register and perform initial refresh sequence.
pub fn mmioWdt1Init(regs: *volatile Wdt1Regs) void {
    regs.WDTCR = 0x3332;
    regs.WDTRCR = 0x80;
    mmioWdt1Refresh(regs);
}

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

/// Configure `POEG0` external `P100/GTETRGA` detection (`PIDE`) and active-low inversion (`INV`).
/// Preserves W0C fault flags [2:0] and leaves SSF deasserted at nominal startup.
pub inline fn mmioPoegInit(regs: *volatile PoegRegs, invert_active_low: bool) void {
    const inv: u32 = if (invert_active_low) poeg_inv_mask else 0;
    regs.POEGG = poeg_w0c_preserve_mask | poeg_pide_mask | inv;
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

/// Initialize AGT0 as a free-running 16-bit hardware timer (PCLKB-derived).
pub fn mmioAgt0Init(agt: *volatile AgtRegs) void {
    agt.AGTCR = agt_cr_tstop;
    var spins: u32 = 0;
    while ((agt.AGTCR & agt_cr_tcstf) != 0 and spins < 256) : (spins += 1) {}
    agt.AGTMR1 = 0x00; // Timer mode, PCLKB/1
    agt.AGTMR2 = 0x00;
    agt.AGT = 0xFFFF;
    agt.AGTCR = agt_cr_tstart;
}

/// Read current 16-bit hardware count from AGT0.
pub inline fn mmioAgt0ReadCount(agt: *const volatile AgtRegs) u16 {
    return agt.AGT;
}

/// Compute a monotonic microsecond timestamp by combining the 1 ms `uptime_ms`
/// counter with the live ARMv8-M `SysTick.CVR` sub-millisecond hardware counter
/// (4 ns resolution @ 250 MHz, eliminating 1 ms ZCD edge quantization jitter).
pub fn mmioReadMonotonicUs(uptime_ms_ptr: *const volatile u32, st: *const volatile SysTickRegs) u32 {
    var tries: u8 = 0;
    while (tries < 4) : (tries += 1) {
        const ms1 = uptime_ms_ptr.*;
        const rvr = st.RVR & 0x00FF_FFFF;
        const cvr = st.CVR & 0x00FF_FFFF;
        const ms2 = uptime_ms_ptr.*;
        if (ms1 == ms2) {
            const sub_us: u32 = if (rvr > 0 and cvr <= rvr)
                @intCast((@as(u64, rvr - cvr) * 1000) / (@as(u64, rvr) + 1))
            else
                0;
            return (ms1 *% 1000) +% @min(sub_us, 999);
        }
    }
    return uptime_ms_ptr.* *% 1000;
}

/// Configure `GPT0` linked to `POEG0` (group A) so `POEG0.SSF` or `P100/GTETRGA`
/// immediately forces GPT0 outputs to safe LOW state.
pub fn mmioGpt0InitPoegLinked(gpt_base: usize) void {
    const gtpr: *volatile u32 = @ptrFromInt(gpt_base + GptOff.gtpr);
    const gtccra: *volatile u32 = @ptrFromInt(gpt_base + GptOff.gtccra);
    const gtior: *volatile u32 = @ptrFromInt(gpt_base + GptOff.gtior);
    const gtintad: *volatile u32 = @ptrFromInt(gpt_base + GptOff.gtintad);
    const gtcr: *volatile u32 = @ptrFromInt(gpt_base + GptOff.gtcr);
    gtpr.* = 1000;
    gtccra.* = 500;
    gtior.* = GptOff.gtior_oadf_low;
    gtintad.* = 0; // Link to POEG group A (POEG0)
    gtcr.* |= GptOff.gtcr_cst;
}

/// Configure `GPT3 B` (`P112 / GTIOC3B`) for optional 24 V BLDC pump PWM output.
pub fn mmioGpt3InitBldcPwm(gpt_base: usize, period_counts: u32) void {
    const ch3 = gpt_base + 3 * Ra8d2Base.gpt_stride;
    const gtcr: *volatile u32 = @ptrFromInt(ch3 + GptOff.gtcr);
    const gtpr: *volatile u32 = @ptrFromInt(ch3 + GptOff.gtpr);
    const gtccrb: *volatile u32 = @ptrFromInt(ch3 + GptOff.gtccrb);
    const gtior: *volatile u32 = @ptrFromInt(ch3 + GptOff.gtior);
    const gtintad: *volatile u32 = @ptrFromInt(ch3 + GptOff.gtintad);
    gtcr.* &= ~GptOff.gtcr_cst;
    gtpr.* = if (period_counts > 0) period_counts else 1000;
    gtccrb.* = 0;
    gtior.* = GptOff.gtior_obe | GptOff.gtior_obdf_low;
    gtintad.* = 0; // Link to POEG0
    gtcr.* |= GptOff.gtcr_cst;
}

/// Update `GPT3 B` (`P112 / GTIOC3B`) BLDC pump PWM duty cycle (`0..1000` permille).
pub fn mmioGpt3SetBldcDuty(gpt_base: usize, duty_permille: u16) void {
    const ch3 = gpt_base + 3 * Ra8d2Base.gpt_stride;
    const gtpr: *const volatile u32 = @ptrFromInt(ch3 + GptOff.gtpr);
    const gtccrb: *volatile u32 = @ptrFromInt(ch3 + GptOff.gtccrb);
    const period = gtpr.*;
    const clamped: u32 = @min(duty_permille, 1000);
    gtccrb.* = @intCast((@as(u64, period) * clamped) / 1000);
}

/// Initialize RA8D2 VBATT Hardware RTC (SOSC 32.768 kHz, 24-hour mode, start counter).
pub fn mmioRtcInit(regs: *volatile RtcRegs) void {
    regs.RCR4 = rtc_rcr4_sosc;
    if ((regs.RCR2 & rtc_rcr2_start) != 0 and (regs.RCR2 & rtc_rcr2_hr24) != 0) {
        return; // Already running in 24-hour mode on VBATT backup
    }
    regs.RCR2 &= ~rtc_rcr2_start;
    var spins: u32 = 0;
    while ((regs.RCR2 & rtc_rcr2_start) != 0 and spins < 256) : (spins += 1) {}
    regs.RCR2 = rtc_rcr2_hr24;
    regs.RCR2 = rtc_rcr2_hr24 | rtc_rcr2_start;
    spins = 0;
    while ((regs.RCR2 & rtc_rcr2_start) == 0 and spins < 256) : (spins += 1) {}
}

/// Write calendar datetime to RA8D2 VBATT RTC registers (stops `RCR2.START=0`,
/// writes BCD `RSECCNT..RYRCNT`, restarts `RCR2.START=1` per R01UH1065EJ).
pub fn mmioRtcWriteDatetime(regs: *volatile RtcRegs, dt: rtc.RtcDatetime) void {
    if (!dt.isValid()) return;
    regs.RCR2 &= ~rtc_rcr2_start;
    var spins: u32 = 0;
    while ((regs.RCR2 & rtc_rcr2_start) != 0 and spins < 256) : (spins += 1) {}

    regs.RCR2 |= rtc_rcr2_hr24;
    const yr_off: u8 = @intCast(@min(dt.year -| 2000, 99));
    regs.RSECCNT = rtc.binToBcd(dt.second);
    regs.RMINCNT = rtc.binToBcd(dt.minute);
    regs.RHRCNT = rtc.binToBcd(dt.hour);
    regs.RWKCNT = dt.weekday & 0x07;
    regs.RDAYCNT = rtc.binToBcd(dt.day);
    regs.RMONCNT = rtc.binToBcd(dt.month);
    regs.RYRCNT = rtc.binToBcd(yr_off);

    regs.RCR2 |= rtc_rcr2_start;
    spins = 0;
    while ((regs.RCR2 & rtc_rcr2_start) == 0 and spins < 256) : (spins += 1) {}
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

/// Rollover-safe read of calendar datetime from RA8D2 VBATT RTC registers (R01UH1065EJ).
pub fn mmioRtcReadDatetime(regs: *const volatile RtcRegs) rtc.RtcDatetime {
    var tries: u8 = 0;
    var out: rtc.RtcDatetime = .{};
    while (tries < 4) : (tries += 1) {
        const sec1 = regs.RSECCNT;
        const yr_bcd = regs.RYRCNT;
        const yr_ones = yr_bcd & 0x0F;
        const yr_tens = (yr_bcd >> 4) & 0x0F;
        out = .{
            .year = 2000 + yr_tens * 10 + yr_ones,
            .month = rtc.bcdToBin(regs.RMONCNT & 0x1F),
            .day = rtc.bcdToBin(regs.RDAYCNT & 0x3F),
            .weekday = regs.RWKCNT & 0x07,
            .hour = rtc.bcdToBin(regs.RHRCNT & 0x3F),
            .minute = rtc.bcdToBin(regs.RMINCNT & 0x7F),
            .second = rtc.bcdToBin(sec1 & 0x7F),
        };
        if (regs.RSECCNT == sec1) break;
    }
    return out;
}

/// Configure output pin directions (`PCNTR1.PDR[15:0]`) once during early startup
/// with interrupts disabled before runtime atomic `PCNTR3` operations.
pub inline fn mmioPortConfigureOutputs(port: *volatile PortRegs, pdr_mask: u32) void {
    port.PCNTR1 |= (pdr_mask & 0x0000_FFFF);
}

/// Atomically drive a single PORT output pin using `PCNTR3` (POSR low 16 / PORR high 16).
/// Zero read-modify-write hazard against concurrent ISRs.
pub inline fn mmioPortSetOutputPin(port: *volatile PortRegs, pin: u4, high: bool) void {
    const bit: u32 = @as(u32, 1) << pin;
    port.PCNTR3 = if (high) bit else (bit << 16);
}

/// Atomically toggle a single PORT output pin using `PCNTR3` (POSR/PORR) so
/// neighboring pins (e.g., actuators `P101..P104` when toggling `P106` WDI) are never touched.
pub inline fn mmioPortToggleOutputPin(port: *volatile PortRegs, pin: u4) void {
    const podr_mask: u32 = @as(u32, 1) << (@as(u5, pin) + 16);
    const is_high = (port.PCNTR1 & podr_mask) != 0;
    mmioPortSetOutputPin(port, pin, !is_high);
}

/// Read live external pin input level from PORT.PCNTR2.PIDR[15:0].
pub inline fn mmioPortReadPin(port: *const volatile PortRegs, pin: u4) bool {
    const mask: u32 = @as(u32, 1) << pin;
    return (port.PCNTR2 & mask) != 0;
}

/// Read external TPS3823/POEG hardware `HV_EN_SENSE_IN` (`P107`) live level.
pub inline fn mmioPortReadHvEnSense(port1: *const volatile PortRegs) bool {
    return mmioPortReadPin(port1, PinBits.p1_hv_en_sense_in);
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

/// Atomically clear ALL 4 mains actuator outputs (`P101..P104`) in a single
/// `PORT1.PCNTR3` PORR write (used in `faultLoop()` and immediate safe-state cutoffs).
pub inline fn mmioPortClearAllActuators(port1: *volatile PortRegs) void {
    port1.PCNTR3 = port1_actuator_mask << 16;
}

/// Atomically drive heater SSR, pump TRIAC, solenoid TRIAC, and 16 A safety relay on
/// PORT1 (`P101..P104`) via a single 32-bit `PORT1.PCNTR3` (PORR[31:16] | POSR[15:0]) write,
/// eliminating all RMW races with ISRs and preserving `P106` (`WDT_HEARTBEAT_OUT`).
pub inline fn mmioPortApplyActuators(port1: *volatile PortRegs, out: ac.ActuatorOutputs) void {
    var posr: u32 = 0;
    if (out.boiler_ssr_on) posr |= @as(u32, 1) << PinBits.p1_boiler_ssr_ctrl;
    if (out.ulka_triac_on) posr |= @as(u32, 1) << PinBits.p1_pump_triac_ctrl;
    if (out.solenoid_open) posr |= @as(u32, 1) << PinBits.p1_solenoid_triac_ctrl;
    if (out.safety_relay_closed) posr |= @as(u32, 1) << PinBits.p1_safety_relay_en;
    const porr: u32 = port1_actuator_mask & ~posr;
    port1.PCNTR3 = (porr << 16) | posr;
}

/// Initialize RA8D2 `SPI0` in Controller Mode 3 (`CPOL=1, CPHA=1`, 8-bit MSB-first)
/// for MAX31865 PT1000 communication and deassert `P703` (`RTD_SPI_CS_N`) HIGH.
pub fn mmioSpi0Init(spi0: *volatile SpiBRegs, port7: *volatile PortRegs) void {
    spi0.SPCR = 0; // Disable SPE before changing configuration
    spi0.SPDCR = 0;
    spi0.SPBR = 31; // Conservative ~1-2 MHz SCK divider for MAX31865 (max 5 MHz)
    spi0.SPCMD0 = spi_spcmd_spb_8bit | spi_spcmd_cpol | spi_spcmd_cpha;
    spi0.SPSRC = spi_spsr_cendf;
    spi0.SPCR = spi_spcr_mstr | spi_spcr_spe;
    mmioPortConfigureOutputs(port7, @as(u32, 1) << PinBits.p7_rtd_spi_cs_n);
    mmioPortSetOutputPin(port7, PinBits.p7_rtd_spi_cs_n, true);
}

/// Single 8-bit full-duplex transfer on RA8D2 `SPI0` with Controller-mode guarantee
/// and bounded `SPSR.SPTEF` / `SPSR.SPRF` status polling.
pub inline fn mmioSpi0TransferByte(spi0: *volatile SpiBRegs, tx: u8) u8 {
    if ((spi0.SPCR & (spi_spcr_mstr | spi_spcr_spe)) != (spi_spcr_mstr | spi_spcr_spe)) {
        spi0.SPCMD0 = spi_spcmd_spb_8bit | spi_spcmd_cpol | spi_spcmd_cpha;
        spi0.SPCR = spi_spcr_mstr | spi_spcr_spe;
    }
    var spins: u32 = 0;
    while ((spi0.SPSR & spi_spsr_sptef) == 0 and spins < 4096) : (spins += 1) {}
    spi0.SPDR_BYTE = tx;
    spins = 0;
    while ((spi0.SPSR & spi_spsr_sprf) == 0 and spins < 4096) : (spins += 1) {}
    return spi0.SPDR_BYTE;
}

/// Transmit MAX31865 power-on configuration frame (`0x80 -> cfg_byte`, e.g. `0xC0` or `0xC2`)
/// over `SPI0` with `P703` active-low CS and read back register `0x00` to verify.
pub fn mmioSpi0InitMax31865(spi0: *volatile SpiBRegs, port7: *volatile PortRegs, cfg_byte: u8) u8 {
    mmioPortSetOutputPin(port7, PinBits.p7_rtd_spi_cs_n, true);
    mmioPortSetOutputPin(port7, PinBits.p7_rtd_spi_cs_n, false);
    _ = mmioSpi0TransferByte(spi0, 0x80); // Write CONFIG register (0x00 | 0x80)
    _ = mmioSpi0TransferByte(spi0, cfg_byte);
    mmioPortSetOutputPin(port7, PinBits.p7_rtd_spi_cs_n, true);

    // Read back CONFIG register (0x00) for verification.
    mmioPortSetOutputPin(port7, PinBits.p7_rtd_spi_cs_n, false);
    _ = mmioSpi0TransferByte(spi0, 0x00);
    const readback = mmioSpi0TransferByte(spi0, 0x00);
    mmioPortSetOutputPin(port7, PinBits.p7_rtd_spi_cs_n, true);
    return readback;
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

/// Initialize RA8D2 `ADC_B` clock and perform ADC0 self-calibration with bounded status polls.
pub fn mmioAdcBInit(adc_base: usize) void {
    const adclkenr: *volatile u32 = @ptrFromInt(adc_base + AdcBOff.adclkenr);
    const adclksr: *const volatile u32 = @ptrFromInt(adc_base + AdcBOff.adclksr);
    const adcalstr: *volatile u32 = @ptrFromInt(adc_base + AdcBOff.adcalstr);
    const adcalendsr: *const volatile u32 = @ptrFromInt(adc_base + AdcBOff.adcalendsr);
    const adcalendscr: *volatile u32 = @ptrFromInt(adc_base + AdcBOff.adcalendscr);

    adclkenr.* = AdcBOff.clken;
    var spins: u32 = 0;
    while ((adclksr.* & AdcBOff.clken) == 0 and spins < 1024) : (spins += 1) {}

    adcalendscr.* = AdcBOff.calend0;
    adcalstr.* = AdcBOff.cal_adc0;
    spins = 0;
    while ((adcalendsr.* & AdcBOff.calend0) == 0 and spins < 2048) : (spins += 1) {}
    adcalendscr.* = AdcBOff.calend0;
}

/// Trigger and poll a 12-bit single scan on any RA8D2 `ADC_B` channel (`AN000..AN002`)
/// with bounded scan-end polling before reading `ADDR0`.
pub inline fn mmioAdcBScanChannel(adc_base: usize, channel: u8) u16 {
    const adchcr0: *volatile u32 = @ptrFromInt(adc_base + AdcBOff.adchcr0);
    const addopcrc0: *volatile u32 = @ptrFromInt(adc_base + AdcBOff.addopcrc0);
    const adsger: *volatile u32 = @ptrFromInt(adc_base + AdcBOff.adsger);
    const adstr0: *volatile u32 = @ptrFromInt(adc_base + AdcBOff.adstr0);
    const adsr: *const volatile u32 = @ptrFromInt(adc_base + AdcBOff.adsr);
    const adscanendsr: *const volatile u32 = @ptrFromInt(adc_base + AdcBOff.adscanendsr);
    const adscanendscr: *volatile u32 = @ptrFromInt(adc_base + AdcBOff.adscanendscr);
    const addr0: *const volatile u32 = @ptrFromInt(adc_base + AdcBOff.addr0);

    adchcr0.* = (@as(u32, channel) << 8) | 1; // CNVCS=channel, SGSEL=1 (group 0)
    addopcrc0.* = AdcBOff.opcrc_12bit;
    adsger.* = 1;
    adscanendscr.* = AdcBOff.scend0;
    adstr0.* = AdcBOff.adst;

    var spins: u32 = 0;
    while ((adscanendsr.* & AdcBOff.scend0) == 0 and spins < 1024) : (spins += 1) {}
    spins = 0;
    while ((adsr.* & AdcBOff.adact0) != 0 and spins < 1024) : (spins += 1) {}
    adscanendscr.* = AdcBOff.scend0;
    return @truncate(addr0.* & 0x0FFF);
}

/// Trigger and read a 12-bit single scan on RA8D2 ADC_B slot 0 / AN000 (pressure transducer).
pub inline fn mmioAdcBScanPressure(adc_base: usize) u16 {
    return mmioAdcBScanChannel(adc_base, 0);
}

/// Read 12-bit `AN001` (`VREF_5V_DIV_ADC`, ratiometric 5V/2 divider diagnostic).
pub inline fn mmioAdcBScanVref5vDiv(adc_base: usize) u16 {
    return mmioAdcBScanChannel(adc_base, 1);
}

/// Read 12-bit `AN002` (`BOARD_NTC_ADC`, HV power-board ambient/over-temp NTC).
pub inline fn mmioAdcBScanBoardNtc(adc_base: usize) u16 {
    return mmioAdcBScanChannel(adc_base, 2);
}

/// Configure ARMv8-M SysTick for 1 ms periodic interrupts.
pub inline fn mmioSysTickInit(st: *volatile SysTickRegs, reload: u32) void {
    st.CSR = 0;
    st.RVR = reload & 0x00FF_FFFF;
    st.CVR = 0;
    st.CSR = systick_csr_enable_irq_core;
}

/// Load the newest valid CRC32-sealed `MramScheduleRecord` from dual ping-pong
/// `MRAM_NVS` slots (`slot_a` and `slot_b`). Falls back to a sealed default record
/// if both slots are blank/uninitialized.
pub fn mramNvsLoadSchedule(slot_a: *const volatile rtc.MramScheduleRecord, slot_b: *const volatile rtc.MramScheduleRecord) rtc.MramScheduleRecord {
    const rec_a: rtc.MramScheduleRecord = slot_a.*;
    const rec_b: rtc.MramScheduleRecord = slot_b.*;
    const ok_a = rec_a.isValid();
    const ok_b = rec_b.isValid();
    if (ok_a and ok_b) {
        // Handle monotonic sequence numbers (with wrap-around comparison).
        const diff: i32 = @bitCast(rec_b.seq -% rec_a.seq);
        return if (diff > 0) rec_b else rec_a;
    }
    if (ok_a) return rec_a;
    if (ok_b) return rec_b;
    var def = rtc.MramScheduleRecord{};
    def.seal();
    return def;
}

/// Commit a `MramScheduleRecord` atomically to the INACTIVE ping-pong slot in `MRAM_NVS`
/// using RA8D2 Code-MRAM program control (`0x4013_F000` gate + `MRCPS` ready poll),
/// so power loss mid-write preserves the previous valid record intact.
pub fn mramNvsCommitSchedule(
    mrms_base: usize,
    slot_a: *volatile rtc.MramScheduleRecord,
    slot_b: *volatile rtc.MramScheduleRecord,
    rec: rtc.MramScheduleRecord,
) bool {
    const cur_a: rtc.MramScheduleRecord = slot_a.*;
    const cur_b: rtc.MramScheduleRecord = slot_b.*;
    const ok_a = cur_a.isValid();
    const ok_b = cur_b.isValid();

    var next_seq: u32 = 1;
    var target = slot_a;
    if (ok_a and ok_b) {
        const diff: i32 = @bitCast(cur_b.seq -% cur_a.seq);
        if (diff > 0) {
            next_seq = cur_b.seq +% 1;
            target = slot_a;
        } else {
            next_seq = cur_a.seq +% 1;
            target = slot_b;
        }
    } else if (ok_a) {
        next_seq = cur_a.seq +% 1;
        target = slot_b;
    } else if (ok_b) {
        next_seq = cur_b.seq +% 1;
        target = slot_a;
    }

    var sealed = rec;
    sealed.seq = if (next_seq == 0) 1 else next_seq;
    sealed.seal();

    const mrcpc0: *volatile u32 = @ptrFromInt(mrms_base + MrmsCodeOff.mrcpc0);
    const mrcps: *const volatile u32 = @ptrFromInt(mrms_base + MrmsCodeOff.mrcps);

    // Open Code-MRAM program gate, write 32-bit words, wait for MRCPS buffer-empty/idle, close gate.
    mrcpc0.* = 0x0000_0001;
    dmb();
    const src_words: *const [11]u32 = @ptrCast(@alignCast(&sealed));
    const dst_words: *volatile [11]u32 = @ptrCast(@alignCast(target));
    for (0..11) |i| {
        dst_words[i] = src_words[i];
    }
    dsb();
    var spins: u32 = 0;
    while (((mrcps.* & MrmsCodeOff.mrcps_prgbsyc) != 0 or (mrcps.* & MrmsCodeOff.mrcps_abufemp) == 0) and spins < 4096) : (spins += 1) {}
    mrcpc0.* = 0x0000_0000;
    dsb();

    const verify: rtc.MramScheduleRecord = target.*;
    return verify.isValid() and verify.seq == sealed.seq and verify.crc32 == sealed.crc32;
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

test "MMIO helpers enforce atomic PORT1 PCNTR3, POEG PIDE/W0C, RTC write, SPI0 Controller, MPU, and MRAM NVS ping-pong" {
    var poeg = PoegRegs{ .POEGG = 0 };
    mmioPoegInit(&poeg, true);
    try std.testing.expectEqual(poeg_w0c_preserve_mask | poeg_pide_mask | poeg_inv_mask, poeg.POEGG);
    mmioPoegAssertShutoff(&poeg);
    try std.testing.expect((poeg.POEGG & (poeg_ssf_mask | poeg_w0c_preserve_mask)) == (poeg_ssf_mask | poeg_w0c_preserve_mask));
    mmioPoegClearShutoff(&poeg);
    try std.testing.expect((poeg.POEGG & poeg_ssf_mask) == 0);
    mmioPoegClearFlags(&poeg, poeg_pidf_mask);
    try std.testing.expect((poeg.POEGG & poeg_pidf_mask) == 0);
    try std.testing.expect((poeg.POEGG & (poeg_iocf_mask | poeg_ostpf_mask)) == (poeg_iocf_mask | poeg_ostpf_mask));

    var iwdt = std.mem.zeroes(IwdtRegs);
    mmioIwdtInit(&iwdt);
    try std.testing.expectEqual(iwdt_refresh_second, iwdt.IWDTRR);
    try std.testing.expectEqual(@as(u8, 0x80), iwdt.IWDTRCR);

    var wdt1 = std.mem.zeroes(Wdt1Regs);
    mmioWdt1Init(&wdt1);
    try std.testing.expectEqual(iwdt_refresh_second, wdt1.WDTRR);
    try std.testing.expectEqual(@as(usize, 0x4020_2700), Ra8d2Base.wdt1);

    // RTC init + write + readback round-trip
    var rtc_regs = std.mem.zeroes(RtcRegs);
    mmioRtcInit(&rtc_regs);
    try std.testing.expect((rtc_regs.RCR2 & (rtc_rcr2_hr24 | rtc_rcr2_start)) == (rtc_rcr2_hr24 | rtc_rcr2_start));
    mmioRtcWriteDatetime(&rtc_regs, .{
        .year = 2026,
        .month = 12,
        .day = 29,
        .weekday = 2,
        .hour = 6,
        .minute = 15,
        .second = 30,
    });
    const dt = mmioRtcReadDatetime(&rtc_regs);
    try std.testing.expectEqual(@as(u16, 2026), dt.year);
    try std.testing.expectEqual(@as(u8, 12), dt.month);
    try std.testing.expectEqual(@as(u8, 29), dt.day);
    try std.testing.expectEqual(@as(u8, 6), dt.hour);
    try std.testing.expectEqual(@as(u8, 15), dt.minute);
    try std.testing.expectEqual(@as(u8, 30), dt.second);

    mmioRtcProgramAlarm(&rtc_regs, .{ .weekday = 1, .hour = 6, .minute = 15, .second = 0 });
    try std.testing.expectEqual(@as(u8, 0x01 | rtc_alarm_enb), rtc_regs.RWKAR);
    try std.testing.expect((rtc_regs.RCR1 & rtc_rcr1_aie) != 0);

    // PORT0 active-low switch decode (P004=Brew LOW, P005=Steam HIGH, P006=Power LOW)
    var p0 = std.mem.zeroes(PortRegs);
    p0.PCNTR2 = (@as(u32, 1) << PinBits.p0_sw_steam_n);
    const sw = mmioPortReadSwitches(&p0);
    try std.testing.expect(sw.brew);
    try std.testing.expect(!sw.steam);
    try std.testing.expect(sw.power);

    // PORT1 atomic PCNTR3 actuator apply, clear-all, WDI toggle, and HV_EN sense read
    var p1 = std.mem.zeroes(PortRegs);
    mmioPortConfigureOutputs(&p1, port1_output_pdr_mask);
    try std.testing.expectEqual(port1_output_pdr_mask, p1.PCNTR1 & 0xFFFF);

    // Toggle P106 WDI from LOW -> HIGH writes ONLY POSR bit 6 (never touches P101..P104)
    mmioPortToggleOutputPin(&p1, PinBits.p1_wdt_heartbeat_out);
    try std.testing.expectEqual(@as(u32, 1) << PinBits.p1_wdt_heartbeat_out, p1.PCNTR3);

    // Apply actuators: SSR=1, Pump=0, Solenoid=1, Relay=1 -> atomic PCNTR3 POSR/PORR
    mmioPortApplyActuators(&p1, .{
        .boiler_ssr_on = true,
        .ulka_triac_on = false,
        .solenoid_open = true,
        .safety_relay_closed = true,
    });
    const expected_posr: u32 = (@as(u32, 1) << PinBits.p1_boiler_ssr_ctrl) |
        (@as(u32, 1) << PinBits.p1_solenoid_triac_ctrl) |
        (@as(u32, 1) << PinBits.p1_safety_relay_en);
    const expected_porr: u32 = @as(u32, 1) << PinBits.p1_pump_triac_ctrl;
    try std.testing.expectEqual((expected_porr << 16) | expected_posr, p1.PCNTR3);

    // Clear-all actuators writes atomic PORR for P101..P104 only
    mmioPortClearAllActuators(&p1);
    try std.testing.expectEqual(port1_actuator_mask << 16, p1.PCNTR3);

    // HV_EN_SENSE_IN (P107)
    p1.PCNTR2 = @as(u32, 1) << PinBits.p1_hv_en_sense_in;
    try std.testing.expect(mmioPortReadHvEnSense(&p1));

    // MSTP un-gating clears SPI0, ADC_B, POEG0, AGT0, GPT0, GPT3
    var mstp = MstpRegs{
        .MSTPCRA = 0xFFFF_FFF0,
        .MSTPCRB = 0xFFFF_FFFF,
        .MSTPCRC = 0xFFFF_FFFF,
        .MSTPCRD = 0xFFFF_FFFF,
        .MSTPCRE = 0xFFFF_FFFF,
    };
    mmioMstpUngateCpu1(&mstp);
    try std.testing.expect((mstp.MSTPCRB & MstpBits.spi0) == 0);
    try std.testing.expect((mstp.MSTPCRD & (MstpBits.adc_b | MstpBits.poeg0 | MstpBits.agt0)) == 0);
    try std.testing.expect((mstp.MSTPCRE & (MstpBits.gpt0 | MstpBits.gpt3)) == 0);

    // MPU Non-Cacheable SRAM_IPC region setup
    var mpu = std.mem.zeroes(MpuRegs);
    mmioMpuConfigureIpcNonCacheable(&mpu);
    try std.testing.expectEqual(@as(u32, 0x44), mpu.MAIR0 & 0xFF);
    try std.testing.expectEqual(@as(u32, 0x05), mpu.CTRL);
    try std.testing.expectEqual(@as(u32, 0x2218_0000), mpu.RBAR & ~@as(u32, 0x1F));

    // SysTick 1 ms + microsecond interpolation
    var st = std.mem.zeroes(SysTickRegs);
    mmioSysTickInit(&st, m33_systick_1ms_reload);
    st.CVR = 125_000; // Halfway through 1 ms tick -> ~500 us
    var ms: u32 = 42;
    const us = mmioReadMonotonicUs(&ms, &st);
    try std.testing.expect(us >= 42_495 and us <= 42_505);

    // MRAM NVS ping-pong persistence commit & reload
    var fake_mrms: [8]u32 = @splat(0);
    fake_mrms[MrmsCodeOff.mrcps / 4] = MrmsCodeOff.mrcps_abufemp;
    var slot_a: rtc.MramScheduleRecord = std.mem.zeroes(rtc.MramScheduleRecord);
    var slot_b: rtc.MramScheduleRecord = std.mem.zeroes(rtc.MramScheduleRecord);
    var rec1 = rtc.MramScheduleRecord{};
    rec1.days[1] = .{ .enabled = 1, .hour = 6, .minute = 15 };
    try std.testing.expect(mramNvsCommitSchedule(@intFromPtr(&fake_mrms), &slot_a, &slot_b, rec1));
    const loaded1 = mramNvsLoadSchedule(&slot_a, &slot_b);
    try std.testing.expectEqual(@as(u8, 1), loaded1.days[1].enabled);
    try std.testing.expectEqual(@as(u8, 6), loaded1.days[1].hour);
    try std.testing.expectEqual(@as(u32, 1), loaded1.seq);

    // Second commit writes to ping-pong partner slot B with seq = 2
    var rec2 = loaded1;
    rec2.days[2] = .{ .enabled = 1, .hour = 7, .minute = 0 };
    try std.testing.expect(mramNvsCommitSchedule(@intFromPtr(&fake_mrms), &slot_a, &slot_b, rec2));
    const loaded2 = mramNvsLoadSchedule(&slot_a, &slot_b);
    try std.testing.expectEqual(@as(u32, 2), loaded2.seq);
    try std.testing.expectEqual(@as(u8, 7), loaded2.days[2].hour);
    try std.testing.expectEqual(@as(usize, 0x2218_0000), Ra8d2Base.shared_sram);
}
