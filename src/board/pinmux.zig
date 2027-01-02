//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Canonical RA8D2 (`R7KA8D2KFLCAC`, 289-LFBGA) pinmux, I2C bus map, clock tree,
//! and `ra8_target_model`-backed peripheral base addresses for `ra8-espresso-controller`.
//!
//! Single source of truth pinned against `ra8-hardware/ra8-espresso-controller/specs/pinmux.json`,
//! `hv/exports/espresso_hv_bom.csv`, and Renesas RA8D2 HUM (`R01UH1065EJ`).

const std = @import("std");
const tm = @import("ra8_target_model");
const ra8_hal = @import("ra8_hal");

pub const Pin = struct {
    port: u8,
    pin: u4,

    pub fn encoded(self: Pin) u16 {
        return ra8_hal.gpio.encodePin(self.port, self.pin);
    }
};

pub const ActivePin = struct {
    port: u8,
    pin: u4,
    signal: []const u8,
    subsystem: []const u8,
    function: []const u8,
};

/// Canonical RA8D2 peripheral base addresses sourced directly from `ra8_target_model`.
pub const bases = struct {
    pub const icu_common: u32 = tm.bus.icu_common_base;
    pub const icu: u32 = tm.bus.icu_base;
    pub const icu_ielsr0: u32 = tm.bus.icu_ielsr0;
    pub const sysc: u32 = tm.sysc.base;
    pub const cpu_ctrl: u32 = tm.periph.ra8.cpu_ctrl.base;
    pub const ipc: u32 = tm.periph.ra8.ipc.base;
    pub const mrms: u32 = tm.periph.ra8.mrms.base;
    pub const maci: u32 = tm.periph.ra8.maci.base;
    pub const rtc: u32 = tm.periph.ra8.rtc.base;
    pub const iwdt: u32 = tm.periph.ra8.iwdt.base;
    pub const wdt0: u32 = tm.periph.ra8.wdt.instanceBase(0).?;
    pub const wdt1: u32 = tm.periph.ra8.wdt.instanceBase(1).?;
    pub const mstp: u32 = tm.bus.mstp_base;
    pub const poeg0: u32 = tm.periph.ra8.poeg.instanceBase(0).?;
    pub const agt0: u32 = tm.periph.ra8.agt.instanceBase(0).?;
    pub const gpt0: u32 = tm.periph.ra8.gpt.instanceBase(0).?;
    pub const gpt2: u32 = tm.periph.ra8.gpt.instanceBase(2).?;
    pub const gpt3: u32 = tm.periph.ra8.gpt.instanceBase(3).?;
    pub const gpt13: u32 = tm.periph.ra8.gpt.instanceBase(13).?;
    pub const adc_b: u32 = tm.periph.ra8.adc.base;
    pub const glcdc: u32 = tm.periph.ra8.glcdc.base;
    pub const drw: u32 = tm.periph.ra8.drw.base;
    pub const spi0: u32 = tm.periph.ra8.spi.instanceBase(0).?;
    pub const spi1: u32 = tm.periph.ra8.spi.instanceBase(1).?;
    pub const riic0: u32 = tm.periph.ra8.riic.instanceBase(0).?;
    pub const riic1: u32 = tm.periph.ra8.riic.instanceBase(1).?;
};

comptime {
    // Hardware-verified silicon base assertions (RA8FW-2707).
    if (bases.riic0 != 0x4025_E000) @compileError("RIIC0 base must be 0x4025_E000");
    if (bases.riic1 != 0x4025_E100) @compileError("RIIC1 base must be 0x4025_E100");
    if (bases.drw != 0x4044_4000) @compileError("DRW base must be 0x4044_4000");
    if (bases.glcdc != 0x4034_2000) @compileError("GLCDC base must be 0x4034_2000");
    if (bases.mrms != 0x4013_C000) @compileError("MRMS base must be 0x4013_C000");
    if (bases.maci != 0x4013_E000) @compileError("MACI base must be 0x4013_E000");
    if (bases.cpu_ctrl != 0x4000_F000) @compileError("CPU_CTRL base must be 0x4000_F000");
    if (bases.spi0 != 0x4035_C000) @compileError("SPI0 base must be 0x4035_C000");
    if (bases.spi1 != 0x4035_C100) @compileError("SPI1 base must be 0x4035_C100");
}

/// Clock tree matching `specs/pinmux.json`.
pub const clocks = struct {
    pub const main_osc_hz: u32 = 24_000_000;
    pub const sub_osc_hz: u32 = 32_768;
    pub const m85_core_hz: u32 = 1_000_000_000;
    pub const m33_core_hz: u32 = 250_000_000;
    pub const vbatt_rtc_backed: bool = true;
    pub const sdram_enabled: bool = false;
};

/// Canonical I2C bus assignments and 7-bit target addresses.
pub const i2c = struct {
    pub const scale_channel: u8 = 0; // RIIC0
    pub const scale_speed_hz: u32 = 400_000;
    pub const nau7802_addr7: u7 = 0x2A;

    pub const touch_channel: u8 = 1; // RIIC1
    pub const touch_speed_hz: u32 = 400_000;
    pub const gt911_addr7: u7 = 0x5D;
};

/// Named pin constants for every firmware-driven signal on `ra8-espresso-controller`.
pub const pins = struct {
    // M33 ADC_B analog inputs
    pub const pressure_adc_in: Pin = .{ .port = 0, .pin = 0 }; // P000 / AN000 (10k/15k divider)
    pub const vref_5v_div_adc: Pin = .{ .port = 0, .pin = 1 }; // P001 / AN001 (10k/10k divider)
    pub const board_ntc_adc: Pin = .{ .port = 0, .pin = 2 }; // P002 / AN002

    // M33 dry-contact rocker switches (active-low)
    pub const sw_brew_n: Pin = .{ .port = 0, .pin = 4 }; // P004
    pub const sw_steam_n: Pin = .{ .port = 0, .pin = 5 }; // P005
    pub const sw_power_n: Pin = .{ .port = 0, .pin = 6 }; // P006

    // M33 HV safety, actuators, ZCD, watchdog, BLDC
    pub const poeg_hv_fault_n: Pin = .{ .port = 1, .pin = 0 }; // P100 / GTETRGA
    pub const boiler_ssr_ctrl: Pin = .{ .port = 1, .pin = 1 }; // P101
    pub const pump_triac_ctrl: Pin = .{ .port = 1, .pin = 2 }; // P102
    pub const solenoid_triac_ctrl: Pin = .{ .port = 1, .pin = 3 }; // P103
    pub const safety_relay_en: Pin = .{ .port = 1, .pin = 4 }; // P104
    pub const ac_zerocross_irq: Pin = .{ .port = 1, .pin = 5 }; // P105 / IRQ0
    pub const wdt_heartbeat_out: Pin = .{ .port = 1, .pin = 6 }; // P106 -> TPS3823 WDI
    pub const hv_en_sense_in: Pin = .{ .port = 1, .pin = 7 }; // P107
    pub const tp_int_n: Pin = .{ .port = 1, .pin = 11 }; // P111 / IRQ19 (GT911)
    pub const bldc_pwm_out: Pin = .{ .port = 1, .pin = 12 }; // P112 / GTIOC3B
    pub const bldc_tach_in: Pin = .{ .port = 1, .pin = 13 }; // P113

    // Rotary encoder (CPU0)
    pub const enc_a: Pin = .{ .port = 3, .pin = 0 }; // P300
    pub const enc_b: Pin = .{ .port = 3, .pin = 1 }; // P301
    pub const enc_sw_n: Pin = .{ .port = 3, .pin = 2 }; // P302

    // USB-C DFU VBUS sense (dedicated, never muxed to I2C!)
    pub const usb_vbus: Pin = .{ .port = 4, .pin = 7 }; // P407

    // Wired NAU7802 24-bit scale ADC (RIIC0 on P409/P410 + DRDY on P411)
    pub const scale_i2c_sda: Pin = .{ .port = 4, .pin = 9 }; // P409 / SDA0_A
    pub const scale_i2c_scl: Pin = .{ .port = 4, .pin = 10 }; // P410 / SCL0_A
    pub const scale_drdy: Pin = .{ .port = 4, .pin = 11 }; // P411

    // GT911 capacitive touch (RIIC1) & backlight PWM
    pub const tp_i2c_sda: Pin = .{ .port = 5, .pin = 11 }; // P511 / SDA1_A
    pub const tp_i2c_scl: Pin = .{ .port = 5, .pin = 12 }; // P512 / SCL1_A
    pub const lcd_blen: Pin = .{ .port = 5, .pin = 14 }; // P514 / GTIOC13B
    pub const lcd_rst_n: Pin = .{ .port = 6, .pin = 6 }; // P606

    // ESP32-C6 Wi-Fi / BLE coprocessor interconnect (PORT6)
    pub const c6_spi_sck: Pin = .{ .port = 6, .pin = 1 }; // P601
    pub const c6_spi_miso: Pin = .{ .port = 6, .pin = 2 }; // P602
    pub const c6_spi_mosi: Pin = .{ .port = 6, .pin = 3 }; // P603
    pub const c6_spi_cs_n: Pin = .{ .port = 6, .pin = 4 }; // P604
    pub const c6_handshake: Pin = .{ .port = 6, .pin = 5 }; // P605
    pub const c6_data_ready: Pin = .{ .port = 6, .pin = 7 }; // P607
    pub const c6_reset_n: Pin = .{ .port = 6, .pin = 9 }; // P609
    pub const c6_boot_n: Pin = .{ .port = 6, .pin = 10 }; // P610

    // MAX31865 PT1000 RTD (SPI0 on PORT7)
    pub const rtd_spi_miso: Pin = .{ .port = 7, .pin = 0 }; // P700 / MISOA_C
    pub const rtd_spi_mosi: Pin = .{ .port = 7, .pin = 1 }; // P701 / MOSIA_C
    pub const rtd_spi_sck: Pin = .{ .port = 7, .pin = 2 }; // P702 / RSPCKA_C
    pub const rtd_spi_cs_n: Pin = .{ .port = 7, .pin = 3 }; // P703 / SSLA0_C
    pub const rtd_drdy_n: Pin = .{ .port = 7, .pin = 4 }; // P704
};

/// Complete 81-pin active pinout matching `ra8-hardware/ra8-espresso-controller/specs/pinmux.json`.
/// Port B is encoded as port `11` (`0x0B`).
pub const all_active_pins = [_]ActivePin{
    .{ .port = 0, .pin = 0, .signal = "PRESSURE_ADC_IN", .subsystem = "m33_sensors", .function = "AN000" },
    .{ .port = 0, .pin = 1, .signal = "VREF_5V_DIV_ADC", .subsystem = "m33_sensors", .function = "AN001" },
    .{ .port = 0, .pin = 2, .signal = "BOARD_NTC_ADC", .subsystem = "m33_sensors", .function = "AN002" },
    .{ .port = 0, .pin = 4, .signal = "SW_BREW_N", .subsystem = "m33_switches", .function = "GPIO" },
    .{ .port = 0, .pin = 5, .signal = "SW_STEAM_N", .subsystem = "m33_switches", .function = "GPIO" },
    .{ .port = 0, .pin = 6, .signal = "SW_POWER_N", .subsystem = "m33_switches", .function = "GPIO" },
    .{ .port = 1, .pin = 0, .signal = "POEG_HV_FAULT_N", .subsystem = "m33_safety_hv", .function = "GTETRGA" },
    .{ .port = 1, .pin = 1, .signal = "BOILER_SSR_CTRL", .subsystem = "m33_safety_hv", .function = "GPIO" },
    .{ .port = 1, .pin = 2, .signal = "PUMP_TRIAC_CTRL", .subsystem = "m33_safety_hv", .function = "GPIO" },
    .{ .port = 1, .pin = 3, .signal = "SOLENOID_TRIAC_CTRL", .subsystem = "m33_safety_hv", .function = "GPIO" },
    .{ .port = 1, .pin = 4, .signal = "SAFETY_RELAY_EN", .subsystem = "m33_safety_hv", .function = "GPIO" },
    .{ .port = 1, .pin = 5, .signal = "AC_ZEROCROSS_IRQ", .subsystem = "m33_safety_hv", .function = "IRQ0" },
    .{ .port = 1, .pin = 6, .signal = "WDT_HEARTBEAT_OUT", .subsystem = "m33_safety_hv", .function = "GPIO" },
    .{ .port = 1, .pin = 7, .signal = "HV_EN_SENSE_IN", .subsystem = "m33_safety_hv", .function = "GPIO" },
    .{ .port = 1, .pin = 11, .signal = "TP_INT_N", .subsystem = "display_touch", .function = "IRQ19" },
    .{ .port = 1, .pin = 12, .signal = "BLDC_PWM_OUT", .subsystem = "m33_safety_hv", .function = "GPIO" },
    .{ .port = 1, .pin = 13, .signal = "BLDC_TACH_IN", .subsystem = "m33_safety_hv", .function = "GPIO" },
    .{ .port = 2, .pin = 1, .signal = "MCU_MD_BOOT", .subsystem = "boot_mode", .function = "MD" },
    .{ .port = 2, .pin = 7, .signal = "LCD_G1", .subsystem = "display_glcdc", .function = "LCD_DATA9_B" },
    .{ .port = 2, .pin = 9, .signal = "SWO", .subsystem = "debug_swd", .function = "SWO" },
    .{ .port = 2, .pin = 10, .signal = "SWDIO", .subsystem = "debug_swd", .function = "SWDIO" },
    .{ .port = 2, .pin = 11, .signal = "SWCLK", .subsystem = "debug_swd", .function = "SWCLK" },
    .{ .port = 2, .pin = 12, .signal = "MAIN_EXTAL", .subsystem = "clocks", .function = "EXTAL" },
    .{ .port = 2, .pin = 13, .signal = "MAIN_XTAL", .subsystem = "clocks", .function = "XTAL" },
    .{ .port = 2, .pin = 14, .signal = "RTC_XCOUT", .subsystem = "clocks", .function = "XCOUT" },
    .{ .port = 2, .pin = 15, .signal = "RTC_XCIN", .subsystem = "clocks", .function = "XCIN" },
    .{ .port = 3, .pin = 0, .signal = "ENC_A", .subsystem = "ui_rotary", .function = "GPIO" },
    .{ .port = 3, .pin = 1, .signal = "ENC_B", .subsystem = "ui_rotary", .function = "GPIO" },
    .{ .port = 3, .pin = 2, .signal = "ENC_SW_N", .subsystem = "ui_rotary", .function = "GPIO" },
    .{ .port = 4, .pin = 7, .signal = "USB_VBUS", .subsystem = "usb_dfu", .function = "USB_VBUS" },
    .{ .port = 4, .pin = 9, .signal = "SCALE_I2C_SDA", .subsystem = "scale_expansion", .function = "SDA0_A*1" },
    .{ .port = 4, .pin = 10, .signal = "SCALE_I2C_SCL", .subsystem = "scale_expansion", .function = "SCL0_A*1" },
    .{ .port = 4, .pin = 11, .signal = "SCALE_DRDY", .subsystem = "scale_expansion", .function = "GPIO" },
    .{ .port = 5, .pin = 11, .signal = "TP_I2C_SDA", .subsystem = "display_touch", .function = "SDA1_A*1" },
    .{ .port = 5, .pin = 12, .signal = "TP_I2C_SCL", .subsystem = "display_touch", .function = "SCL1_A*1" },
    .{ .port = 5, .pin = 13, .signal = "LCD_TCON3", .subsystem = "display_glcdc", .function = "LCD_TCON3_B" },
    .{ .port = 5, .pin = 14, .signal = "LCD_BLEN", .subsystem = "display_glcdc", .function = "GTIOC13B" },
    .{ .port = 5, .pin = 15, .signal = "LCD_CLK", .subsystem = "display_glcdc", .function = "LCD_CLK_B" },
    .{ .port = 6, .pin = 1, .signal = "C6_SPI_SCK", .subsystem = "wifi_ble_c6", .function = "GPIO" },
    .{ .port = 6, .pin = 2, .signal = "C6_SPI_MISO", .subsystem = "wifi_ble_c6", .function = "MISO0_B" },
    .{ .port = 6, .pin = 3, .signal = "C6_SPI_MOSI", .subsystem = "wifi_ble_c6", .function = "MOSI0_B" },
    .{ .port = 6, .pin = 4, .signal = "C6_SPI_CS_N", .subsystem = "wifi_ble_c6", .function = "GPIO" },
    .{ .port = 6, .pin = 5, .signal = "C6_HANDSHAKE", .subsystem = "wifi_ble_c6", .function = "GPIO" },
    .{ .port = 6, .pin = 6, .signal = "LCD_RST_N", .subsystem = "display_glcdc", .function = "GPIO" },
    .{ .port = 6, .pin = 7, .signal = "C6_DATA_READY", .subsystem = "wifi_ble_c6", .function = "GPIO" },
    .{ .port = 6, .pin = 9, .signal = "C6_RESET_N", .subsystem = "wifi_ble_c6", .function = "GPIO" },
    .{ .port = 6, .pin = 10, .signal = "C6_BOOT_N", .subsystem = "wifi_ble_c6", .function = "GPIO" },
    .{ .port = 7, .pin = 0, .signal = "RTD_SPI_MISO", .subsystem = "m33_sensors", .function = "MISOA_C" },
    .{ .port = 7, .pin = 1, .signal = "RTD_SPI_MOSI", .subsystem = "m33_sensors", .function = "MOSIA_C" },
    .{ .port = 7, .pin = 2, .signal = "RTD_SPI_SCK", .subsystem = "m33_sensors", .function = "RSPCKA_C" },
    .{ .port = 7, .pin = 3, .signal = "RTD_SPI_CS_N", .subsystem = "m33_sensors", .function = "SSLA0_C" },
    .{ .port = 7, .pin = 4, .signal = "RTD_DRDY_N", .subsystem = "m33_sensors", .function = "GPIO" },
    .{ .port = 7, .pin = 7, .signal = "LCD_R2", .subsystem = "display_glcdc", .function = "LCD_DATA18_B" },
    .{ .port = 7, .pin = 10, .signal = "LCD_EXTCLK", .subsystem = "display_glcdc", .function = "LCD_EXTCLK_B" },
    .{ .port = 7, .pin = 11, .signal = "LCD_R3", .subsystem = "display_glcdc", .function = "LCD_DATA19_B" },
    .{ .port = 7, .pin = 12, .signal = "LCD_R4", .subsystem = "display_glcdc", .function = "LCD_DATA20_B" },
    .{ .port = 7, .pin = 13, .signal = "LCD_R5", .subsystem = "display_glcdc", .function = "LCD_DATA21_B" },
    .{ .port = 7, .pin = 14, .signal = "LCD_R6", .subsystem = "display_glcdc", .function = "LCD_DATA22_B" },
    .{ .port = 7, .pin = 15, .signal = "LCD_R7", .subsystem = "display_glcdc", .function = "LCD_DATA23_B" },
    .{ .port = 8, .pin = 5, .signal = "LCD_HSYNC", .subsystem = "display_glcdc", .function = "LCD_TCON1_B" },
    .{ .port = 8, .pin = 6, .signal = "LCD_VSYNC", .subsystem = "display_glcdc", .function = "LCD_TCON0_B" },
    .{ .port = 8, .pin = 7, .signal = "LCD_DE", .subsystem = "display_glcdc", .function = "LCD_TCON2_B" },
    .{ .port = 8, .pin = 14, .signal = "USB_DP", .subsystem = "usb_dfu", .function = "USB_DP" },
    .{ .port = 8, .pin = 15, .signal = "USB_DM", .subsystem = "usb_dfu", .function = "USB_DM" },
    .{ .port = 9, .pin = 2, .signal = "LCD_B3", .subsystem = "display_glcdc", .function = "LCD_DATA3_B" },
    .{ .port = 9, .pin = 3, .signal = "LCD_B2", .subsystem = "display_glcdc", .function = "LCD_DATA2_B" },
    .{ .port = 9, .pin = 4, .signal = "LCD_G0", .subsystem = "display_glcdc", .function = "LCD_DATA8_B" },
    .{ .port = 9, .pin = 10, .signal = "LCD_B4", .subsystem = "display_glcdc", .function = "LCD_DATA4_B" },
    .{ .port = 9, .pin = 11, .signal = "LCD_B5", .subsystem = "display_glcdc", .function = "LCD_DATA5_B" },
    .{ .port = 9, .pin = 12, .signal = "LCD_B6", .subsystem = "display_glcdc", .function = "LCD_DATA6_B" },
    .{ .port = 9, .pin = 13, .signal = "LCD_B7", .subsystem = "display_glcdc", .function = "LCD_DATA7_B" },
    .{ .port = 9, .pin = 14, .signal = "LCD_B0", .subsystem = "display_glcdc", .function = "LCD_DATA0_B" },
    .{ .port = 9, .pin = 15, .signal = "LCD_B1", .subsystem = "display_glcdc", .function = "LCD_DATA1_B" },
    .{ .port = 11, .pin = 0, .signal = "LCD_R1", .subsystem = "display_glcdc", .function = "LCD_DATA17_B" },
    .{ .port = 11, .pin = 1, .signal = "LCD_G5", .subsystem = "display_glcdc", .function = "LCD_DATA13_B" },
    .{ .port = 11, .pin = 2, .signal = "LCD_R0", .subsystem = "display_glcdc", .function = "LCD_DATA16_B" },
    .{ .port = 11, .pin = 3, .signal = "LCD_G7", .subsystem = "display_glcdc", .function = "LCD_DATA15_B" },
    .{ .port = 11, .pin = 4, .signal = "LCD_G6", .subsystem = "display_glcdc", .function = "LCD_DATA14_B" },
    .{ .port = 11, .pin = 5, .signal = "LCD_G4", .subsystem = "display_glcdc", .function = "LCD_DATA12_B" },
    .{ .port = 11, .pin = 6, .signal = "LCD_G3", .subsystem = "display_glcdc", .function = "LCD_DATA11_B" },
    .{ .port = 11, .pin = 7, .signal = "LCD_G2", .subsystem = "display_glcdc", .function = "LCD_DATA10_B" },
};

comptime {
    @setEvalBranchQuota(50_000);
    if (all_active_pins.len != 81) @compileError("expected 81 active pins matching specs/pinmux.json");
    for (all_active_pins, 0..) |a, i| {
        for (all_active_pins[i + 1 ..]) |b| {
            if (a.port == b.port and a.pin == b.pin) {
                @compileError("duplicate (port, pin) assignment in board pinmux");
            }
            if (std.mem.eql(u8, a.signal, b.signal)) {
                @compileError("duplicate signal name in board pinmux");
            }
        }
    }
}

pub fn findBySignal(signal: []const u8) ?ActivePin {
    for (all_active_pins) |entry| {
        if (std.mem.eql(u8, entry.signal, signal)) return entry;
    }
    return null;
}

pub fn findByPortPin(port: u8, pin: u4) ?ActivePin {
    for (all_active_pins) |entry| {
        if (entry.port == port and entry.pin == pin) return entry;
    }
    return null;
}

test "pinmux has zero pin conflicts, preserves P407 USB_VBUS, and pins RIIC0 scale to P409/P410/P411" {
    try std.testing.expectEqual(@as(usize, 81), all_active_pins.len);

    const p407 = findByPortPin(4, 7).?;
    try std.testing.expectEqualStrings("USB_VBUS", p407.signal);
    try std.testing.expect(findByPortPin(4, 8) == null); // P408 is NC

    const sda0 = findBySignal("SCALE_I2C_SDA").?;
    try std.testing.expectEqual(@as(u8, 4), sda0.port);
    try std.testing.expectEqual(@as(u4, 9), sda0.pin);

    const scl0 = findBySignal("SCALE_I2C_SCL").?;
    try std.testing.expectEqual(@as(u8, 4), scl0.port);
    try std.testing.expectEqual(@as(u4, 10), scl0.pin);

    const drdy = findBySignal("SCALE_DRDY").?;
    try std.testing.expectEqual(@as(u8, 4), drdy.port);
    try std.testing.expectEqual(@as(u4, 11), drdy.pin);

    try std.testing.expectEqual(@as(u7, 0x2A), i2c.nau7802_addr7);
    try std.testing.expectEqual(@as(u7, 0x5D), i2c.gt911_addr7);
    try std.testing.expectEqual(@as(u32, 0x4025_E000), bases.riic0);
    try std.testing.expectEqual(@as(u32, 0x4025_E100), bases.riic1);
    try std.testing.expectEqual(@as(u32, 0x4044_4000), bases.drw);
    try std.testing.expectEqual(@as(u32, 0x4013_C000), bases.mrms);
    try std.testing.expectEqual(@as(u32, 0x4013_E000), bases.maci);
    try std.testing.expectEqual(@as(u32, 0x4000_F000), bases.cpu_ctrl);
}
