# ra8-espresso

[![ci](https://img.shields.io/github/actions/workflow/status/bsikar/ra8-espresso/ci.yml?branch=main&label=ci)](https://github.com/bsikar/ra8-espresso/actions/workflows/ci.yml)
![Zig 0.17.0](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
![RA8D2 (CM85+CM33)](https://img.shields.io/badge/RA8D2-CM85%2BCM33-informational)
[![EIL: ra8-emulator](https://img.shields.io/badge/EIL-ra8--emulator-blueviolet)](https://github.com/bsikar/ra8-emulator)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Pure-Zig dual-core **Renesas RA8D2** firmware and software simulator for the **Gaggia Classic E24 (`SIN035R`)** espresso machine. Fits strictly in on-chip memory (`1,664 KiB` SRAM with display framebuffer at `0x2205_0000`, `1 MiB` MRAM, zero external SDRAM). Companion schematics, `ngspice` benches, and enclosure CAD live in [`bsikar/ra8-hardware`](https://github.com/bsikar/ra8-hardware/tree/main/ra8-espresso).

> **Safety notice:** Experimental, uncertified firmware targeting `120 V~ / 60 Hz` North American machines only (not `230 V / 50 Hz`). Espresso boilers involve lethal mains voltage, pressurized steam, and scald hazards -- preserve chassis PE grounding and independent hardware thermal cutoffs (`155 C` bimetal thermostat, `184 C` TCO fuse). See [`docs/safety_invariants.md`](docs/safety_invariants.md).

## Architecture

<img src="docs/architecture.svg" alt="ra8-espresso dual-core RA8D2 architecture: Cortex-M85 UI, network/OTA, and BLE scale stack; shared-SRAM IPC; Cortex-M33 60 Hz AC control and safety interlocks; Gaggia Classic E24 virtual twin in parts/ and emu/" width="100%">

| Path | Role |
| :--- | :--- |
| `src/main.zig`, `src/cpu1_main.zig` | Cortex-M85 UI/IPC entry point (`cpu0`) and Cortex-M33 real-time AC control/safety core (`cpu1`) |
| [`src/board/`](src/board/README.md) | RA8D2 memory map, linker scripts, `gaggia_e24` machine constants, and `m33/` safety/control drivers |
| `src/apps/ui/`, `src/net/`, `src/ble/` | `1024x600` `ER-TFT070-6` dashboard, ESP32-C6 HTTP/WS/MQTT/OTA modules, and BLE scale Brew-by-Weight |
| `src/plant/`, [`parts/`](parts/README.md), [`emu/`](emu/README.md) | Gaggia E24 physics model, virtual IC models, compiled-ELF E2E/fault-soak suites, `--web` UI, and MCP server |
| `tests/`, `tools/`, `verify.zon` | Host unit/E2E suites, hygiene/parity gate (`tools/check_espresso_hygiene.py`), and EIL verification contract |

See [`docs/architecture.md`](docs/architecture.md) for the memory map and hardware spec, [`docs/safety_invariants.md`](docs/safety_invariants.md) for thermal and electrical safety layers, and [`docs/bringup_and_debug.md`](docs/bringup_and_debug.md) for bring-up and debugging.

## Building & Testing

Requires **Zig 0.17.0** and Python 3:

```sh
# Format check, host unit/E2E tests, and freestanding M85 + M33 ELFs
zig build fmt-check
zig build test --summary all
zig build freestanding --summary all

# Repo hygiene and contract parity gate
python3 tools/check_espresso_hygiene.py --root .

# Compiled-ELF boot & 7-scenario fault-injection suite on ra8-emulator
zig build test-emu -Dwith-emu=true --summary all

# Live 1024x600 web simulator or MCP server (stdio / HTTP)
zig build web -Dwith-emu=true
zig build mcp -Dwith-emu=true
zig build mcp-http -Dwith-emu=true
```

## License

MIT. See [`LICENSE`](LICENSE).
