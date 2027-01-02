//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! CPU0 (Cortex-M85) board peripheral adapters for `ra8-espresso-controller`,
//! built exclusively on `ra8_hal`, `ra8_mpu`, `ra8_target_model`, `fw_arch_armv8m`,
//! `fw_drv_ext`, and `fw_wdt_supervisor` with ZERO raw `@ptrFromInt`.

const builtin = @import("builtin");
const std = @import("std");
const board = @import("board");
const ui = @import("ui");
const ble = @import("ble");
const tm = @import("ra8_target_model");
const ra8_hal = @import("ra8_hal");
const ra8_mpu = @import("ra8_mpu");
const armv8m = @import("fw_arch_armv8m");
const fw_drv_ext = @import("fw_drv_ext");
const fw_wdt = @import("fw_wdt_supervisor");

pub const is_freestanding = builtin.target.os.tag == .freestanding;

pub const m85_systick_1ms_reload: u32 = 500_000 - 1;
pub const bl_pwm_period_counts: u32 = 10_000;

const ppb_scb_cpacr: usize = 0xE000_ED88;
const ppb_nvic_iser0: usize = 0xE000_E100;

const icu_event_glcdc_line_detect: u16 = 0x01FA;
const icu_event_irq19_touch: u16 = 0x0014;

pub inline fn dmb() void {
    if (is_freestanding) asm volatile ("dmb sy" ::: .{ .memory = true });
}

pub inline fn dsb() void {
    if (is_freestanding) asm volatile ("dsb sy" ::: .{ .memory = true });
}

pub inline fn isb() void {
    if (is_freestanding) asm volatile ("isb sy" ::: .{ .memory = true });
}

pub fn enableFpu() void {
    if (!is_freestanding) return;
    ra8_hal.mmio.MmioBus.hardware().rmw32(ppb_scb_cpacr, 0, 0x00F0_0000);
    dsb();
    isb();
}

pub fn setVtor(addr: u32) void {
    if (!is_freestanding) return;
    armv8m.scb.setVtor(addr);
    dsb();
    isb();
}

pub fn setMspLim(limit: u32) void {
    if (!is_freestanding) return;
    asm volatile ("msr msplim, %[lim]"
        :
        : [lim] "r" (limit),
        : .{ .memory = true });
    isb();
}

/// Configure ARMv8-M PMSAv8 MPU via `ra8_mpu` marking `SRAM_IPC` (`0x2218_0000`, 64 KiB)
/// as Non-Cacheable Normal Inner-Shareable memory with `PRIVDEFENA | ENABLE`.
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

/// Initialize PLL1 clocks via `ra8_hal.direct.cgc`, ungate CPU0 peripherals via `ra8_hal` MSTP,
/// and configure verified CPU0 pinmux (`P409/P410/P411` NAU7802 leaving `P407` for `USB_VBUS`,
/// `P511/P512/P111` GT911, `P300..P302` rotary, `P514` GPT13B backlight, `P606` LCD reset).
pub fn initClocksMstpAndPinmux() void {
    if (!is_freestanding) return;
    _ = ra8_hal.direct.cgc.ra8_cgc_init();

    _ = ra8_hal.abi.ra8_mstp_enable(tm.periph.ra8.spi.mstpFor(1).?.packedId());
    _ = ra8_hal.abi.ra8_mstp_enable(tm.periph.ra8.riic.mstpFor(0).?.packedId());
    _ = ra8_hal.abi.ra8_mstp_enable(tm.periph.ra8.riic.mstpFor(1).?.packedId());
    _ = ra8_hal.abi.ra8_mstp_enable(tm.periph.ra8.glcdc.mstpFor(0).?.packedId());
    _ = ra8_hal.abi.ra8_mstp_enable(tm.periph.ra8.drw.mstpFor(0).?.packedId());
    _ = ra8_hal.abi.ra8_mstp_enable(tm.periph.ra8.gpt.mstpFor(13).?.packedId());

    const p = board.pinmux.pins;

    // RIIC0 (NAU7802 wired scale): P409 SDA0_A, P410 SCL0_A, P411 SCALE_DRDY (P407 stays USB_VBUS!)
    _ = ra8_hal.pfs.setPeripheralEx(p.scale_i2c_sda.port, p.scale_i2c_sda.pin, 0x07, .{ .open_drain = true, .pull_up = true });
    _ = ra8_hal.pfs.setPeripheralEx(p.scale_i2c_scl.port, p.scale_i2c_scl.pin, 0x07, .{ .open_drain = true, .pull_up = true });
    _ = ra8_hal.gpio.inputInit(p.scale_drdy.encoded(), 1);

    // RIIC1 (GT911 capacitive touch): P511 SDA1_A, P512 SCL1_A, P111 TP_INT_N (IRQ19)
    _ = ra8_hal.pfs.setPeripheralEx(p.tp_i2c_sda.port, p.tp_i2c_sda.pin, 0x07, .{ .open_drain = true, .pull_up = true });
    _ = ra8_hal.pfs.setPeripheralEx(p.tp_i2c_scl.port, p.tp_i2c_scl.pin, 0x07, .{ .open_drain = true, .pull_up = true });
    _ = ra8_hal.gpio.inputInit(p.tp_int_n.encoded(), 1);
    _ = ra8_hal.gpio.mpcSetIrq(p.tp_int_n.port, p.tp_int_n.pin);

    // Rotary encoder: P300 ENC_A, P301 ENC_B, P302 ENC_SW_N
    _ = ra8_hal.gpio.inputInit(p.enc_a.encoded(), 1);
    _ = ra8_hal.gpio.inputInit(p.enc_b.encoded(), 1);
    _ = ra8_hal.gpio.inputInit(p.enc_sw_n.encoded(), 1);

    // Display reset (P606) & TPS61169 backlight PWM (P514 / GTIOC13B)
    _ = ra8_hal.gpio.outputInit(p.lcd_rst_n.encoded(), 1);
    {
        const port_bus = ra8_hal.mmio.MmioBus.hardware();
        const p6_base: usize = tm.periph.ra8.port.base + @as(usize, p.lcd_rst_n.port) * 0x20;
        port_bus.write32(p6_base, port_bus.read32(p6_base) | (@as(u32, 1) << p.lcd_rst_n.pin));
        _ = ra8_hal.gpio.write(p.lcd_rst_n.encoded(), 1);
    }
    _ = ra8_hal.pfs.setPeripheralEx(p.lcd_blen.port, p.lcd_blen.pin, 0x03, .{});

    // Route GLCDC VSYNC (slot 0) and GT911 touch IRQ19 (slot 1) on CPU0 ICU/NVIC.
    _ = ra8_hal.icu.routeEventToCpu0(icu_event_glcdc_line_detect);
    _ = ra8_hal.icu.routeEventToCpu0(icu_event_irq19_touch);
    const bus = ra8_hal.mmio.MmioBus.hardware();
    bus.write32(tm.bus.icu_ielsr0 + 0 * 4, icu_event_glcdc_line_detect);
    bus.write32(tm.bus.icu_ielsr0 + 1 * 4, icu_event_irq19_touch);
    bus.write32(ppb_nvic_iser0, (1 << 0) | (1 << 1));
}

/// Release CPU1 (Cortex-M33) via `ra8_hal.dual_core.release` (`CPU_CTRL` `0x4000_F000`).
pub fn releaseCpu1(entry: ?*anyopaque, sp: ?*anyopaque) u16 {
    if (!is_freestanding) return 0;
    return ra8_hal.dual_core.release(entry, sp);
}

pub fn initSysTick() void {
    if (!is_freestanding) return;
    _ = armv8m.systick.configure(m85_systick_1ms_reload, armv8m.systick.clock_source.cpu, true);
}

const wdt0_ops = fw_wdt.ra8_iwdt_adapter.WdtOps.bindHal(ra8_hal, .wdt0);

pub fn refreshWdt0() void {
    if (!is_freestanding) return;
    wdt0_ops.refreshFn(wdt0_ops.ctx);
}

/// Concrete `fw_drv_ext.I2cBus` adapter backed by `ra8_hal.i2c` (RIIC0 `0x4025_E000`, RIIC1 `0x4025_E100`).
pub const HalI2cBus = struct {
    channel: u8,
    initialized: bool = false,

    pub fn init(channel: u8, bus_hz: u32) HalI2cBus {
        var self = HalI2cBus{ .channel = channel };
        if (is_freestanding) {
            const cfg: ra8_hal.i2c.Cfg = .{
                .bus_hz = bus_hz,
                .pclkb_hz = 62_500_000,
            };
            self.initialized = (ra8_hal.i2c.init(channel, &cfg) == 0);
        }
        return self;
    }

    fn mapErr(rc: u16) fw_drv_ext.BusError!void {
        if (rc == 0) return;
        return switch (rc) {
            0x203 => error.Timeout,
            else => error.Nack,
        };
    }

    fn writeFn(ctx: *anyopaque, addr: u7, data: []const u8) fw_drv_ext.BusError!void {
        const self: *HalI2cBus = @ptrCast(@alignCast(ctx));
        if (!is_freestanding) return error.Nack;
        try mapErr(ra8_hal.i2c.write(self.channel, addr, data.ptr, @intCast(data.len), true));
    }

    fn readFn(ctx: *anyopaque, addr: u7, buf: []u8) fw_drv_ext.BusError!void {
        const self: *HalI2cBus = @ptrCast(@alignCast(ctx));
        if (!is_freestanding) return error.Nack;
        try mapErr(ra8_hal.i2c.read(self.channel, addr, buf.ptr, @intCast(buf.len)));
    }

    fn writeReadFn(ctx: *anyopaque, addr: u7, tx: []const u8, rx: []u8) fw_drv_ext.BusError!void {
        const self: *HalI2cBus = @ptrCast(@alignCast(ctx));
        if (!is_freestanding) return error.Nack;
        try mapErr(ra8_hal.i2c.transfer(self.channel, addr, tx.ptr, @intCast(tx.len), rx.ptr, @intCast(rx.len)));
    }

    const vtable: fw_drv_ext.I2cBus.VTable = .{
        .write = &writeFn,
        .read = &readFn,
        .writeRead = &writeReadFn,
    };

    pub fn bus(self: *HalI2cBus) fw_drv_ext.I2cBus {
        return .{ .ctx = @ptrCast(self), .vtable = &vtable };
    }
};

/// GLCDC 1024x600 CLUT8 panel + GPT13B backlight adapter backed by `ra8_hal.glcdc` & `ra8_hal.gpt`.
pub const GlcdcPanel = struct {
    backlight_pct: u8 = 0,
    vsync_count: u32 = 0,
    swaps_committed: u32 = 0,
    initialized: bool = false,

    pub fn init(self: *GlcdcPanel, timing: ui.framebuffer.GlcdcTiming, fb_addr: usize, clut: *const [256]u32) void {
        if (is_freestanding) {
            const rst = board.pinmux.pins.lcd_rst_n.encoded();
            _ = ra8_hal.gpio.write(rst, 0);
            var spin: u32 = 0;
            while (spin < 256) : (spin += 1) asm volatile ("nop");
            _ = ra8_hal.gpio.write(rst, 1);

            const cfg: ra8_hal.glcdc.Config = .{
                .framebuffer_addr = @truncate(fb_addr),
                .width_px = timing.h_active,
                .height_px = timing.v_active,
                .format = 4, // CLUT8
                .timing = .{
                    .h_active = timing.h_active,
                    .h_front = timing.h_front,
                    .h_back = timing.h_back,
                    .h_sync = timing.h_sync,
                    .v_active = timing.v_active,
                    .v_front = timing.v_front,
                    .v_back = timing.v_back,
                    .v_sync = timing.v_sync,
                },
            };
            _ = ra8_hal.glcdc.init(&cfg);
            _ = ra8_hal.glcdc.setClutDoubleBuffered(0, clut.ptr, 256, true);
            _ = ra8_hal.glcdc.start(true);

            var pwm_cfg = ra8_hal.gpt.sawCfg(ra8_hal.gpt.Mode.saw_pwm, bl_pwm_period_counts);
            pwm_cfg.auto_start = true;
            _ = ra8_hal.gpt.init(13, &pwm_cfg);
        }
        self.setBacklightPct(100);
        self.initialized = true;
    }

    pub fn swapFramebuffer(self: *GlcdcPanel, fb_addr: usize) void {
        if (is_freestanding) {
            _ = ra8_hal.glcdc.layer1Show(fb_addr);
        }
        self.swaps_committed +%= 1;
    }

    pub fn onVsyncIrq(self: *GlcdcPanel) void {
        if (is_freestanding) {
            _ = ra8_hal.glcdc.clearStatus(0x01);
        }
        self.vsync_count +%= 1;
    }

    pub fn setBacklightPct(self: *GlcdcPanel, raw_pct: u8) void {
        const pct: u8 = @min(raw_pct, 100);
        if (is_freestanding) {
            const duty: u32 = (@as(u32, pct) * bl_pwm_period_counts) / 100;
            _ = ra8_hal.gpt.setDuty(13, 1, duty);
        }
        self.backlight_pct = pct;
    }
};

/// DRW (Dave2D @ `0x4044_4000`) 2D accelerator backed by `ra8_hal.drw`, implementing `ui.glcdc_drw.DrwAccel`.
pub const DrwAccelAdapter = struct {
    surf: ?*ui.framebuffer.Surface(.clut8_double) = null,
    fill_ops: u32 = 0,
    total_pixels: u64 = 0,

    pub fn init(self: *DrwAccelAdapter, surf: *ui.framebuffer.Surface(.clut8_double)) void {
        self.surf = surf;
        self.fill_ops = 0;
        self.total_pixels = 0;
        if (is_freestanding) {
            const cfg: ra8_hal.drw.Config = .{
                .framebuffer_addr = @intFromPtr(&surf.storage.buffers[0]),
                .pitch_px = ui.framebuffer.width,
                .format = 0, // 8-bit / alpha
                .enable_caches = true,
                .enable_buffered_writes = true,
            };
            _ = ra8_hal.drw.init(&cfg);
        }
    }

    fn fillRectCb(ctx: *anyopaque, rect: ui.framebuffer.Rect, color: ui.framebuffer.ColorId) void {
        const self: *DrwAccelAdapter = @ptrCast(@alignCast(ctx));
        const clamped = rect.clampToScreen();
        if (clamped.isEmpty()) return;
        const surf = self.surf orelse return;
        if (is_freestanding) {
            const drw_rect: ra8_hal.drw.Rect = .{
                .x = @intCast(clamped.x),
                .y = @intCast(clamped.y),
                .width_px = clamped.w,
                .height_px = clamped.h,
                .color_argb8888 = @backingInt(color),
            };
            _ = ra8_hal.drw.fillRect(&drw_rect);
            _ = ra8_hal.drw.waitIdle(10_000);
        } else {
            const back_idx = surf.backIndex();
            var y: u16 = clamped.y;
            const y_end = clamped.y + clamped.h;
            while (y < y_end) : (y += 1) {
                const off = @as(usize, y) * @as(usize, ui.framebuffer.width) + @as(usize, clamped.x);
                @memset(surf.storage.buffers[back_idx][off..][0..clamped.w], @backingInt(color));
            }
        }
        self.fill_ops +%= 1;
        self.total_pixels += @as(u64, clamped.w) * @as(u64, clamped.h);
    }

    pub fn accel(self: *DrwAccelAdapter) ui.glcdc_drw.DrwAccel {
        return .{
            .ctx = @ptrCast(self),
            .fillRect = &fillRectCb,
        };
    }
};

/// GT911 capacitive touch adapter backed by `fw_drv_ext.Gt911` (`0x5D` on RIIC1 `P511/P512`).
pub const Gt911Adapter = struct {
    dev: ?fw_drv_ext.Gt911 = null,
    irq_pending: bool = false,
    pressed: bool = false,

    pub fn attach(self: *Gt911Adapter, i2c: fw_drv_ext.I2cBus) void {
        self.dev = fw_drv_ext.Gt911.init(i2c, .{
            .addr = board.pinmux.i2c.gt911_addr7,
            .transform = .{
                .width = ui.framebuffer.width,
                .height = ui.framebuffer.height,
            },
        }) catch null;
    }

    pub fn onIrq(self: *Gt911Adapter) void {
        const p: *volatile bool = &self.irq_pending;
        p.* = true;
    }

    pub fn poll(self: *Gt911Adapter, int_low: bool, now_ms: u32) ?ui.input.TouchEvent {
        const p: *volatile bool = &self.irq_pending;
        const should_poll = p.* or int_low or self.pressed;
        p.* = false;
        if (!should_poll) return null;
        if (self.dev) |*d| {
            const ev = (d.pollSingleTouch(now_ms) catch return null) orelse return null;
            self.pressed = (ev.kind != .release);
            return .{
                .kind = switch (ev.kind) {
                    .press => .press,
                    .move => .move,
                    .release => .release,
                },
                .x = ev.x,
                .y = ev.y,
                .timestamp_ms = ev.timestamp_ms,
            };
        }
        return null;
    }
};

/// NAU7802 wired scale adapter backed by `fw_drv_ext.Nau7802` (`0x2A` on RIIC0 `P409/P410/P411`).
pub const Nau7802Adapter = struct {
    dev: ?fw_drv_ext.Nau7802 = null,
    counts_per_gram: f32 = 1_000.0,
    tare_counts: i32 = 0,
    last_raw_counts: i32 = 0,
    last_weight_g: f32 = 0.0,
    flow_g_per_s: f32 = 0.0,
    last_sample_ms: u32 = 0,
    has_sample: bool = false,

    pub fn attach(self: *Nau7802Adapter, i2c: fw_drv_ext.I2cBus) bool {
        var d = fw_drv_ext.Nau7802.init(i2c, .{
            .addr = board.pinmux.i2c.nau7802_addr7,
            .counts_per_unit = self.counts_per_gram,
        });
        const ok = if (d.begin()) |_| true else |_| false;
        self.dev = d;
        return ok;
    }

    pub fn tare(self: *Nau7802Adapter) void {
        self.tare_counts = self.last_raw_counts;
        self.last_weight_g = 0.0;
        self.flow_g_per_s = 0.0;
        if (self.dev) |*d| d.tareTo(self.last_raw_counts);
    }

    pub fn ingestRawCounts(self: *Nau7802Adapter, raw: i32, now_ms: u32) ble.scale_adapter.ScaleReading {
        self.last_raw_counts = raw;
        const scale = if (self.counts_per_gram > 0.0) self.counts_per_gram else 1_000.0;
        const weight_g = @as(f32, @floatFromInt(raw - self.tare_counts)) / scale;
        if (self.has_sample) {
            const dt_ms = now_ms -% self.last_sample_ms;
            if (dt_ms > 0 and dt_ms < 5_000) {
                const inst_flow = (weight_g - self.last_weight_g) / (@as(f32, @floatFromInt(dt_ms)) / 1000.0);
                self.flow_g_per_s = 0.35 * inst_flow + 0.65 * self.flow_g_per_s;
            }
        }
        self.last_weight_g = weight_g;
        self.last_sample_ms = now_ms;
        self.has_sample = true;
        return .{
            .weight_g = weight_g,
            .flow_g_per_s = self.flow_g_per_s,
            .timestamp_ms = now_ms,
        };
    }

    pub fn poll(self: *Nau7802Adapter, drdy_high: bool, now_ms: u32) ?ble.scale_adapter.ScaleReading {
        if (!drdy_high) return null;
        if (self.dev) |*d| {
            const raw = d.readRaw() catch return null;
            return self.ingestRawCounts(raw, now_ms);
        }
        return null;
    }

    pub fn currentReading(self: *const Nau7802Adapter, now_ms: u32) ?ble.scale_adapter.ScaleReading {
        if (!self.has_sample) return null;
        if ((now_ms -% self.last_sample_ms) > 2_000) return null;
        return .{
            .weight_g = self.last_weight_g,
            .flow_g_per_s = self.flow_g_per_s,
            .timestamp_ms = self.last_sample_ms,
        };
    }
};

pub fn readRotaryPins() struct { a: bool, b: bool, pressed: bool } {
    if (!is_freestanding) return .{ .a = false, .b = false, .pressed = false };
    var p3: u16 = 0xFFFF;
    _ = ra8_hal.gpio.portRead(3, &p3);
    const p = board.pinmux.pins;
    return .{
        .a = (p3 & (@as(u16, 1) << p.enc_a.pin)) != 0,
        .b = (p3 & (@as(u16, 1) << p.enc_b.pin)) != 0,
        .pressed = (p3 & (@as(u16, 1) << p.enc_sw_n.pin)) == 0,
    };
}

pub fn readTouchIntLow() bool {
    if (!is_freestanding) return false;
    var lvl: u8 = 1;
    _ = ra8_hal.gpio.read(board.pinmux.pins.tp_int_n.encoded(), &lvl);
    return lvl == 0;
}

/// Read NAU7802 `SCALE_DRDY` on `P411` (NOT `P409`, which is `SCALE_I2C_SDA`!).
pub fn readScaleDrdyHigh() bool {
    if (!is_freestanding) return false;
    var lvl: u8 = 0;
    _ = ra8_hal.gpio.read(board.pinmux.pins.scale_drdy.encoded(), &lvl);
    return lvl != 0;
}
