//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap RA8D2 hardware abstraction layer for `ra8-espresso-controller` CPU1
//! (Cortex-M33 @ 250 MHz) and shared board bring-up helpers.
//!
//! Built exclusively on `ra8_hal`, `ra8_mpu`, `ra8_target_model`, `fw_arch_armv8m`,
//! `fw_wdt_supervisor`, and `fw_drv_ext` with ZERO raw `@ptrFromInt` or hand-coded
//! peripheral register tables.

const builtin = @import("builtin");
const std = @import("std");
const board = @import("board");
const tm = @import("ra8_target_model");
const ra8_hal = @import("ra8_hal");
const ra8_mpu = @import("ra8_mpu");
const armv8m = @import("fw_arch_armv8m");
const fw_drv_ext = @import("fw_drv_ext");
const fw_wdt = @import("fw_wdt_supervisor");
const ac = @import("ac_zero_cross.zig");
const rtc = @import("rtc_schedule.zig");
const switches = @import("switches.zig");

const is_freestanding = builtin.target.os.tag == .freestanding;

/// Canonical RA8D2 peripheral base addresses sourced from `ra8_target_model` (RA8FW-2707).
pub const Ra8d2Base = struct {
    pub const icu_common: usize = tm.bus.icu_common_base;
    pub const icu: usize = tm.bus.icu_base;
    pub const icu_ielsr: usize = tm.bus.icu_ielsr0;
    pub const sysc: usize = tm.sysc.base;
    pub const cpu_ctrl: usize = tm.periph.ra8.cpu_ctrl.base;
    pub const ipc: usize = tm.periph.ra8.ipc.base;
    pub const mrms_code: usize = tm.periph.ra8.mrms.base;
    pub const maci_code: usize = tm.periph.ra8.maci.base;
    pub const rtc_base: usize = tm.periph.ra8.rtc.base;
    pub const iwdt: usize = tm.periph.ra8.iwdt.base;
    pub const wdt0: usize = tm.periph.ra8.wdt.instanceBase(0).?;
    pub const wdt1: usize = tm.periph.ra8.wdt.instanceBase(1).?;
    pub const mstp: usize = tm.bus.mstp_base;
    pub const poeg0: usize = tm.periph.ra8.poeg.instanceBase(0).?;
    pub const agt0: usize = tm.periph.ra8.agt.instanceBase(0).?;
    pub const gpt: usize = tm.periph.ra8.gpt.base;
    pub const gpt3: usize = tm.periph.ra8.gpt.instanceBase(3).?;
    pub const adc_b: usize = tm.periph.ra8.adc.base;
    pub const glcdc: usize = tm.periph.ra8.glcdc.base;
    pub const drw: usize = tm.periph.ra8.drw.base;
    pub const spi0: usize = tm.periph.ra8.spi.instanceBase(0).?;
    pub const spi1: usize = tm.periph.ra8.spi.instanceBase(1).?;
    pub const riic0: usize = tm.periph.ra8.riic.instanceBase(0).?;
    pub const riic1: usize = tm.periph.ra8.riic.instanceBase(1).?;
    pub const shared_sram: usize = board.linker_contract.ipc_mailbox_base;
    pub const mram_nvs_slot_a: usize = board.linker_contract.mram_nvs.base;
    pub const mram_nvs_slot_b: usize = board.linker_contract.mram_nvs.base + 0x2000;
};

/// Canonical pin bit indices sourced from `board.pinmux.pins`.
pub const PinBits = struct {
    pub const p0_pressure_adc: u4 = board.pinmux.pins.pressure_adc_in.pin;
    pub const p0_vref_5v_div: u4 = board.pinmux.pins.vref_5v_div_adc.pin;
    pub const p0_board_ntc: u4 = board.pinmux.pins.board_ntc_adc.pin;
    pub const p0_sw_brew_n: u4 = board.pinmux.pins.sw_brew_n.pin;
    pub const p0_sw_steam_n: u4 = board.pinmux.pins.sw_steam_n.pin;
    pub const p0_sw_power_n: u4 = board.pinmux.pins.sw_power_n.pin;

    pub const p1_poeg_hv_fault_n: u4 = board.pinmux.pins.poeg_hv_fault_n.pin;
    pub const p1_boiler_ssr_ctrl: u4 = board.pinmux.pins.boiler_ssr_ctrl.pin;
    pub const p1_pump_triac_ctrl: u4 = board.pinmux.pins.pump_triac_ctrl.pin;
    pub const p1_solenoid_triac_ctrl: u4 = board.pinmux.pins.solenoid_triac_ctrl.pin;
    pub const p1_safety_relay_en: u4 = board.pinmux.pins.safety_relay_en.pin;
    pub const p1_ac_zerocross_irq: u4 = board.pinmux.pins.ac_zerocross_irq.pin;
    pub const p1_wdt_heartbeat_out: u4 = board.pinmux.pins.wdt_heartbeat_out.pin;
    pub const p1_hv_en_sense_in: u4 = board.pinmux.pins.hv_en_sense_in.pin;
    pub const p1_tp_int_n: u4 = board.pinmux.pins.tp_int_n.pin;
    pub const p1_bldc_pwm_out: u4 = board.pinmux.pins.bldc_pwm_out.pin;
    pub const p1_bldc_tach_in: u4 = board.pinmux.pins.bldc_tach_in.pin;

    pub const p4_scale_i2c_sda: u4 = board.pinmux.pins.scale_i2c_sda.pin;
    pub const p4_scale_i2c_scl: u4 = board.pinmux.pins.scale_i2c_scl.pin;
    pub const p4_scale_drdy: u4 = board.pinmux.pins.scale_drdy.pin;

    pub const p7_rtd_spi_cipo: u4 = board.pinmux.pins.rtd_spi_miso.pin;
    pub const p7_rtd_spi_copi: u4 = board.pinmux.pins.rtd_spi_mosi.pin;
    pub const p7_rtd_spi_sck: u4 = board.pinmux.pins.rtd_spi_sck.pin;
    pub const p7_rtd_spi_cs_n: u4 = board.pinmux.pins.rtd_spi_cs_n.pin;
    pub const p7_rtd_drdy_n: u4 = board.pinmux.pins.rtd_drdy_n.pin;
};

pub const port1_actuator_mask: u16 =
    (@as(u16, 1) << PinBits.p1_boiler_ssr_ctrl) |
    (@as(u16, 1) << PinBits.p1_pump_triac_ctrl) |
    (@as(u16, 1) << PinBits.p1_solenoid_triac_ctrl) |
    (@as(u16, 1) << PinBits.p1_safety_relay_en);

/// POEG0 status & control masks (exported for E2E/SIL emulator harnesses).
pub const poeg_pidf_mask: u32 = 1 << 0;
pub const poeg_iocf_mask: u32 = 1 << 1;
pub const poeg_ostpf_mask: u32 = 1 << 2;
pub const poeg_w0c_preserve_mask: u32 = poeg_pidf_mask | poeg_iocf_mask | poeg_ostpf_mask;
pub const poeg_ssf_mask: u32 = 1 << 3;
pub const poeg_pide_mask: u32 = 1 << 4;
pub const poeg_st_mask: u32 = 1 << 16;
pub const poeg_inv_mask: u32 = 1 << 28;

/// RTC alarm enable bit (HUM Ch 26.2.10-12).
pub const rtc_alarm_enb: u8 = 1 << 7;

/// SysTick 1 ms reload constants.
pub const m33_systick_1ms_reload: u32 = 250_000 - 1;
pub const m85_systick_1ms_reload: u32 = 500_000 - 1;

/// ICU event link numbers (RA8D2 HUM Table 14.4).
pub const IcuEvent = struct {
    pub const irq0_zcd: u16 = 0x0001;
    pub const irq1_tach: u16 = 0x0002;
    pub const poeg0_event: u16 = 0x00C0;
};

const ppb_scb_cpacr: usize = 0xE000_ED88;
const ppb_nvic_iser0: usize = 0xE000_E100;
const ppb_nvic_icpr0: usize = 0xE000_E280;

/// Raw MAX31865 burst read result.
pub const Max31865Raw = struct {
    rtd_msb: u8 = 0xFF,
    rtd_lsb: u8 = 0xFF,
    fault_reg: u8 = 0xFF,
    spi_ok: bool = true,
};

/// Dependency-injected hardware operations table consumed by `EspressoM33Controller`.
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

pub inline fn irqDisable() u32 {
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

pub inline fn irqRestore(primask: u32) void {
    if (is_freestanding) {
        asm volatile ("msr primask, %[pm]"
            :
            : [pm] "r" (primask),
            : .{ .memory = true });
    }
}

pub fn enableFpu() void {
    if (is_freestanding) {
        const bus = ra8_hal.mmio.MmioBus.hardware();
        bus.rmw32(ppb_scb_cpacr, 0, 0x00F0_0000);
        dsb();
        isb();
    }
}

pub fn setVtor(vector_table_addr: u32) void {
    if (is_freestanding) {
        armv8m.scb.setVtor(vector_table_addr);
        dsb();
        isb();
    }
}

pub fn setMspLim(stack_limit_addr: u32) void {
    if (is_freestanding) {
        asm volatile ("msr msplim, %[lim]"
            :
            : [lim] "r" (stack_limit_addr),
            : .{ .memory = true });
        isb();
    }
}

/// Configure ARMv8-M PMSAv8 MPU via `ra8_mpu` so `SRAM_IPC` (`0x2218_0000`, 64 KiB)
/// is Non-Cacheable Normal Inner-Shareable memory with `PRIVDEFENA | ENABLE`.
pub fn configureMpuIpcNonCacheable() void {
    if (!is_freestanding) return;
    const regions = [_]ra8_mpu.Region{.{
        .base = board.linker_contract.ipc_mailbox_base,
        .size = board.linker_contract.sram_ipc_mailbox.size,
        .priv = 2,
        .unpriv = 2,
        .executable = false,
        .shareable = 3,
        .attr_idx = 0,
    }};
    const cfg: ra8_mpu.Config = .{
        .regions = &regions,
        .region_count = regions.len,
        .mair0 = 0x0000_0044,
        .mair1 = 0,
        .privdefena = true,
        .hfnmiena = false,
    };
    _ = ra8_mpu.configure(&cfg);
    _ = ra8_mpu.enable();
}

pub fn sysTickInit(reload: u32) void {
    if (is_freestanding) {
        _ = armv8m.systick.configure(reload, armv8m.systick.clock_source.cpu, true);
    }
}

pub fn readMonotonicUs(uptime_ms_ptr: *const volatile u32, reload: u32) u32 {
    const ms = uptime_ms_ptr.*;
    if (!is_freestanding or reload == 0) {
        return ms *% 1000;
    }
    const cvr = armv8m.systick.currentValue();
    const elapsed_ticks = if (cvr <= reload) (reload - cvr) else 0;
    const sub_us: u32 = @intCast((@as(u64, elapsed_ticks) * 1000) / (@as(u64, reload) + 1));
    return (ms *% 1000) +% @min(sub_us, 999);
}

/// Initialize RA8D2 clocks (24 MHz Main XTAL -> PLL1) via `ra8_hal.direct.cgc`.
pub fn initClocks() void {
    if (is_freestanding) {
        _ = ra8_hal.direct.cgc.ra8_cgc_init();
    }
}

/// Release CPU1 (Cortex-M33) via real `CPU_CTRL` (`0x4000_F000`) through `ra8_hal.dual_core`.
pub fn releaseCpu1(entry: ?*anyopaque, sp: ?*anyopaque) u16 {
    if (!is_freestanding) return 0;
    return ra8_hal.dual_core.release(entry, sp);
}

/// Un-gate CPU1 safety peripherals via `ra8_hal.abi.ra8_mstp_enable` + `ra8_target_model`.
pub fn ungateCpu1Peripherals() void {
    if (!is_freestanding) return;
    _ = ra8_hal.abi.ra8_mstp_enable(tm.periph.ra8.spi.mstpFor(0).?.packedId());
    _ = ra8_hal.abi.ra8_mstp_enable(tm.periph.ra8.adc.mstpFor(0).?.packedId());
    _ = ra8_hal.abi.ra8_mstp_enable(tm.periph.ra8.poeg.mstpFor(0).?.packedId());
    _ = ra8_hal.abi.ra8_mstp_enable(tm.periph.ra8.agt.mstpFor(0).?.packedId());
    _ = ra8_hal.abi.ra8_mstp_enable(tm.periph.ra8.gpt.mstpFor(0).?.packedId());
    _ = ra8_hal.abi.ra8_mstp_enable(tm.periph.ra8.gpt.mstpFor(3).?.packedId());
}

/// Configure all CPU1 safety, sensor, actuator, and SPI0 pins via `ra8_hal.gpio` / `ra8_hal.pfs`.
fn initOutputPin(pin: board.pinmux.Pin, init_high: bool) void {
    _ = ra8_hal.gpio.outputInit(pin.encoded(), if (init_high) 1 else 0);
    // Mirror output direction into PORTn.PCNTR1.PDR so PORTn.PCNTR3 writes drive pins on both silicon and ra8-emulator.
    const bus = ra8_hal.mmio.MmioBus.hardware();
    const port_base: usize = tm.periph.ra8.port.base + @as(usize, pin.port) * 0x20;
    const bit: u32 = @as(u32, 1) << pin.pin;
    bus.write32(port_base, bus.read32(port_base) | bit);
    _ = ra8_hal.gpio.write(pin.encoded(), if (init_high) 1 else 0);
}

pub fn initCpu1Pinmux() void {
    if (!is_freestanding) return;
    const p = board.pinmux.pins;

    _ = ra8_hal.pfs.setAnalog(p.pressure_adc_in.port, p.pressure_adc_in.pin);
    _ = ra8_hal.pfs.setAnalog(p.vref_5v_div_adc.port, p.vref_5v_div_adc.pin);
    _ = ra8_hal.pfs.setAnalog(p.board_ntc_adc.port, p.board_ntc_adc.pin);
    _ = ra8_hal.gpio.inputInit(p.sw_brew_n.encoded(), 1);
    _ = ra8_hal.gpio.inputInit(p.sw_steam_n.encoded(), 1);
    _ = ra8_hal.gpio.inputInit(p.sw_power_n.encoded(), 1);

    _ = ra8_hal.pfs.setPeripheralEx(p.poeg_hv_fault_n.port, p.poeg_hv_fault_n.pin, 0x03, .{ .pull_up = true });
    initOutputPin(p.boiler_ssr_ctrl, false);
    initOutputPin(p.pump_triac_ctrl, false);
    initOutputPin(p.solenoid_triac_ctrl, false);
    initOutputPin(p.safety_relay_en, false);
    _ = ra8_hal.gpio.inputInit(p.ac_zerocross_irq.encoded(), 1);
    _ = ra8_hal.gpio.mpcSetIrq(p.ac_zerocross_irq.port, p.ac_zerocross_irq.pin);
    initOutputPin(p.wdt_heartbeat_out, false);
    _ = ra8_hal.gpio.inputInit(p.hv_en_sense_in.encoded(), 0);
    _ = ra8_hal.pfs.setPeripheralEx(p.bldc_pwm_out.port, p.bldc_pwm_out.pin, 0x03, .{});
    _ = ra8_hal.gpio.inputInit(p.bldc_tach_in.encoded(), 1);
    _ = ra8_hal.gpio.mpcSetIrq(p.bldc_tach_in.port, p.bldc_tach_in.pin);

    _ = ra8_hal.pfs.setPeripheralEx(p.rtd_spi_miso.port, p.rtd_spi_miso.pin, 0x06, .{});
    _ = ra8_hal.pfs.setPeripheralEx(p.rtd_spi_mosi.port, p.rtd_spi_mosi.pin, 0x06, .{});
    _ = ra8_hal.pfs.setPeripheralEx(p.rtd_spi_sck.port, p.rtd_spi_sck.pin, 0x06, .{});
    initOutputPin(p.rtd_spi_cs_n, true);
    _ = ra8_hal.gpio.inputInit(p.rtd_drdy_n.encoded(), 1);
}

pub fn configureIrqPin(irq_channel: u8, sense: u8, filter_enable: bool) void {
    if (!is_freestanding) return;
    const cfg: ra8_hal.icu.Cfg = .{
        .sense = sense,
        .filter_div = 0,
        .filter_en = filter_enable,
    };
    _ = ra8_hal.icu.configureIrqPin(irq_channel, &cfg);
}

pub fn routeEventToCpu1(slot: u5, event_num: u16) void {
    if (!is_freestanding) return;
    _ = ra8_hal.icu.routeEventToCpu1(event_num);
    const bus = ra8_hal.mmio.MmioBus.hardware();
    bus.write32(tm.bus.icu_ielsr0 + @as(usize, slot) * 4, @as(u32, event_num) & 0x01FF);
    bus.write32(ppb_nvic_icpr0, @as(u32, 1) << slot);
    bus.write32(ppb_nvic_iser0, @as(u32, 1) << slot);
}

pub fn clearIcuIrFlag(slot: u5) void {
    if (!is_freestanding) return;
    const bus = ra8_hal.mmio.MmioBus.hardware();
    bus.rmw32(tm.bus.icu_ielsr0 + @as(usize, slot) * 4, 1 << 16, 0);
}

const iwdt_ops = fw_wdt.ra8_iwdt_adapter.WdtOps.bindHal(ra8_hal, .iwdt);
const wdt1_ops = fw_wdt.ra8_iwdt_adapter.WdtOps.bindHal(ra8_hal, .wdt1);

pub fn watchdogsInit() void {
    if (!is_freestanding) return;
    if (iwdt_ops.initFn) |init_fn| _ = init_fn(iwdt_ops.ctx);
    const wdt1_cfg: ra8_hal.wdt.Cfg = .{
        .timeout = 3,
        .clock_div = 0x8,
        .window_start = 3,
        .window_end = 3,
        .on_expiry = 1,
        .stop_in_sleep = 1,
    };
    _ = ra8_hal.direct.wdt_ctrl.ra8_wdt_init_for(1, &wdt1_cfg);
    watchdogsRefresh();
}

pub fn watchdogsRefresh() void {
    if (!is_freestanding) return;
    iwdt_ops.refreshFn(iwdt_ops.ctx);
    wdt1_ops.refreshFn(wdt1_ops.ctx);
}

pub fn poeg0Init(invert_active_low: bool) void {
    if (!is_freestanding) return;
    const cfg = ra8_hal.direct.poeg.ExtCfg{
        .enable_pin = true,
        .enable_ioc = false,
        .enable_osc_stop = false,
        .invert_input = invert_active_low,
        .noise_filter_enable = true,
        .noise_filter_clk = 1,
    };
    _ = ra8_hal.direct.poeg.ra8_poeg_init_ext(0, &cfg);
}

pub fn poeg0SetShutoff(shutoff: bool) void {
    if (!is_freestanding) return;
    if (shutoff) {
        _ = ra8_hal.direct.poeg.ra8_poeg_trigger_stop(0);
    } else {
        _ = ra8_hal.direct.poeg.ra8_poeg_clear_status(0, poeg_ssf_mask);
    }
}

pub fn gpt0InitPoegLinked() void {
    if (!is_freestanding) return;
    var cfg = ra8_hal.gpt.sawCfg(ra8_hal.gpt.Mode.saw_pwm, 1000);
    cfg.duty_a = 500;
    cfg.auto_start = true;
    _ = ra8_hal.gpt.init(0, &cfg);
    _ = ra8_hal.gpt.poegBind(0, 0, 1 << 0);
}

var g_bldc_period: u32 = 10_000;

pub fn gpt3InitBldcPwm(period_counts: u32) void {
    if (!is_freestanding) return;
    g_bldc_period = @max(period_counts, 100);
    var cfg = ra8_hal.gpt.sawCfg(ra8_hal.gpt.Mode.saw_pwm, g_bldc_period);
    cfg.duty_b = 0;
    cfg.auto_start = true;
    _ = ra8_hal.gpt.init(3, &cfg);
    _ = ra8_hal.gpt.poegBind(3, 0, 1 << 0);
}

pub fn gpt3SetBldcDuty(duty_permille: u16) void {
    if (!is_freestanding) return;
    const clamped: u32 = @min(duty_permille, ac.max_duty_permille);
    const compare: u32 = @intCast((@as(u64, g_bldc_period) * clamped) / ac.max_duty_permille);
    _ = ra8_hal.gpt.setDuty(3, 1, compare);
}

pub fn portReadSwitches() switches.RawSwitchLevels {
    if (!is_freestanding) return .{ .power = false, .brew = false, .steam = false };
    var p0: u16 = 0xFFFF;
    _ = ra8_hal.gpio.portRead(0, &p0);
    return .{
        .brew = (p0 & (@as(u16, 1) << PinBits.p0_sw_brew_n)) == 0,
        .steam = (p0 & (@as(u16, 1) << PinBits.p0_sw_steam_n)) == 0,
        .power = (p0 & (@as(u16, 1) << PinBits.p0_sw_power_n)) == 0,
    };
}

pub fn portApplyActuators(out: ac.ActuatorOutputs) void {
    if (!is_freestanding) return;
    var set_mask: u16 = 0;
    if (out.boiler_ssr_on) set_mask |= (@as(u16, 1) << PinBits.p1_boiler_ssr_ctrl);
    if (out.ulka_triac_on) set_mask |= (@as(u16, 1) << PinBits.p1_pump_triac_ctrl);
    if (out.solenoid_open) set_mask |= (@as(u16, 1) << PinBits.p1_solenoid_triac_ctrl);
    if (out.safety_relay_closed) set_mask |= (@as(u16, 1) << PinBits.p1_safety_relay_en);
    const clr_mask: u16 = port1_actuator_mask & ~set_mask;
    _ = ra8_hal.gpio.portWriteMasked(1, set_mask, clr_mask);
}

pub fn portClearAllActuators() void {
    if (!is_freestanding) return;
    _ = ra8_hal.gpio.portWriteMasked(1, 0, port1_actuator_mask);
}

pub fn portToggleWdi() void {
    if (!is_freestanding) return;
    _ = ra8_hal.gpio.toggle(board.pinmux.pins.wdt_heartbeat_out.encoded());
}

pub fn portReadHvEnSense() bool {
    if (!is_freestanding) return false;
    var lvl: u8 = 0;
    _ = ra8_hal.gpio.read(board.pinmux.pins.hv_en_sense_in.encoded(), &lvl);
    return lvl != 0;
}

pub fn adcBInit() void {
    if (!is_freestanding) return;
    _ = ra8_hal.adc.init();
}

pub fn adcBReadChannel(ch: u8) u16 {
    if (!is_freestanding) return 0;
    var raw: u16 = 0;
    _ = ra8_hal.adc.readChannel(ch, &raw);
    return raw;
}

const Spi0BusCtx = struct {
    fn transfer(_: *anyopaque, tx: []const u8, rx: []u8) fw_drv_ext.BusError!void {
        if (!is_freestanding) {
            @memset(rx, 0xFF);
            return error.IoError;
        }
        const cs = board.pinmux.pins.rtd_spi_cs_n.encoded();
        _ = ra8_hal.gpio.write(cs, 0);
        defer _ = ra8_hal.gpio.write(cs, 1);
        const rc = ra8_hal.spi.writeRead(0, tx.ptr, rx.ptr, @intCast(tx.len), 7); // SPB = 7 (8-bit frame)
        if (rc != 0) return error.IoError;
    }

    const vtable: fw_drv_ext.SpiBus.VTable = .{
        .transfer = &transfer,
    };
};

var g_spi0_ctx: u8 = 0;

fn spi0ExtBus() fw_drv_ext.SpiBus {
    return .{
        .ctx = @ptrCast(&g_spi0_ctx),
        .vtable = &Spi0BusCtx.vtable,
    };
}

var g_max31865: ?fw_drv_ext.Max31865 = null;

pub fn spi0InitMax31865() u8 {
    if (!is_freestanding) return 0;
    const cfg: ra8_hal.spi.Cfg = .{
        .baud_hz = 2_000_000,
        .pclka_hz = 125_000_000,
        .mode = 3,
        .lsb_first = false,
        .loopback = false,
    };
    _ = ra8_hal.spi.init(0, &cfg);
    var rtd_cfg = fw_drv_ext.Max31865Config.pt1000(@floatCast(board.gaggia_e24.profile.rtd_r_ref_ohm));
    rtd_cfg.filter_50hz = false;
    if (fw_drv_ext.Max31865.init(spi0ExtBus(), rtd_cfg)) |dev| {
        g_max31865 = dev;
        g_max31865.?.configure() catch {};
        var tx = [2]u8{ fw_drv_ext.max31865.Reg.config_rd, 0x00 };
        var rx = [2]u8{ 0, 0 };
        spi0ExtBus().transfer(&tx, &rx) catch return 0;
        return rx[1];
    } else |_| return 0;
}

pub fn spi0ReadMax31865() Max31865Raw {
    if (!is_freestanding) {
        return .{ .rtd_msb = 0xFF, .rtd_lsb = 0xFE, .fault_reg = 0x80, .spi_ok = false };
    }
    if (g_max31865) |*dev| {
        if (dev.readRaw()) |raw| {
            return .{
                .rtd_msb = raw.rtd_msb,
                .rtd_lsb = raw.rtd_lsb,
                .fault_reg = raw.fault_reg,
                .spi_ok = true,
            };
        } else |_| {}
    }
    return .{ .rtd_msb = 0xFF, .rtd_lsb = 0xFF, .fault_reg = 0xFF, .spi_ok = false };
}

pub fn rtcInit() void {
    if (!is_freestanding) return;
    _ = ra8_hal.abi.ra8_rtc_init();
}

const HalRtcDatetime = extern struct {
    year: u16 = 2026,
    month: u8 = 1,
    day: u8 = 1,
    weekday: u8 = 0,
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,
};

pub fn rtcReadDatetime() rtc.RtcDatetime {
    if (!is_freestanding) return .{};
    var dt: HalRtcDatetime = std.mem.zeroes(HalRtcDatetime);
    if (ra8_hal.abi.ra8_rtc_get(&dt) != 0) return .{};
    return .{
        .year = dt.year,
        .month = dt.month,
        .day = dt.day,
        .weekday = dt.weekday,
        .hour = dt.hour,
        .minute = dt.minute,
        .second = dt.second,
    };
}

pub fn rtcWriteDatetime(dt: rtc.RtcDatetime) void {
    if (!is_freestanding) return;
    const hal_dt: HalRtcDatetime = .{
        .year = dt.year,
        .month = dt.month,
        .day = dt.day,
        .weekday = dt.weekday,
        .hour = dt.hour,
        .minute = dt.minute,
        .second = dt.second,
    };
    _ = ra8_hal.abi.ra8_rtc_set(&hal_dt);
}

pub fn rtcProgramAlarm(alarm: rtc.NextAlarm) void {
    if (!is_freestanding) return;
    const hal_dt: HalRtcDatetime = .{
        .year = 2026,
        .month = 1,
        .day = 1,
        .weekday = alarm.weekday,
        .hour = alarm.hour,
        .minute = alarm.minute,
        .second = alarm.second,
    };
    _ = ra8_hal.abi.ra8_rtc_set_alarm(&hal_dt);
}

/// Select the newest valid ping-pong MRAM NVS schedule record (power-loss tolerant).
pub fn mramNvsLoadSchedule(
    slot_a: *const rtc.MramScheduleRecord,
    slot_b: *const rtc.MramScheduleRecord,
) rtc.MramScheduleRecord {
    const a = slot_a.*;
    const b = slot_b.*;
    const a_ok = a.isValid();
    const b_ok = b.isValid();
    if (a_ok and b_ok) {
        return if (b.seq > a.seq) b else a;
    }
    if (a_ok) return a;
    if (b_ok) return b;
    return .{};
}

/// Program one MRAM NVS ping-pong schedule record into the inactive slot via `ra8_hal.flash`.
pub fn mramNvsCommitSchedule(
    slot_a: *const rtc.MramScheduleRecord,
    slot_b: *const rtc.MramScheduleRecord,
    rec: rtc.MramScheduleRecord,
) bool {
    var next = rec;
    const a_ok = slot_a.isValid();
    const b_ok = slot_b.isValid();
    const use_b = if (a_ok and b_ok)
        slot_a.seq >= slot_b.seq
    else
        a_ok;

    next.seq = @max(
        if (a_ok) slot_a.seq else 0,
        if (b_ok) slot_b.seq else 0,
    ) +% 1;
    next.seal();

    if (!is_freestanding) return true;

    const target_addr: u32 = if (use_b)
        @intCast(Ra8d2Base.mram_nvs_slot_b)
    else
        @intCast(Ra8d2Base.mram_nvs_slot_a);
    const raw_bytes = std.mem.asBytes(&next);
    var aligned_buf: [((@sizeOf(rtc.MramScheduleRecord) + 31) / 32) * 32]u8 align(4) = @splat(0xFF);
    @memcpy(aligned_buf[0..raw_bytes.len], raw_bytes);

    _ = ra8_hal.flash.open(null);
    const rc = ra8_hal.flash.writeBlock(target_addr, &aligned_buf, aligned_buf.len, 0);
    return rc == 0;
}

test "ra8d2_hw sources canonical silicon bases from ra8_target_model and selects newest ping-pong MRAM NVS slot" {
    try std.testing.expectEqual(@as(usize, 0x4000_F000), Ra8d2Base.cpu_ctrl);
    try std.testing.expectEqual(@as(usize, 0x4025_E000), Ra8d2Base.riic0);
    try std.testing.expectEqual(@as(usize, 0x4025_E100), Ra8d2Base.riic1);
    try std.testing.expectEqual(@as(usize, 0x4044_4000), Ra8d2Base.drw);
    try std.testing.expectEqual(@as(usize, 0x4034_2000), Ra8d2Base.glcdc);
    try std.testing.expectEqual(@as(usize, 0x4013_C000), Ra8d2Base.mrms_code);
    try std.testing.expectEqual(@as(usize, 0x4013_E000), Ra8d2Base.maci_code);
    try std.testing.expectEqual(@as(u4, 9), PinBits.p4_scale_i2c_sda);
    try std.testing.expectEqual(@as(u4, 10), PinBits.p4_scale_i2c_scl);
    try std.testing.expectEqual(@as(u4, 11), PinBits.p4_scale_drdy);

    var a = rtc.MramScheduleRecord{};
    a.seq = 4;
    a.seal();
    var b = rtc.MramScheduleRecord{};
    b.seq = 7;
    b.seal();
    const picked = mramNvsLoadSchedule(&a, &b);
    try std.testing.expectEqual(@as(u32, 7), picked.seq);
}
