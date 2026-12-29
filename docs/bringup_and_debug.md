# Bring-Up & Debug Guide (`ra8-espresso`)

This guide covers virtual debugging with `ra8-emulator` and the staged safety sequence for future physical hardware bring-up.

> **Procurement Gate:** Physical hardware purchasing remains locked (`purchasing_authorized: false`) in `bsikar/ra8-hardware` (`ra8-espresso/docs/bringup_and_validation_plan.md`). Complete all virtual checks before ordering or energizing mains hardware.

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
| `sw.power` | toggle | `0` / `1` | Toggle main dry-contact Power rocker (`P006`, active-low) |
| `sw.brew` | toggle | `0` / `1` | Toggle Brew rocker (`P004`, active-low, IEC 60335-1 edge-armed) |
| `sw.steam` | toggle | `0` / `1` | Toggle Steam rocker (`P005`, active-low) |
| `fault.rtd` | select | `none`, `open`, `short`, `spi_dead`, `over_range` | Inject `MAX31865` PT1000 RTD fault |
| `fault.zcd_lost` | toggle | `0` / `1` | Drop `H11AA1` `60 Hz` zero-cross pulse train on `P105/IRQ0` |
| `fault.ssr_stuck` | toggle | `0` / `1` | Simulate shorted heater SSR driving runaway heating |
| `fault.dry_fire` | toggle | `0` / `1` | Drain virtual boiler water mass to trigger `dT/dt` dry-fire |
| `fault.poeg` | toggle | `0` / `1` | Assert external `POEG_HV_FAULT_N` (`P100`) |
| `plant.reset` | button | -- | Reset virtual boiler to `93 C` equilibrium |
| `faults.clear` | button | -- | Clear all injected faults |

## 2. Fault Flag Bitmask Reference (`src/apps/ui/schedule.zig`)

| Bit | Name | Summary |
| :--- | :--- | :--- |
| `0` | `rtd_open` | `PT1000` RTD open circuit |
| `1` | `rtd_short` | `PT1000` RTD shorted |
| `2` | `rtd_oor` | RTD reading out of valid range |
| `3` | `rtd_spi_fail` | `MAX31865` SPI0 transaction failed |
| `4` | `pressure_fault` | `ADC_B` pressure sensor out of range / open / short |
| `5` | `zc_missing` | `H11AA1` zero-cross edges missing |
| `6` | `zc_freq_oor` | Mains frequency outside `60 Hz` window |
| `7` | `over_temp` | Boiler exceeded `152.0 C` software cutoff |
| `8` | `dry_fire_dt_dt` | Anomalous empty-boiler `dT/dt` heating slope |
| `9` | `heater_runaway` | Sustained heating mismatch / stuck-ON SSR |
| `10` | `shot_timeout` | `60 s` hard brew shot timeout reached |
| `11` | `power_on_brew_latched` | Brew switch latched ON at power-up (cycle OFF->ON) |
| `12` | `bldc_stall` | Optional BLDC pump stall detected |
| `13` | `poeg_tripped` | `POEG0` hardware output shutoff active |
| `14` | `wdt_missed` | Watchdog refresh missed (`IWDT` / `TPS3823`) |
| `15` | `m85_ui_timeout` | Degraded mode: M85 heartbeat lost, M33 House Default active |

## 3. Staged Physical Bring-Up Sequence (Post-Approval Only)

1. **SELV-only power:** Disconnect `120 VAC` mains completely. Power the UI board from bench `5 V` current-limited supply; verify `3.3 V`, display bias rails (`AVDD`/`VGH`/`VGL`), SWD connectivity, and `ESP32-C6` boot.
2. **Low-voltage sensors & IPC:** Verify `MAX31865` ambient reading (~`22-25 C`), `ADC_B` zero-pressure count (~`410`), dry-contact switch polarities, and `ESP1` telemetry updates at `0x2218_0000`.
3. **Interlock & watchdog dry run:** Confirm `TPS3823` drops `HV_EN` within `< 200 ms` when M33 stops strobing `P106`, and confirm `POEG0` forces all actuator pins safe.
4. **Mains bring-up (behind GFCI & isolation):** Verify `H11AA1` `120 Hz` zero-cross timing, keep Shades `155 C` series thermostat and `184 C` TCO fuse physically wired, verify 16 A safety relay open/close on standby/wake, and test heating steps with boiler verified filled with water.
