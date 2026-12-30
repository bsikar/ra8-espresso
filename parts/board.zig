//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Custom `espresso` (`ra8-espresso-controller`) board definition (`ra8.board.CustomPart`)
//! layering the virtual Gaggia Classic E24 (`SIN035R`) hardware plant onto
//! Renesas `ra8d2` (Cortex-M85 CPU0 + Cortex-M33 CPU1, ZERO external SDRAM):
//!   - `SPI0` (`0x4035_C000`): `MAX31865` PT1000 Class A RTD IC (POR CONFIG = 0x00)
//!   - `ADC_B` (`0x4033_8000`): ratiometric pressure (`AN000`), 5V/2 ref (`AN001`), NTC (`AN002`)
//!   - `IRQ0` (`P105`): `H11AA1` 120 Hz zero-cross pin-IRQ edge train via `setPinInputWithIrq`
//!   - `PORT0` (`P004..P006`): active-low Brew/Steam/Power dry-contact switches
//!   - `PORT1` (`P100..P107`, `P112`): Heater SSR, Pump TRIAC, Solenoid, 16 A Safety Relay,
//!     `TPS3823` WDI heartbeat (`P106`), `HV_EN_SENSE_IN` (`P107`), `POEG_HV_FAULT_N` (`P100`),
//!     and optional `BLDC_PWM_OUT` (`P112` / `GPT3 B`)
//!   - `ER-TFT070-6` (`1024x600` RGB565) live preview surface for `ra8.web` (`--web`)

const std = @import("std");
const ra8 = @import("ra8");

pub const ics = @import("root.zig");
pub const espresso_plant = ics.espresso_plant;
pub const max31865 = ics.max31865;
pub const pins = ics.pins;
pub const Pin = ics.Pin;

const CustomPart = ra8.board.CustomPart;
const BoardRegistry = ra8.board.BoardRegistry;
const cp = ra8.board.custom_part;
const adc = ra8.chip.periph.adc;
const gpio = ra8.chip.periph.gpio;

pub const part_name = "espresso";
pub const part_aliases = [_][]const u8{ "ra8-espresso-controller", "gaggia-e24" };

pub const controls = [_]cp.ControlDescriptor{
    .{ .cmd = "sw.power", .label = "Power Rocker", .kind = .toggle, .group = "Switches", .default_arg = "0" },
    .{ .cmd = "sw.brew", .label = "Brew Rocker", .kind = .toggle, .group = "Switches", .default_arg = "0" },
    .{ .cmd = "sw.steam", .label = "Steam Rocker", .kind = .toggle, .group = "Switches", .default_arg = "0" },
    .{ .cmd = "fault.rtd", .label = "PT1000 RTD Fault", .kind = .select, .group = "Fault Injection", .default_arg = "none", .options = &.{ "none", "open", "short", "spi_dead", "over_range" } },
    .{ .cmd = "fault.pressure", .label = "Pressure Sensor Fault", .kind = .select, .group = "Fault Injection", .default_arg = "none", .options = &.{ "none", "wire_break", "short_vdd" } },
    .{ .cmd = "fault.zcd_lost", .label = "Drop 60 Hz Zero-Cross", .kind = .toggle, .group = "Fault Injection", .default_arg = "0" },
    .{ .cmd = "fault.ssr_stuck", .label = "Stuck-ON Heater SSR", .kind = .toggle, .group = "Fault Injection", .default_arg = "0" },
    .{ .cmd = "fault.dry_fire", .label = "Empty Boiler Dry-Fire", .kind = .toggle, .group = "Fault Injection", .default_arg = "0" },
    .{ .cmd = "fault.poeg", .label = "Assert POEG HV Fault", .kind = .toggle, .group = "Fault Injection", .default_arg = "0" },
    .{ .cmd = "plant.temp_c", .label = "Set Boiler Temp (C)", .kind = .select, .group = "Plant", .default_arg = "93.0", .options = &.{ "24.0", "93.0", "96.0", "148.0", "153.0" } },
    .{ .cmd = "plant.reset", .label = "Reset Plant (93 C)", .kind = .button, .group = "Plant", .default_arg = "" },
    .{ .cmd = "faults.clear", .label = "Clear Injected Faults", .kind = .button, .group = "Fault Injection", .default_arg = "" },
};

pub const EspressoState = struct {
    allocator: std.mem.Allocator,
    virtual: espresso_plant.VirtualE24Plant,
    pins_ref: ?*gpio.Gpio = null,
    cs_tracker: cp.SpiCsTracker = .{ .port = pins.rtd_spi_cs_n.port, .pin = pins.rtd_spi_cs_n.pin },
    preview_fb: []u8,

    pub fn fromBoard(brd: *ra8.board.board.Board) ?*EspressoState {
        const mounted = brd.custom_part orelse return null;
        const inst = mounted.instance orelse return null;
        if (!std.mem.eql(u8, mounted.spec.name, part_name)) return null;
        return @ptrCast(@alignCast(inst));
    }

    pub fn syncPinsOut(self: *EspressoState, g: *gpio.Gpio) void {
        // Active-low dry-contact switches (LOW when switch closed/ON).
        g.setInput(pins.sw_power_n.port, pins.sw_power_n.pin, !self.virtual.switches.power);
        g.setInput(pins.sw_brew_n.port, pins.sw_brew_n.pin, !self.virtual.switches.brew);
        g.setInput(pins.sw_steam_n.port, pins.sw_steam_n.pin, !self.virtual.switches.steam);

        // RTD_DRDY_N (active-low when conversion ready)
        g.setInput(pins.rtd_drdy_n.port, pins.rtd_drdy_n.pin, !self.virtual.rtd.drdy_low);

        // External TPS3823 HV_EN_SENSE_IN (HIGH when HV enabled) & POEG_HV_FAULT_N (LOW on fault)
        g.setInput(pins.hv_en_sense_in.port, pins.hv_en_sense_in.pin, self.virtual.hv_en_high);
        g.setInput(
            pins.poeg_hv_fault_n.port,
            pins.poeg_hv_fault_n.pin,
            !self.virtual.inject.force_poeg_fault_pin and self.virtual.hv_en_high,
        );
    }

    pub fn sampleActuatorPins(self: *EspressoState, g: *const gpio.Gpio, now_ns: u64) void {
        self.virtual.actuators.boiler_ssr_cmd = g.pinLevel(pins.boiler_ssr_ctrl.port, pins.boiler_ssr_ctrl.pin);
        self.virtual.actuators.pump_triac_cmd = g.pinLevel(pins.pump_triac_ctrl.port, pins.pump_triac_ctrl.pin);
        self.virtual.actuators.solenoid_cmd = g.pinLevel(pins.solenoid_triac_ctrl.port, pins.solenoid_triac_ctrl.pin);
        self.virtual.actuators.safety_relay_cmd = g.pinLevel(pins.safety_relay_en.port, pins.safety_relay_en.pin);
        const wdi = g.pinLevel(pins.wdt_heartbeat_out.port, pins.wdt_heartbeat_out.pin);
        self.virtual.observeWdiPin(wdi, now_ns);
    }

    fn onGpioChanged(ctx: *anyopaque, g: *gpio.Gpio, port: u8) void {
        const self: *EspressoState = @ptrCast(@alignCast(ctx));
        if (port == pins.rtd_spi_cs_n.port) {
            if (self.cs_tracker.poll(g) == .deasserted) {
                self.virtual.rtd.chipSelectDeassert();
            }
        }
        if (port == pins.boiler_ssr_ctrl.port) {
            self.sampleActuatorPins(g, self.virtual.sim_time_ns);
        }
    }

    fn spi0Exchange(ctx: *anyopaque, tx: u8) u8 {
        const self: *EspressoState = @ptrCast(@alignCast(ctx));
        return self.virtual.rtd.exchangeByte(tx);
    }

    fn adcSample(ctx: *anyopaque, channel: u32, _: adc.scan.Format) ?u16 {
        const self: *EspressoState = @ptrCast(@alignCast(ctx));
        return switch (channel) {
            0 => self.virtual.pressureAdcCode(),
            1 => espresso_plant.VirtualE24Plant.vref5vDivAdcCode(),
            2 => espresso_plant.VirtualE24Plant.boardNtcAdcCode(),
            else => null,
        };
    }

    fn mountFn(_: ?*anyopaque, allocator: std.mem.Allocator, host: *cp.MountHost) anyerror!*anyopaque {
        const self = try allocator.create(EspressoState);
        errdefer allocator.destroy(self);

        const fb = try allocator.alloc(u8, espresso_plant.panel_bytes);
        errdefer allocator.free(fb);
        @memset(fb, 0);

        self.* = .{
            .allocator = allocator,
            .virtual = espresso_plant.VirtualE24Plant.init(93.0),
            .pins_ref = host.pins,
            .preview_fb = fb,
        };

        // Pull up active-low inputs before first firmware poll.
        host.pullUpPin(pins.sw_brew_n.port, pins.sw_brew_n.pin);
        host.pullUpPin(pins.sw_steam_n.port, pins.sw_steam_n.pin);
        host.pullUpPin(pins.sw_power_n.port, pins.sw_power_n.pin);
        host.pullUpPin(pins.poeg_hv_fault_n.port, pins.poeg_hv_fault_n.pin);
        host.pullUpPin(pins.rtd_spi_cs_n.port, pins.rtd_spi_cs_n.pin);
        host.pullUpPin(pins.rtd_drdy_n.port, pins.rtd_drdy_n.pin);
        host.pullUpPin(pins.ac_zerocross_irq.port, pins.ac_zerocross_irq.pin);
        host.pullUpPin(pins.enc_sw_n.port, pins.enc_sw_n.pin);

        // Wire SPI0 -> MAX31865 PT1000 RTD IC.
        try host.attachSpi(0, .{
            .context = self,
            .exchangeFn = &spi0Exchange,
        });

        // Wire ADC_B dynamic sampler + initial ratiometric codes (AN000..AN002).
        host.attachAdc(.{
            .context = self,
            .sampleFn = &adcSample,
        }) catch {};
        _ = host.injectAdcCode(0, self.virtual.pressureAdcCode()) catch {};
        _ = host.injectAdcCode(1, espresso_plant.VirtualE24Plant.vref5vDivAdcCode()) catch {};
        _ = host.injectAdcCode(2, espresso_plant.VirtualE24Plant.boardNtcAdcCode()) catch {};

        // Observe Port 1 actuator/WDI writes & Port 7 SPI0 CS edges.
        host.observeGpio(self, &onGpioChanged);
        self.syncPinsOut(host.pins);
        _ = self.virtual.renderPreviewRgb565(self.preview_fb);
        return self;
    }

    fn unmountFn(instance: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *EspressoState = @ptrCast(@alignCast(instance));
        allocator.free(self.preview_fb);
        allocator.destroy(self);
    }

    fn tickFn(instance: *anyopaque, host: *cp.TickHost) void {
        const self: *EspressoState = @ptrCast(@alignCast(instance));
        self.pins_ref = host.pins;
        self.sampleActuatorPins(host.pins, host.now_ns);

        // Read GPT0 POEG output-disable state (HV hardware safety gate) and GPT3 B BLDC PWM (P112 / GTIOC3B).
        if (host.readPwm(0)) |pwm0| {
            self.virtual.actuators.poeg_shutoff_active = pwm0.output_disabled;
        } else |_| {}
        if (host.readPwm(3)) |pwm3| {
            self.virtual.actuators.bldc_duty_permille = if (pwm3.running and !pwm3.output_disabled) pwm3.duty_b_permille else 0;
        } else |_| {}

        const zcd_edge = self.virtual.stepNs(host.delta_ns);
        if (zcd_edge) {
            host.setPinInputWithIrq(
                pins.ac_zerocross_irq.port,
                pins.ac_zerocross_irq.pin,
                self.virtual.zcd_level,
            );
        }

        // Push fresh ADC_B ratiometric pressure code & GPIO sensor/switch levels.
        _ = host.injectAdcCode(0, self.virtual.pressureAdcCode()) catch {};
        self.syncPinsOut(host.pins);
    }

    fn displaySnapshotFn(instance: *anyopaque) cp.DisplaySnapshot {
        const self: *EspressoState = @ptrCast(@alignCast(instance));
        return .{
            .width = espresso_plant.panel_width,
            .height = espresso_plant.panel_height,
            .format = .rgb565,
            .refreshes = @truncate(self.virtual.frame_gen),
            .refresh_gen = self.virtual.frame_gen,
            .dirty = .{
                .x = 0,
                .y = 0,
                .width = espresso_plant.panel_width,
                .height = espresso_plant.panel_height,
            },
        };
    }

    fn copyDisplayFrameFn(instance: *anyopaque, dst: []u8) usize {
        const self: *EspressoState = @ptrCast(@alignCast(instance));
        _ = self.virtual.renderPreviewRgb565(self.preview_fb);
        const n = @min(dst.len, self.preview_fb.len);
        @memcpy(dst[0..n], self.preview_fb[0..n]);
        return n;
    }

    fn injectTouchFn(instance: *anyopaque, point: cp.TouchPoint) bool {
        const self: *EspressoState = @ptrCast(@alignCast(instance));
        self.virtual.last_touch_x = point.x;
        self.virtual.last_touch_y = point.y;
        self.virtual.touch_down = (point.action == .down or point.action == .move);
        if (self.pins_ref) |g| {
            g.setInput(pins.tp_int_n.port, pins.tp_int_n.pin, !self.virtual.touch_down);
        }
        return true;
    }

    fn touchPendingFn(instance: *anyopaque) bool {
        const self: *EspressoState = @ptrCast(@alignCast(instance));
        return self.virtual.touch_down;
    }

    fn telemetryFn(instance: *anyopaque, sink: *cp.TelemetrySink) void {
        const self: *EspressoState = @ptrCast(@alignCast(instance));
        const v = &self.virtual;
        sink.emit(.{ .subsystem = "plant", .key = "boiler_temp_c", .value = .{ .milli = @intFromFloat(@round(v.plant.state.boiler_temp_c * 1000.0)) }, .unit = "C" });
        sink.emit(.{ .subsystem = "plant", .key = "rtd_temp_c", .value = .{ .milli = @intFromFloat(@round(v.plant.state.rtd_temp_c * 1000.0)) }, .unit = "C" });
        sink.emit(.{ .subsystem = "plant", .key = "pressure_bar", .value = .{ .milli = @intFromFloat(@round(v.plant.state.pressure_bar * 1000.0)) }, .unit = "bar" });
        sink.emit(.{ .subsystem = "plant", .key = "dt_dt_c_s", .value = .{ .milli = @intFromFloat(@round(v.last_outputs.boiler_dt_dt_c_s * 1000.0)) }, .unit = "C/s" });
        sink.emit(.{ .subsystem = "plant", .key = "water_mass_g", .value = .{ .milli = @intFromFloat(@round(v.plant.state.water_mass_kg * 1_000_000.0)) }, .unit = "g" });
        sink.emit(.{ .subsystem = "actuators", .key = "safety_relay", .value = .{ .boolean = v.actuators.safety_relay_cmd } });
        sink.emit(.{ .subsystem = "actuators", .key = "heater_effective", .value = .{ .boolean = v.effective_heater_on } });
        sink.emit(.{ .subsystem = "actuators", .key = "pump_effective", .value = .{ .boolean = v.effective_pump_on } });
        sink.emit(.{ .subsystem = "actuators", .key = "solenoid_effective", .value = .{ .boolean = v.effective_solenoid_open } });
        sink.emit(.{ .subsystem = "safety", .key = "hv_en", .value = .{ .boolean = v.hv_en_high } });
        sink.emit(.{ .subsystem = "safety", .key = "zcd_edges", .value = .{ .uint = v.zcd_edges } });
        sink.emit(.{ .subsystem = "safety", .key = "wdi_strobes", .value = .{ .uint = v.tps3823_strobe_count } });
        sink.emit(.{ .subsystem = "sensors", .key = "rtd_fault", .value = .{ .text = @tagName(v.inject.rtd_fault) } });
        sink.emit(.{ .subsystem = "sensors", .key = "pressure_adc", .value = .{ .uint = v.pressureAdcCode() } });
    }

    fn faultReportFn(instance: *anyopaque, sink: *cp.FaultSink) void {
        const self: *EspressoState = @ptrCast(@alignCast(instance));
        const v = &self.virtual;
        if (v.inject.rtd_fault != .none) {
            sink.report(.{
                .code = "RTD_SENSOR_FAULT",
                .subsystem = "max31865",
                .severity = .critical,
                .message = @tagName(v.inject.rtd_fault),
                .timestamp_ns = v.sim_time_ns,
            });
        }
        if (v.inject.zcd_lost) {
            sink.report(.{
                .code = "AC_ZERO_CROSS_LOST",
                .subsystem = "h11aa1",
                .severity = .critical,
                .message = "H11AA1 120 Hz zero-cross edge train absent",
                .timestamp_ns = v.sim_time_ns,
            });
        }
        if (v.faults.thermal_runaway_detected) {
            sink.report(.{
                .code = "SSR_STUCK_ON",
                .subsystem = "heater",
                .severity = .critical,
                .message = "Heater dT/dt runaway with SSR command OFF",
                .timestamp_ns = v.sim_time_ns,
            });
        }
        if (v.faults.dry_fire_detected) {
            sink.report(.{
                .code = "DRY_FIRE_TRIP",
                .subsystem = "boiler",
                .severity = .critical,
                .message = "Anomalous empty-boiler dT/dt spike detected",
                .timestamp_ns = v.sim_time_ns,
            });
        }
        if (v.faults.tps3823_hv_kill) {
            sink.report(.{
                .code = "TPS3823_HV_EN_KILL",
                .subsystem = "watchdog",
                .severity = .fatal,
                .message = "External TPS3823 dropped HV_EN (1.6 s typ M33 WDI timeout)",
                .timestamp_ns = v.sim_time_ns,
            });
        }
        if (v.faults.tco_blown) {
            sink.report(.{
                .code = "THERMAL_FUSE_OPEN",
                .subsystem = "boiler",
                .severity = .fatal,
                .message = "184 C one-shot TCO fuse blown",
                .timestamp_ns = v.sim_time_ns,
            });
        }
    }

    fn controlFn(instance: *anyopaque, command: []const u8, arg: []const u8, out_buf: []u8) anyerror![]const u8 {
        const self: *EspressoState = @ptrCast(@alignCast(instance));
        const res = try self.virtual.applyControl(command, arg, out_buf);
        if (self.pins_ref) |g| {
            self.syncPinsOut(g);
        }
        return res;
    }
};

const vtable: cp.VTable = .{
    .mountFn = &EspressoState.mountFn,
    .unmountFn = &EspressoState.unmountFn,
    .tickFn = &EspressoState.tickFn,
    .display = .{
        .snapshotFn = &EspressoState.displaySnapshotFn,
        .copyFrameFn = &EspressoState.copyDisplayFrameFn,
        .injectTouchFn = &EspressoState.injectTouchFn,
        .touchPendingFn = &EspressoState.touchPendingFn,
    },
    .telemetryFn = &EspressoState.telemetryFn,
    .faultReportFn = &EspressoState.faultReportFn,
    .controlFn = &EspressoState.controlFn,
};

pub const custom_part: CustomPart = .{
    .name = part_name,
    .aliases = &part_aliases,
    .label = "RA8-Espresso (Gaggia Classic E24 SIN035R)",
    .description = "Virtual Gaggia Classic E24 thermal/hydraulic plant, MAX31865 PT1000, ADC_B pressure, H11AA1 ZCD, TPS3823 HV_EN, and 1024x600 ER-TFT070-6 preview on RA8D2 (ZERO SDRAM)",
    .base_mcu = "ra8d2",
    .panel_dims = .{
        .width = espresso_plant.panel_width,
        .height = espresso_plant.panel_height,
        .ppi = 169,
        .kind = .rgb565,
        .name = "ER-TFT070-6",
    },
    .external_memory = null,
    .controls = &controls,
    .vtable = &vtable,
};

pub fn register(registry: *BoardRegistry) ra8.board.registry.Error!void {
    try registry.register(&custom_part);
}

pub fn buildRegistry() ra8.board.registry.Error!BoardRegistry {
    var reg = BoardRegistry.init();
    try register(&reg);
    return reg;
}

/// Drive a firmware GPIO output pin directly on `ra8-emulator` (sets PDR output + atomic PCNTR3 level).
pub fn driveGpioOutput(g: *gpio.Gpio, p: Pin, high: bool) void {
    const base = gpio.win_base + @as(u32, p.port) * gpio.port_stride;
    const mask: u32 = @as(u32, 1) << p.pin;
    const cur = g.readReg(base, 4);
    if ((cur & mask) == 0) {
        g.applyWrite(base, 4, cur | mask);
    }
    const pcntr3_val: u32 = if (high) mask else (mask << 16);
    g.applyWrite(base + gpio.pcntr3, 4, pcntr3_val);
}

test "espresso CustomPart registers cleanly on ra8d2 with ZERO SDRAM and 1024x600 ER-TFT070-6" {
    var reg = try buildRegistry();
    const resolved = reg.resolve(part_name) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ra8d2", resolved.baseMachine().name);
    try std.testing.expectEqual(@as(u16, 1024), custom_part.panel_dims.?.width);
    try std.testing.expectEqual(@as(u16, 600), custom_part.panel_dims.?.height);
    try std.testing.expect(custom_part.external_memory == null);
    var has_press = false;
    var has_temp = false;
    for (controls) |c| {
        if (std.mem.eql(u8, c.cmd, "fault.pressure")) has_press = true;
        if (std.mem.eql(u8, c.cmd, "plant.temp_c")) has_temp = true;
    }
    try std.testing.expect(has_press and has_temp);
}
