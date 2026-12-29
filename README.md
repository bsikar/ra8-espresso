# ra8-espresso

[![ci](https://img.shields.io/github/actions/workflow/status/bsikar/ra8-espresso/ci.yml?branch=main&label=ci)](https://github.com/bsikar/ra8-espresso/actions/workflows/ci.yml)
![Zig 0.17.0](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
![RA8D2 (CM85+CM33)](https://img.shields.io/badge/RA8D2-CM85%2BCM33-informational)
[![EIL: ra8-emulator](https://img.shields.io/badge/EIL-ra8--emulator-blueviolet)](https://github.com/bsikar/ra8-emulator)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Pure-Zig dual-core **Renesas RA8D2** firmware and software simulator for the **Gaggia Classic E24 (`SIN035R`)** espresso machine.

The repository includes the full control and UI firmware (`src/`), a pure-Zig physics model of the boiler/pump/hydraulics (`src/plant/`), virtual IC and machine models (`parts/`), and an automated fault-injection suite (`emu/`) that runs the compiled RA8D2 ELFs on [bsikar/ra8-emulator](https://github.com/bsikar/ra8-emulator) before any hardware is powered or purchased. Companion schematics, `ngspice` benches, specs, and Build123d enclosures live in [bsikar/ra8-hardware](https://github.com/bsikar/ra8-hardware/tree/main/ra8-espresso) under `ra8-espresso/`.

## Architecture

<img src="docs/architecture.svg" alt="Dual-core RA8D2 architecture: Cortex-M85 running the ER-TFT070-6 UI, ESP32-C6 network/OTA stack, and BLE scale BBW client; lock-free ESP1 shared-SRAM IPC at 0x2218_0000; Cortex-M33 running zero-heap 60 Hz AC control and safety interlocks; and the Gaggia Classic E24 software simulator in parts/ and emu/" width="100%">

| Path | Role |
| :--- | :--- |
| `src/main.zig` | Cortex-M85 (`cpu0`, MRAM `0x0201_0000`) entry point for the `1024x600` `ER-TFT070-6` dashboard, crashlog, and IPC client |
| `src/cpu1_main.zig` | Cortex-M33 (`cpu1`, MRAM `0x020F_0000`) zero-heap 60 Hz AC control, safety interlocks, and bare-metal MMIO drivers |
| [`src/board/`](src/board/README.md) | RA8D2 memory map, linker contract/scripts, Gaggia E24 machine profile, and `m33/` safety/control modules |
| `src/plant/` | Pure-Zig Gaggia E24 thermohydraulic plant (`108 mL` brass boiler, `ULKA` 60 Hz PSM, 9-bar OPV, puck model, 5 canonical profiles) |
| `src/apps/ui/` | `1024x600` `ER-TFT070-6` `GLCDC` + `DRW` UI (CLUT8 double-buffered or RGB565 single-buffered + dirty-rect VSYNC, live shot curves, schedules, Auto-Backflush) |
| `src/net/` | Zero-heap HTTP/1.1 SPA + REST, RFC 6455 WebSocket (`20 Hz` telemetry), MQTT / Home Assistant discovery, SNTPv4 + POSIX DST -> RTC, and dual-chip `fw_ota` |
| `src/ble/` | BLE 5.3 GATT Client adapters for Bookoo, Decent, and Acaia scales with predictive Brew-by-Weight stop and unconditional no-scale fallback |
| [`parts/`](parts/README.md) | Declarative virtual hardware manifest (`parts/manifest.toml`) and `CustomPart` IC models (`MAX31865`, `ADC_B` pressure, `H11AA1` ZCD, `TPS3823`, switches, `ER-TFT070-6`) |
| [`emu/`](emu/README.md) | Compiled-ELF dual-core E2E boot test, 7-scenario safety fault-soak suite, live `--web` preview, and `--mcp` / `--mcp-http` server |
| `tests/` | Host unit and end-to-end suites covering plant physics, M33 safety, UI dashboard, BLE BBW, and HTTP/MQTT/NTP/OTA |
| `tools/` | `check_espresso_hygiene.py` ASCII, SPDX, stale-constant, and cross-file contract parity gate (with `--selftest`) |
| `docs/` | [`architecture.md`](docs/architecture.md), [`safety_invariants.md`](docs/safety_invariants.md), [`bringup_and_debug.md`](docs/bringup_and_debug.md), and [`architecture.svg`](docs/architecture.svg) |
| `verify.zon` | Unified EIL/HIL verification contract declaring zero MPU/SAU/bus/ECC/POEG/WDT/IWDT violations and 7 fault scenarios |

## Target Hardware & Machine Profile (`gaggia_e24`)

Single-source constants are compile-time verified in `src/board/gaggia_e24.zig`:

| Subsystem | Specification |
| :--- | :--- |
| **MCU** | Renesas RA8D2 (Cortex-M85 `1 GHz` + Cortex-M33 `250 MHz`), **zero external SDRAM** |
| **Display** | EastRising `ER-TFT070-6` (`7.0"`, `1024x600` Parallel RGB + CTP) |
| **Wireless** | `ESP32-C6` (Wi-Fi 6 + BLE 5.3) behind plastic rear RF cap outside the steel chassis |
| **Machine** | Gaggia Classic E24 (`SIN035R`, North America `120 V~ / 60 Hz / 1,350 W`, `11.25 A`, `16.67 ms` full cycle) |
| **Boiler & Pump** | `108 mL` lead-free brass boiler (`1.10 kg`), stock `ULKA EX5/EP5` 60 Hz pump (full-cycle Bresenham PSM) |
| **Hydraulics** | Shades 9-bar OPV (`8.85 bar` crack), 3-way brew solenoid |
| **Hardware Safety** | Shades `155 C` bimetal thermostat in series with heater + `184 C` non-resettable TCO thermal fuse |
| **Companion Hardware** | [`bsikar/ra8-hardware/tree/main/ra8-espresso`](https://github.com/bsikar/ra8-hardware/tree/main/ra8-espresso) (KiCad 10 schematics, 5 `ngspice` benches, Build123d enclosure, specs) |

## On-Chip Memory Layout (Zero External SDRAM)

All runtime code, framebuffers, IPC, and stacks fit strictly inside RA8D2 on-chip memory (`src/board/linker_contract.zig` & `src/board/memory_map.zig`):

| Region | Base | Size | Owner | Purpose |
| :--- | :--- | :--- | :--- | :--- |
| `ITCM` | `0x0000_0000` | `64 KiB` | CPU0 M85 | Fast ISR code |
| `DTCM` | `0x2000_0000` | `64 KiB` | CPU0 M85 | Hot data + `32 KiB` M85 stack |
| `MRAM_BOOTLOADER` | `0x0200_0000` | `64 KiB` | Bootloader | MCUboot verified boot |
| `MRAM_APP_SLOT_A` | `0x0201_0000` | `448 KiB` | CPU0 M85 | Active `fw_ota` slot A |
| `MRAM_APP_SLOT_B` | `0x0208_0000` | `448 KiB` | CPU0 M85 | Symmetric `fw_ota` slot B (`max_ra8_image_bytes`) |
| `MRAM_CPU1_SAFETY` | `0x020F_0000` | `64 KiB` | CPU1 M33 | Deterministic AC control & safety image |
| `SRAM_CPU0_OS` | `0x2200_0000` | `320 KiB - 256 B` | CPU0 M85 | OS, UI state, networking, telemetry |
| `NOINIT_CRASHLOG` | `0x2204_FF00` | `256 B` | CPU0 M85 | Warm-reset crashlog |
| `SRAM_DISPLAY_FB` | `0x2205_0000` | `1,216 KiB` | CPU0 M85 | `1024x600` CLUT8 double or RGB565 single surface (`1,228,800 B`) |
| `SRAM_IPC` | `0x2218_0000` | `64 KiB` | Shared | Lock-free `ESP1` v1 seqlock mailbox (`152 B`) |
| `SRAM_CPU1` | `0x2219_0000` | `64 KiB` | CPU1 M33 | Safety core RAM + stack |

Total contiguous system SRAM: **`1,664 KiB`** (`0x2200_0000..0x221A_0000`). External SDRAM is forbidden at compile time and verified absent in every built ELF.

## Safety Architecture

Thermal, electrical, hydraulic, and software interlocks are layered monotonically so no single software bug or sensor failure can overheat the boiler. See [`docs/safety_invariants.md`](docs/safety_invariants.md) and [`docs/bringup_and_debug.md`](docs/bringup_and_debug.md) for full details.

| Layer | Limit / Mechanism | Action |
| :--- | :--- | :--- |
| Brew setpoint / ceiling | `93.0 C` default / `105.0 C` max | PID + pump-coupled cold-water enthalpy feedforward |
| DreamSteam band | `145.0 - 150.0 C` | Steam PID + micro-pulse pump replenishment |
| Software cutoff (M33) | `152.0 C`, `dT/dt` dry-fire, `60 s` shot cap | SSR/pump off, `POEG0` shutoff, 16 A safety relay open |
| Watchdog chain | `IWDT` + `POEG0` + external `TPS3823` | Hardware `HV_EN` kill in `< 200 ms` on M33 hang |
| Mechanical thermostat | `155.0 C` Shades bimetal in series | Cuts heater mains independently of MCU |
| Thermal cutoff fuse | `184.0 C` one-shot TCO | Permanent mechanical open on boiler body |

## Building, Testing & Emulation

Requires **Zig 0.17.0** (and Python 3 for the hygiene gate):

```sh
# Check formatting and run all host unit & E2E tests
zig build fmt-check
zig build test --summary all

# Build freestanding RA8D2 Cortex-M85 & Cortex-M33 ELFs + net/ble M85 object checks
zig build freestanding --summary all

# Run repo hygiene, ASCII, SPDX, and cross-file contract parity checks
python3 tools/check_espresso_hygiene.py --selftest
python3 tools/check_espresso_hygiene.py --root .

# Run compiled-ELF boot test & all 7 fault-injection safety scenarios on ra8-emulator
zig build test-emu -Dwith-emu=true --summary all

# Launch live 1024x600 ER-TFT070-6 web simulator or MCP server
zig build web -Dwith-emu=true
zig build mcp -Dwith-emu=true
zig build mcp-http -Dwith-emu=true
```

Default branch for pull requests is `dev` (`main` fast-forwards from verified `dev`).

## License

MIT. See [`LICENSE`](LICENSE).
