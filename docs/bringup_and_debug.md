# Bring-Up & Debug Guide (`ra8-espresso-controller`)

> **WARNING -- LETHAL MAINS VOLTAGE (`120/230 VAC`), PRESSURIZED STEAM SCALD (`150 C / 9+ bar`), & NON-CERTIFICATION:**
> This project is experimental, uncertified DIY firmware with **NO UL, CE, CSA, ETL, or IEC 60335-1 certification**. Working inside an espresso machine involves lethal AC mains voltage and high-pressure boiling water/steam. Verify Protective Earth (`PE`) chassis/boiler bonding continuity before energizing, keep the physical `155 C` series thermostat and `184 C` TCO fuse intact, always power through a `GFCI`/`RCD`, and note that defaults target North American **`120 V / 60 Hz`** (`230 V / 50 Hz` requires re-engineered mains clearances, 250 VAC components, 50 Hz ULKA pump, `AcConfig.forMainsHz(50)`, and `Max31865Config.filter_50hz = true`).

This guide covers virtual debugging with `ra8-emulator` and the staged safety sequence for future physical hardware bring-up.

> **Procurement Gate:** Physical hardware purchasing remains locked (`purchasing_authorized: false`) in `bsikar/ra8-hardware` (`ra8-espresso-controller/docs/bringup_and_validation_plan.md`). Complete all virtual checks before ordering or energizing mains hardware.

## 1. Virtual Bring-Up & Interactive Debugging (`--web` / `--mcp`)

Build and launch the interactive `1024x600` `ER-TFT070-6` simulator backed by the compiled RA8D2 ELFs:

```sh
zig build freestanding --summary all
zig build test-emu -Dwith-emu=true --summary all
zig build web -Dwith-emu=true
```

Interactive controls exposed by `parts/board.zig`:

| Command | Kind | Options / Default | Effect |
| :--- | :--- | :--- | :--- |
| `sw.power` | toggle | `0` / `1` | Toggle main dry-contact Power rocker (`P006`, active-low, edge-triggered wake/standby) |
| `sw.brew` | toggle | `0` / `1` | Toggle Brew rocker (`P004`, active-low, IEC 60335-1 edge-armed) |
| `sw.steam` | toggle | `0` / `1` | Toggle Steam rocker (`P005`, active-low, IEC 60335-1 edge-armed) |
| `fault.rtd` | select | `none`, `open`, `short`, `spi_dead`, `over_range` | Inject `MAX31865` PT1000 RTD fault |
| `fault.zcd_lost` | toggle | `0` / `1` | Drop `H11AA1` `60 Hz` zero-cross pulse train on `P105/IRQ0` |
| `fault.ssr_stuck` | toggle | `0` / `1` | Simulate shorted heater SSR driving runaway heating |
| `fault.dry_fire` | toggle | `0` / `1` | Drain virtual boiler water mass to trigger `dT/dt` dry-fire |
| `fault.poeg` | toggle | `0` / `1` | Assert external `POEG_HV_FAULT_N` (`P100`) |
| `plant.reset` | button | -- | Reset virtual boiler to `93 C` equilibrium |
| `faults.clear` | button | -- | Clear all injected faults |

## 2. Fault Flag Bitmask Reference (`src/board/m33/safety.zig` & `src/apps/ui/schedule.zig`)

Critical mask (`hasCriticalFault`): `0x0003_63EF` (bits `0..3, 5..9, 13..14, 16..17`).
Hard-latch mask (`hasHardLatchFault`, requires wall power-cycle): bits `7, 8, 9, 16`.

| Bit | Name | Class | Summary |
| :--- | :--- | :--- | :--- |
| `0` | `rtd_open` | Critical | `PT1000` RTD open circuit (`>= 2000 Ohm` or `REFIN` fault) |
| `1` | `rtd_short` | Critical | `PT1000` RTD shorted (`<= 800 Ohm` or `RTDIN-` low) |
| `2` | `rtd_oor` | Critical | RTD reading out of valid range (`0..175 C` or high/low threshold flag) |
| `3` | `rtd_spi_fail` | Critical | `MAX31865` SPI0 transaction failed (3 consecutive reads; heater cut on tick 1) |
| `4` | `pressure_fault` | Non-fatal | `ADC_B` pressure sensor out of range / open / short (aborts shot & vents solenoid) |
| `5` | `zc_missing` | Critical | `H11AA1` zero-cross edges missing (`> 35 ms` @ 60 Hz / `> 45 ms` @ 50 Hz) |
| `6` | `zc_freq_oor` | Critical | Mains frequency outside configured `50/60 Hz` window |
| `7` | `over_temp` | Hard-Latch | Boiler exceeded `152.0 C` software cutoff (< `155 C` thermostat) or rose in cooldown |
| `8` | `dry_fire_dt_dt` | Hard-Latch | Anomalous empty-boiler `dT/dt` heating slope (`>= 2.4 C/s` for 2 s, window-averaged duty) |
| `9` | `heater_runaway` | Hard-Latch | Stuck-ON SSR heating at `0%` duty (`>= 0.6 C/s` for 3 s, active or Standby) |
| `10` | `shot_timeout` | Non-fatal | Hard shot timeout (`60-90 s`) or Brew spam/cumulative energy guard tripped |
| `11` | `power_on_brew_latched` | Interlock | Brew switch latched ON at power-up / RTC wake (cycle OFF->ON) |
| `12` | `bldc_stall` | Non-fatal | Optional BLDC pump tachometer stall detected (blocks brew/backflush) |
| `13` | `poeg_tripped` | Critical | `POEG0` hardware output shutoff active |
| `14` | `wdt_missed` | Critical | Watchdog supervisor deadline missed (`IWDT` / `TPS3823`) |
| `15` | `m85_ui_timeout` | Degraded | M85 heartbeat lost or stuck seqlock; M33 House Default (`93 C / 9 bar`) active |
| `16` | `rtd_detached` | Hard-Latch | Detached/loose RTD (`>= 80%` heater duty with `< 0.15 C/s` rise for 12 s below target) |
| `17` | `over_pressure` | Critical | Hydraulic over-pressure (`>= 13.5 bar` sustained `>= 1.5 s`, jammed OPV) |
| `18` | `power_on_steam_latched` | Interlock | Steam switch latched ON at power-up / RTC wake (cycle OFF->ON) |
| `19` | `empty_tank` | Recoverable | Empty water reservoir (`pump >= 70%` & `pressure < 0.8 bar` for 5 s; cuts pump & FF) |

## 3. Analog Front-End Scaling (`ADC_B` & `MAX31865`)

- **`MAX31865` PT1000 (`SPI0`, `P700-P703`):** Uses a `4.02 kOhm` (`0.1%`) `R_REF` resistor matching `gaggia_e24.profile.rtd_r_ref_ohm = 4020.0` and `Max31865Config.r_ref_ohm = 4020.0`. Firmware must write `CONFIG = 0xC0` (`VBIAS=1`, `AUTO_CONV=1`, plus `0x01` for `50 Hz` notch) at boot since POR default is `0x00`.
- **`P000/AN000` Pressure Transducer (`0-16 bar`, `0.5-4.5 V` on `5.0 V` rail):** Requires a `10 kOhm / 20 kOhm` (`0.6667x`) resistive divider before the `3.3 V` `ADC_B` pin (`0.333 - 3.000 V`, `410 - 3686` counts at 12-bit FS). Do NOT connect a `5 V` transducer directly to `P000/AN000`.
- **`P001/AN001` (`VREF_5V_DIV_ADC`):** Samples the `5.0 V` transducer supply rail through a `10 kOhm / 10 kOhm` (`0.50x`) divider (`~2.50 V`, `~3102` counts nominal) for ratiometric compensation (`PressureFilter.updateRatiometric()`) and `4.5 - 5.5 V` rail supervision.
- **`P002/AN002` (`BOARD_NTC`):** Samples a `10 kOhm` (`B=3950`) NTC thermistor with `10 kOhm` pull-up to `3.3 V` on the HV relay/SSR board (`evaluateBoardNtc()`, `75.0 C` over-temperature limit).

## 4. Staged Physical Bring-Up Sequence (Post-Approval Only)

1. **PE continuity & SELV-only power:** Disconnect `120/230 VAC` mains completely. Verify `< 0.1 Ohm` Protective Earth (`PE`) continuity from mains ground prong to chassis and brass boiler. Power the UI board from a current-limited bench `5 V` supply; verify `3.3 V`, display bias rails (`AVDD`/`VGH`/`VGL`), SWD connectivity via `ra8_probe` (`--target ra8d2`), and `ESP32-C6` boot:

   ```sh
   # Flash freestanding dual-core images and inspect over SWD using ra8_probe
   ra8_probe flash --target ra8d2 zig-out/bin/ra8_espresso_cpu0_m85.elf
   ra8_probe flash --target ra8d2 zig-out/bin/ra8_espresso_cpu1_m33.elf
   ra8_probe gdb --target ra8d2
   ra8_probe rtt --target ra8d2
   ```
2. **Low-voltage sensors & IPC:** Verify `MAX31865` (`R_REF = 4.02 kOhm`) ambient reading (~`22-25 C`), `AN000` zero-pressure count (~`410` through the `0.667x` divider), `AN001` 5 V divider (~`3102` counts), `AN002` board NTC (~`25 C`), dry-contact switch polarities, and `ESP1` telemetry updates at `0x2218_0000`.
3. **Interlock & watchdog dry run:**
   - Verify `TPS3823-33DBVR` datasheet behavior: when M33 stops strobing `P106` (`WDI`), `/RESET` asserts after **`0.9 - 2.5 s` (`1.6 s` typ)** for a `200 ms` pulse (`t_d`) and **auto-releases** unless externally latched. Confirm the external hardware SR latch holds `HV_EN` LOW until wall power-cycle!
   - Verify `POEG0` shutoff electrically disables all mains actuators: remember `POEG0` only disables GPT `GTIOC` timer pins (NOT plain GPIO `PODR` outputs on `P101..P104`), so confirm hardware gating via GPT `GTIOC` or external latched `HV_EN` AND-gate before connecting mains loads.
4. **Mains bring-up (behind GFCI & isolation):** Verify `H11AA1` zero-cross timing (`120 Hz` @ 60 Hz / `100 Hz` @ 50 Hz), confirm the `155 C` series bimetal thermostat and `184 C` TCO fuse are physically wired in series with the heater, verify 16 A safety relay open/close on Power rocker edges and auto-sleep, and test heating steps only with the boiler verified filled with water.
