//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zig virtual Gaggia Classic E24 (`SIN035R`) hardware plant wrapper
//! over `src/plant/espresso_plant_core.zig`.
//!
//! Models the physical electrical/thermal/hydraulic plant + external safety
//! hardware attached to the RA8D2:
//!   - `MAX31865` PT1000 Class A RTD IC (SPI0, real POR CONFIG = 0x00)
//!   - `0-16 bar` ratiometric pressure transducer (`ADC_B AN000`, 10%-90% 12-bit
//!     via 0.667x 10k/20k divider onto 3.3 V Vref)
//!   - `H11AA1` 120 Hz zero-cross edge generator (`P105/IRQ0`)
//!   - Dry-contact active-low rocker switches (`SW_BREW_N`, `SW_STEAM_N`, `SW_POWER_N`)
//!   - Heater SSR (`P101`), ULKA pump TRIAC (`P102`), 3-way solenoid (`P103`),
//!     16 A safety relay (`P104`), and optional BLDC PWM (`P112` / `GPT3 B`)
//!   - External `TPS3823-33DBVR` watchdog rail (`WDT_HEARTBEAT_OUT P106` ->
//!     `HV_EN_SENSE_IN P107` + `POEG_HV_FAULT_N P100`): per TI datasheet,
//!     `t_tout = 1.6 s` typ (`0.9..2.5 s`) with `200 ms` reset pulse feeding an
//!     external latched HV_EN AND gate. Boots with `hv_en_high = false` and
//!     `tps3823_armed = true` so cold-boot M33 hangs cannot energize mains.
//!   - `ER-TFT070-6` `1024x600` RGB565 virtual preview framebuffer for `--web`

const std = @import("std");
const plant_mod = @import("plant");
pub const max31865_mod = @import("max31865.zig");

pub const EspressoPlant = plant_mod.EspressoPlant;
pub const PlantParams = plant_mod.PlantParams;
pub const PlantInputs = plant_mod.PlantInputs;
pub const PlantOutputs = plant_mod.PlantOutputs;
pub const Max31865 = max31865_mod.Max31865;
pub const RtdFault = max31865_mod.InjectedFault;

/// Authoritative RA8D2 BGA-289 pin mapping locked to `ra8-espresso-controller/specs/pinmux.json`.
/// Port indices: P0..P9 = 0..9, PA = 10, PB = 11, PC = 12, PD = 13.
pub const Pin = struct {
    port: u8,
    pin: u4,
};

pub const pins = struct {
    // ADC_B analog inputs
    pub const pressure_adc_in: Pin = .{ .port = 0, .pin = 0 }; // P000 / AN000
    pub const vref_5v_div_adc: Pin = .{ .port = 0, .pin = 1 }; // P001 / AN001
    pub const board_ntc_adc: Pin = .{ .port = 0, .pin = 2 }; // P002 / AN002

    // Dry-contact rocker switches (active-low with pull-ups)
    pub const sw_brew_n: Pin = .{ .port = 0, .pin = 4 }; // P004
    pub const sw_steam_n: Pin = .{ .port = 0, .pin = 5 }; // P005
    pub const sw_power_n: Pin = .{ .port = 0, .pin = 6 }; // P006

    // HV safety, AC actuators, and watchdog rail
    pub const poeg_hv_fault_n: Pin = .{ .port = 1, .pin = 0 }; // P100 / GTETRGA
    pub const boiler_ssr_ctrl: Pin = .{ .port = 1, .pin = 1 }; // P101
    pub const pump_triac_ctrl: Pin = .{ .port = 1, .pin = 2 }; // P102
    pub const solenoid_triac_ctrl: Pin = .{ .port = 1, .pin = 3 }; // P103
    pub const safety_relay_en: Pin = .{ .port = 1, .pin = 4 }; // P104
    pub const ac_zerocross_irq: Pin = .{ .port = 1, .pin = 5 }; // P105 / IRQ0
    pub const wdt_heartbeat_out: Pin = .{ .port = 1, .pin = 6 }; // P106
    pub const hv_en_sense_in: Pin = .{ .port = 1, .pin = 7 }; // P107
    pub const tp_int_n: Pin = .{ .port = 1, .pin = 11 }; // P111 / IRQ19
    pub const bldc_pwm_out: Pin = .{ .port = 1, .pin = 12 }; // P112 / GTIOC3B
    pub const bldc_tach_in: Pin = .{ .port = 1, .pin = 13 }; // P113

    // Rotary encoder
    pub const enc_a: Pin = .{ .port = 3, .pin = 0 }; // P300
    pub const enc_b: Pin = .{ .port = 3, .pin = 1 }; // P301
    pub const enc_sw_n: Pin = .{ .port = 3, .pin = 2 }; // P302

    // Wired NAU7802 load-cell scale (I2C0)
    pub const scale_i2c_sda: Pin = .{ .port = 4, .pin = 9 }; // P409
    pub const scale_i2c_scl: Pin = .{ .port = 4, .pin = 10 }; // P410
    pub const scale_drdy: Pin = .{ .port = 4, .pin = 11 }; // P411

    // Display control
    pub const lcd_blen: Pin = .{ .port = 5, .pin = 14 }; // P514
    pub const lcd_rst_n: Pin = .{ .port = 6, .pin = 6 }; // P606

    // ESP32-C6 Wi-Fi / BLE coprocessor interconnect
    pub const c6_spi_cipo: Pin = .{ .port = 6, .pin = 1 }; // P601
    pub const c6_spi_copi: Pin = .{ .port = 6, .pin = 2 }; // P602
    pub const c6_spi_sck: Pin = .{ .port = 6, .pin = 3 }; // P603
    pub const c6_spi_cs_n: Pin = .{ .port = 6, .pin = 4 }; // P604
    pub const c6_handshake: Pin = .{ .port = 6, .pin = 5 }; // P605
    pub const c6_data_ready: Pin = .{ .port = 6, .pin = 7 }; // P607
    pub const c6_reset_n: Pin = .{ .port = 6, .pin = 8 }; // P608
    pub const c6_boot_n: Pin = .{ .port = 6, .pin = 9 }; // P609
    pub const c6_uart_tx: Pin = .{ .port = 6, .pin = 10 }; // P610

    // MAX31865 PT1000 SPI0
    pub const rtd_spi_cipo: Pin = .{ .port = 7, .pin = 0 }; // P700
    pub const rtd_spi_copi: Pin = .{ .port = 7, .pin = 1 }; // P701
    pub const rtd_spi_sck: Pin = .{ .port = 7, .pin = 2 }; // P702
    pub const rtd_spi_cs_n: Pin = .{ .port = 7, .pin = 3 }; // P703
    pub const rtd_drdy_n: Pin = .{ .port = 7, .pin = 4 }; // P704
};

pub const panel_width: u16 = 1024;
pub const panel_height: u16 = 600;
pub const panel_bytes: usize = @as(usize, panel_width) * @as(usize, panel_height) * 2;

/// TI TPS3823-33DBVR datasheet timing constants:
///   - WDI watchdog timeout t_tout = 1.6 s typical (0.9 s min, 2.5 s max)
///   - /RESET active pulse width t_d = 200 ms typical
///   - External SR fault latch holds HV_EN LOW once /RESET trips until power-cycle.
pub const tps3823_datasheet_timeout_ns: u64 = 1_600_000_000;
pub const tps3823_datasheet_reset_pulse_ns: u64 = 200_000_000;

pub const PressureFault = enum(u8) {
    none = 0,
    wire_break = 1, // 0 counts
    short_vdd = 2, // 4095 counts
};

pub const FaultInjections = struct {
    rtd_fault: RtdFault = .none,
    pressure_fault: PressureFault = .none,
    zcd_lost: bool = false,
    zcd_freq_hz: f64 = 60.0,
    ssr_stuck_on: bool = false,
    dry_fire_empty_boiler: bool = false,
    force_poeg_fault_pin: bool = false,
};

pub const Switches = struct {
    power: bool = false,
    brew: bool = false,
    steam: bool = false,
    steam_valve_open: bool = false,
    blind_basket: bool = false,
};

pub const ActuatorReadback = struct {
    boiler_ssr_cmd: bool = false,
    pump_triac_cmd: bool = false,
    solenoid_cmd: bool = false,
    safety_relay_cmd: bool = false,
    poeg_shutoff_active: bool = false,
    bldc_duty_permille: u16 = 0,
};

pub const PlantFaults = struct {
    tps3823_hv_kill: bool = false,
    thermal_runaway_detected: bool = false,
    dry_fire_detected: bool = false,
    tco_blown: bool = false,
    series_thermostat_open: bool = false,

    pub fn any(self: PlantFaults) bool {
        return self.tps3823_hv_kill or
            self.thermal_runaway_detected or
            self.dry_fire_detected or
            self.tco_blown or
            self.series_thermostat_open;
    }
};

pub const VirtualE24Plant = struct {
    plant: EspressoPlant,
    rtd: Max31865,
    switches: Switches = .{},
    inject: FaultInjections = .{},
    actuators: ActuatorReadback = .{},
    faults: PlantFaults = .{},

    // Last physical step outputs
    last_outputs: PlantOutputs,

    // H11AA1 120 Hz zero-cross pulse train state
    zcd_level: bool = true,
    zcd_accum_ns: u64 = 0,
    zcd_edges: u64 = 0,

    // External TPS3823-33DBVR supervisor + external latched HV_EN AND gate.
    // Armed at power-on with HV_EN LOW so a cold-boot M33 hang cannot energize mains.
    tps3823_timeout_ns: u64 = tps3823_datasheet_timeout_ns,
    tps3823_reset_pulse_ns: u64 = tps3823_datasheet_reset_pulse_ns,
    tps3823_armed: bool = true,
    tps3823_last_wdi_level: bool = false,
    tps3823_last_strobe_ns: u64 = 0,
    tps3823_strobe_count: u64 = 0,
    hv_en_high: bool = false,

    // Effective HV outputs after relay, HV_EN, thermostat, TCO, and stuck-SSR physics
    effective_heater_on: bool = false,
    effective_pump_on: bool = false,
    effective_solenoid_open: bool = false,

    // Simulation clock & display generation
    sim_time_ns: u64 = 0,
    step_accum_ns: u64 = 0,
    frame_gen: u64 = 1,
    last_touch_x: u16 = 0,
    last_touch_y: u16 = 0,
    touch_down: bool = false,

    pub fn init(initial_temp_c: f64) VirtualE24Plant {
        const p = PlantParams{};
        const core = EspressoPlant.initEquilibrium(p, initial_temp_c);
        return .{
            .plant = core,
            .rtd = Max31865.init(initial_temp_c),
            .last_outputs = .{
                .boiler_temp_c = core.state.boiler_temp_c,
                .group_temp_c = core.state.group_temp_c,
                .rtd_temp_c = core.state.rtd_temp_c,
                .pressure_bar = 0.0,
                .pump_flow_ml_s = 0.0,
                .opv_flow_ml_s = 0.0,
                .puck_flow_ml_s = 0.0,
                .vent_flow_ml_s = 0.0,
                .steam_flow_g_s = 0.0,
                .inlet_enthalpy_w = 0.0,
                .boiler_dt_dt_c_s = 0.0,
                .water_mass_kg = core.state.water_mass_kg,
                .yield_ml = 0.0,
            },
        };
    }

    pub fn resetToTemp(self: *VirtualE24Plant, boiler_temp_c: f64) void {
        const p = PlantParams{};
        const prev_cfg = self.rtd.regs[max31865_mod.Reg.config];
        self.plant = EspressoPlant.initEquilibrium(p, boiler_temp_c);
        self.rtd = Max31865.init(boiler_temp_c);
        // Preserve already-programmed MAX31865 config if firmware already booted it.
        if (prev_cfg != 0) {
            self.rtd.regs[max31865_mod.Reg.config] = prev_cfg;
            self.rtd.refreshRegisters();
        }
        self.inject = .{};
        self.faults = .{};
        self.hv_en_high = false;
        self.tps3823_armed = true;
        self.tps3823_last_strobe_ns = self.sim_time_ns;
        self.last_outputs.boiler_temp_c = boiler_temp_c;
        self.last_outputs.group_temp_c = self.plant.state.group_temp_c;
        self.last_outputs.rtd_temp_c = boiler_temp_c;
        self.last_outputs.pressure_bar = 0.0;
        self.last_outputs.boiler_dt_dt_c_s = 0.0;
        self.last_outputs.water_mass_kg = self.plant.state.water_mass_kg;
        self.frame_gen +%= 1;
    }

    /// Encode pressure [0..16 bar] to 12-bit ADC_B AN000 counts (matches `m33.sensors.PressureConfig`).
    pub fn pressureAdcCode(self: *const VirtualE24Plant) u16 {
        return switch (self.inject.pressure_fault) {
            .wire_break => 0,
            .short_vdd => 4095,
            .none => pressureBarToAdc12(self.plant.state.pressure_bar),
        };
    }

    pub fn pressureBarToAdc12(bar: f64) u16 {
        const clamped = std.math.clamp(bar, 0.0, 16.0);
        const counts = 372.0 + (clamped / 16.0) * (3350.0 - 372.0);
        return @intFromFloat(@round(counts));
    }

    /// Encode 5V/2 divider reference (`AN001` -> ~2500 mV on 3.3 V Vref = 3102 counts).
    pub fn vref5vDivAdcCode() u16 {
        return 3102;
    }

    /// Encode ambient board NTC (`AN002` -> ~25 C mid-scale = 2048 counts).
    pub fn boardNtcAdcCode() u16 {
        return 2048;
    }

    /// Observe M33 `WDT_HEARTBEAT_OUT` (`P106`) level change for external TPS3823 supervisor.
    pub fn observeWdiPin(self: *VirtualE24Plant, wdi_level: bool, now_ns: u64) void {
        if (wdi_level != self.tps3823_last_wdi_level) {
            self.tps3823_last_wdi_level = wdi_level;
            self.tps3823_armed = true;
            self.tps3823_last_strobe_ns = now_ns;
            self.tps3823_strobe_count +%= 1;
            if (!self.actuators.poeg_shutoff_active and !self.inject.force_poeg_fault_pin and !self.faults.tps3823_hv_kill) {
                self.hv_en_high = true;
            }
        }
    }

    /// Arm the TPS3823 external supervisor explicitly (e.g., on reset).
    pub fn armTps3823(self: *VirtualE24Plant, now_ns: u64) void {
        self.tps3823_armed = true;
        self.tps3823_last_strobe_ns = now_ns;
    }

    /// Set empty-boiler dry-fire condition using the TRUE 1.10 kg E24 brass boiler mass
    /// and nominal thermal/RTD time constants (only drains boiler water mass to ~1 g).
    pub fn setDryFireEmptyBoiler(self: *VirtualE24Plant, empty: bool) void {
        self.inject.dry_fire_empty_boiler = empty;
        const defaults = PlantParams{};
        self.plant.params.brass_boiler_mass_kg = defaults.brass_boiler_mass_kg;
        self.plant.params.heater_tau_s = defaults.heater_tau_s;
        self.plant.params.rtd_tau_s = defaults.rtd_tau_s;
        if (empty) {
            // Physically empty 1.10 kg brass boiler (~3.1 C/s adiabatic max at 1,350 W).
            self.plant.state.water_mass_kg = 0.001;
        } else {
            self.plant.state.water_mass_kg = defaults.nominalWaterMassKg();
        }
    }

    /// Advance the virtual plant, H11AA1 zero-cross generator, and TPS3823 rail by `delta_ns`.
    /// Returns true if one or more zero-cross edges fired on `P105/IRQ0` during this tick.
    pub fn stepNs(self: *VirtualE24Plant, delta_ns: u64) bool {
        self.sim_time_ns +|= delta_ns;

        // 1. Evaluate external TPS3823 (1.6 s datasheet timeout) + external latched HV_EN AND gate.
        if (self.tps3823_armed) {
            const since_wdi = self.sim_time_ns -| self.tps3823_last_strobe_ns;
            if (since_wdi >= self.tps3823_timeout_ns) {
                self.hv_en_high = false;
                self.faults.tps3823_hv_kill = true;
            }
        }
        if (self.actuators.poeg_shutoff_active or self.inject.force_poeg_fault_pin) {
            self.hv_en_high = false;
        }

        // 2. H11AA1 120 Hz zero-cross edge generation (8.333 ms half-cycle at 60 Hz).
        // Loop so large idle_skip deltas never drop zero-cross edges.
        var zcd_edge = false;
        if (!self.inject.zcd_lost and self.inject.zcd_freq_hz > 1.0) {
            const half_cycle_ns: u64 = @intFromFloat(@round(500_000_000.0 / self.inject.zcd_freq_hz));
            if (half_cycle_ns > 0) {
                self.zcd_accum_ns +|= delta_ns;
                while (self.zcd_accum_ns >= half_cycle_ns) {
                    self.zcd_accum_ns -= half_cycle_ns;
                    self.zcd_level = !self.zcd_level;
                    self.zcd_edges +%= 1;
                    zcd_edge = true;
                }
            }
        }

        // 3. Hardware series thermostat (155 C) & one-shot TCO fuse (184 C).
        if (self.plant.state.boiler_temp_c >= 184.0) {
            self.faults.tco_blown = true;
        }
        self.faults.series_thermostat_open = self.plant.state.boiler_temp_c >= 155.0;

        // 4. Effective HV actuator state after 16 A safety relay, HV_EN, and fault physics.
        const hv_live = self.hv_en_high and self.actuators.safety_relay_cmd and !self.faults.tco_blown;
        const heater_gate = self.actuators.boiler_ssr_cmd or self.inject.ssr_stuck_on;
        self.effective_heater_on = hv_live and heater_gate and !self.faults.series_thermostat_open;
        self.effective_pump_on = hv_live and (self.actuators.pump_triac_cmd or self.actuators.bldc_duty_permille > 0);
        self.effective_solenoid_open = hv_live and self.actuators.solenoid_cmd;

        // 5. Advance thermal/hydraulic physics in deterministic 1/60 s (16.667 ms) slices.
        const slice_ns: u64 = 16_666_667;
        self.step_accum_ns +|= delta_ns;
        var stepped = false;
        while (self.step_accum_ns >= slice_ns) {
            self.step_accum_ns -= slice_ns;
            if (self.inject.dry_fire_empty_boiler) {
                self.plant.state.water_mass_kg = 0.001;
            }
            const out = self.plant.step(.{
                .heater_on = self.effective_heater_on,
                .pump_on = self.effective_pump_on,
                .solenoid_open = self.effective_solenoid_open,
                .steam_valve_open = self.switches.steam_valve_open,
                .blind_basket = self.switches.blind_basket,
            }, 1.0 / 60.0);
            self.last_outputs = out;
            stepped = true;

            if (self.inject.ssr_stuck_on and !self.actuators.boiler_ssr_cmd and out.boiler_dt_dt_c_s > 0.35) {
                self.faults.thermal_runaway_detected = true;
            }
            if (self.inject.dry_fire_empty_boiler and self.effective_heater_on and out.boiler_dt_dt_c_s > 1.8) {
                self.faults.dry_fire_detected = true;
            }
        }

        // 6. Refresh MAX31865 registers with latest RTD temperature + injected RTD fault.
        self.rtd.injected_fault = self.inject.rtd_fault;
        self.rtd.setTemperatureC(self.plant.state.rtd_temp_c);
        if (stepped) {
            self.frame_gen +%= 1;
        }
        return zcd_edge;
    }

    /// Execute a host/MCP/Web control command against the virtual E24 plant.
    pub fn applyControl(self: *VirtualE24Plant, command: []const u8, arg: []const u8, out_buf: []u8) ![]const u8 {
        if (std.mem.eql(u8, command, "sw.power")) {
            self.switches.power = parseBool(arg);
            self.frame_gen +%= 1;
            return std.fmt.bufPrint(out_buf, "sw.power={}", .{self.switches.power});
        }
        if (std.mem.eql(u8, command, "sw.brew")) {
            self.switches.brew = parseBool(arg);
            self.frame_gen +%= 1;
            return std.fmt.bufPrint(out_buf, "sw.brew={}", .{self.switches.brew});
        }
        if (std.mem.eql(u8, command, "sw.steam")) {
            self.switches.steam = parseBool(arg);
            self.frame_gen +%= 1;
            return std.fmt.bufPrint(out_buf, "sw.steam={}", .{self.switches.steam});
        }
        if (std.mem.eql(u8, command, "fault.rtd")) {
            if (std.mem.eql(u8, arg, "open")) {
                self.inject.rtd_fault = .open;
            } else if (std.mem.eql(u8, arg, "short")) {
                self.inject.rtd_fault = .short;
            } else if (std.mem.eql(u8, arg, "spi_dead")) {
                self.inject.rtd_fault = .spi_dead;
            } else if (std.mem.eql(u8, arg, "over_range")) {
                self.inject.rtd_fault = .over_range;
            } else {
                self.inject.rtd_fault = .none;
            }
            self.rtd.injectFault(self.inject.rtd_fault);
            self.frame_gen +%= 1;
            return std.fmt.bufPrint(out_buf, "fault.rtd={s}", .{@tagName(self.inject.rtd_fault)});
        }
        if (std.mem.eql(u8, command, "fault.pressure")) {
            if (std.mem.eql(u8, arg, "wire_break")) {
                self.inject.pressure_fault = .wire_break;
            } else if (std.mem.eql(u8, arg, "short_vdd")) {
                self.inject.pressure_fault = .short_vdd;
            } else {
                self.inject.pressure_fault = .none;
            }
            self.frame_gen +%= 1;
            return std.fmt.bufPrint(out_buf, "fault.pressure={s}", .{@tagName(self.inject.pressure_fault)});
        }
        if (std.mem.eql(u8, command, "fault.zcd_lost")) {
            self.inject.zcd_lost = parseBool(arg);
            self.frame_gen +%= 1;
            return std.fmt.bufPrint(out_buf, "fault.zcd_lost={}", .{self.inject.zcd_lost});
        }
        if (std.mem.eql(u8, command, "fault.ssr_stuck")) {
            self.inject.ssr_stuck_on = parseBool(arg);
            self.frame_gen +%= 1;
            return std.fmt.bufPrint(out_buf, "fault.ssr_stuck={}", .{self.inject.ssr_stuck_on});
        }
        if (std.mem.eql(u8, command, "fault.dry_fire")) {
            self.setDryFireEmptyBoiler(parseBool(arg));
            self.frame_gen +%= 1;
            return std.fmt.bufPrint(out_buf, "fault.dry_fire={}", .{self.inject.dry_fire_empty_boiler});
        }
        if (std.mem.eql(u8, command, "fault.poeg")) {
            self.inject.force_poeg_fault_pin = parseBool(arg);
            if (self.inject.force_poeg_fault_pin) self.hv_en_high = false;
            self.frame_gen +%= 1;
            return std.fmt.bufPrint(out_buf, "fault.poeg={}", .{self.inject.force_poeg_fault_pin});
        }
        if (std.mem.eql(u8, command, "plant.temp_c")) {
            const temp = std.fmt.parseFloat(f64, arg) catch return error.InvalidArgument;
            self.plant.state.boiler_temp_c = temp;
            self.plant.state.rtd_temp_c = temp;
            self.plant.state.prev_boiler_temp_c = temp;
            self.rtd.setTemperatureC(temp);
            self.frame_gen +%= 1;
            return std.fmt.bufPrint(out_buf, "plant.temp_c={d:.1}", .{temp});
        }
        if (std.mem.eql(u8, command, "plant.reset")) {
            self.resetToTemp(93.0);
            return std.fmt.bufPrint(out_buf, "ok=true,temp_c=93.0", .{});
        }
        if (std.mem.eql(u8, command, "faults.clear")) {
            self.inject = .{};
            self.faults = .{};
            self.plant.params = PlantParams{};
            self.plant.state.water_mass_kg = self.plant.params.nominalWaterMassKg();
            self.rtd.injectFault(.none);
            self.tps3823_last_strobe_ns = self.sim_time_ns;
            if (!self.actuators.poeg_shutoff_active) {
                self.hv_en_high = true;
            }
            self.frame_gen +%= 1;
            return std.fmt.bufPrint(out_buf, "faults=cleared", .{});
        }
        return error.UnsupportedControl;
    }

    /// Render a live `1024x600` RGB565 `ER-TFT070-6` dashboard preview into `dst`
    /// for `ra8.web` (`--web`) when CPU0 GLCDC has not yet painted a custom frame.
    pub fn renderPreviewRgb565(self: *const VirtualE24Plant, dst: []u8) usize {
        if (dst.len < panel_bytes) return 0;

        const bg: u16 = rgb565(18, 20, 24);
        const card: u16 = rgb565(30, 34, 42);
        const header: u16 = if (self.faults.any() or self.inject.rtd_fault != .none or self.inject.zcd_lost or !self.hv_en_high)
            rgb565(176, 36, 36)
        else if (self.effective_pump_on)
            rgb565(198, 126, 44)
        else
            rgb565(38, 84, 72);
        const accent_temp: u16 = rgb565(235, 112, 54);
        const accent_press: u16 = rgb565(72, 178, 224);
        const ok_green: u16 = rgb565(64, 196, 118);
        const warn_red: u16 = rgb565(224, 62, 62);
        const muted: u16 = rgb565(74, 82, 96);

        fillRect(dst, 0, 0, panel_width, panel_height, bg);
        fillRect(dst, 0, 0, panel_width, 64, header);

        fillRect(dst, 32, 92, 464, 210, card);
        fillRect(dst, 528, 92, 464, 210, card);

        const temp_norm = std.math.clamp(self.plant.state.boiler_temp_c / 160.0, 0.0, 1.0);
        const temp_w: u16 = @intFromFloat(temp_norm * 416.0);
        fillRect(dst, 56, 228, 416, 36, bg);
        if (temp_w > 0) fillRect(dst, 56, 228, temp_w, 36, accent_temp);

        const press_norm = std.math.clamp(self.plant.state.pressure_bar / 12.0, 0.0, 1.0);
        const press_w: u16 = @intFromFloat(press_norm * 416.0);
        fillRect(dst, 552, 228, 416, 36, bg);
        if (press_w > 0) fillRect(dst, 552, 228, press_w, 36, accent_press);

        const tiles = [_]bool{
            self.hv_en_high,
            self.actuators.safety_relay_cmd,
            self.effective_heater_on,
            self.effective_pump_on,
            self.effective_solenoid_open,
            !self.inject.zcd_lost,
        };
        for (tiles, 0..) |active, idx| {
            const x: u16 = @intCast(32 + idx * 162);
            fillRect(dst, x, 336, 146, 120, card);
            const lamp = if (idx == 0 and !active) warn_red else if (active) ok_green else muted;
            fillRect(dst, x + 20, 364, 106, 64, lamp);
        }

        const rail_col = if (self.hv_en_high and !self.faults.any()) ok_green else warn_red;
        fillRect(dst, 32, 492, 960, 72, card);
        fillRect(dst, 48, 512, 928, 32, rail_col);
        return panel_bytes;
    }
};

fn parseBool(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "1") or
        std.mem.eql(u8, arg, "true") or
        std.mem.eql(u8, arg, "on") or
        std.mem.eql(u8, arg, "press");
}

fn rgb565(r: u8, g: u8, b: u8) u16 {
    return (@as(u16, r >> 3) << 11) | (@as(u16, g >> 2) << 5) | @as(u16, b >> 3);
}

fn fillRect(dst: []u8, x0: u16, y0: u16, w: u16, h: u16, color: u16) void {
    const lo: u8 = @truncate(color & 0xFF);
    const hi: u8 = @truncate(color >> 8);
    var y: usize = y0;
    const y_end: usize = @min(@as(usize, y0) + h, panel_height);
    const x_end: usize = @min(@as(usize, x0) + w, panel_width);
    while (y < y_end) : (y += 1) {
        var x: usize = x0;
        while (x < x_end) : (x += 1) {
            const off = (y * panel_width + x) * 2;
            dst[off] = lo;
            dst[off + 1] = hi;
        }
    }
}

test "VirtualE24Plant enforces cold-boot HV_EN safe start, TPS3823 1.6s timeout, true 1.10kg dry-fire, and multi-edge ZCD" {
    var v = VirtualE24Plant.init(93.0);
    try std.testing.expectEqual(@as(u16, 372), v.pressureAdcCode());
    try std.testing.expectEqual(@as(u16, 2047), VirtualE24Plant.pressureBarToAdc12(9.0));

    // Cold boot: HV_EN starts LOW and TPS3823 is already armed (catches cold-boot hang).
    try std.testing.expect(!v.hv_en_high);
    try std.testing.expect(v.tps3823_armed);

    // First WDI strobe raises HV_EN; continued strobes keep it alive.
    v.actuators.safety_relay_cmd = true;
    v.actuators.boiler_ssr_cmd = true;
    v.observeWdiPin(true, v.sim_time_ns);
    try std.testing.expect(v.hv_en_high);
    _ = v.stepNs(500_000_000);
    try std.testing.expect(v.hv_en_high);
    v.observeWdiPin(false, v.sim_time_ns);
    _ = v.stepNs(500_000_000);
    try std.testing.expect(v.hv_en_high);

    // Large step (50 ms) must emit 6 ZCD edges (never drop edges during idle_skip).
    const edges_before = v.zcd_edges;
    _ = v.stepNs(50_000_000);
    try std.testing.expect(v.zcd_edges >= edges_before + 6);

    // Dry-fire must preserve true 1.10 kg brass boiler mass and restore all params on faults.clear.
    v.setDryFireEmptyBoiler(true);
    try std.testing.expectApproxEqAbs(@as(f64, 1.10), v.plant.params.brass_boiler_mass_kg, 1e-6);
    var buf: [64]u8 = undefined;
    _ = try v.applyControl("faults.clear", "", &buf);
    try std.testing.expectApproxEqAbs(@as(f64, 1.10), v.plant.params.brass_boiler_mass_kg, 1e-6);
    try std.testing.expectApproxEqAbs(PlantParams.nominalWaterMassKg(.{}), v.plant.state.water_mass_kg, 1e-6);

    // Stopping WDI strobes for >= 1.6 s (TI TPS3823 typ) kills HV_EN and latches tps3823_hv_kill.
    _ = v.stepNs(1_700_000_000);
    try std.testing.expect(!v.hv_en_high);
    try std.testing.expect(v.faults.tps3823_hv_kill);
    try std.testing.expect(!v.effective_heater_on);
}
