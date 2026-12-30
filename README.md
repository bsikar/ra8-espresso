# ra8-espresso-controller

[![ci](https://img.shields.io/github/actions/workflow/status/bsikar/ra8-espresso-controller/ci.yml?branch=main&label=ci)](https://github.com/bsikar/ra8-espresso-controller/actions/workflows/ci.yml)
![Zig 0.17.0](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
![RA8D2 (CM85+CM33)](https://img.shields.io/badge/RA8D2-CM85%2BCM33-informational)
[![EIL: ra8-emulator](https://img.shields.io/badge/EIL-ra8--emulator-blueviolet)](https://github.com/bsikar/ra8-emulator)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Dual-core Zig **Renesas RA8D2** firmware and software simulator for the **Gaggia Classic E24 (`SIN035R`)** espresso machine. Fits strictly in on-chip memory (`1,664 KiB` SRAM with display framebuffer at `0x2205_0000`, `1 MiB` MRAM, zero external SDRAM). Companion schematics, `ngspice` benches, and enclosure CAD live in [`bsikar/ra8-hardware`](https://github.com/bsikar/ra8-hardware/tree/main/ra8-espresso-controller).

> **Safety notice:** Experimental, uncertified firmware targeting `120 V~ / 60 Hz` North American machines only (not `230 V / 50 Hz`). Espresso boilers involve lethal mains voltage, pressurized steam, and scald hazards -- preserve chassis PE grounding and independent hardware thermal cutoffs (`155 C` bimetal thermostat, `184 C` TCO fuse). See [`docs/safety_invariants.md`](docs/safety_invariants.md).

## Architecture

<img src="docs/architecture.svg" alt="ra8-espresso-controller dual-core RA8D2 architecture: Cortex-M85 UI, network/OTA, and BLE scale stack; shared-SRAM IPC; Cortex-M33 60 Hz AC control and safety interlocks; Gaggia Classic E24 virtual twin in parts/ and emu/" width="100%">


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

Part of the [RA8 ecosystem](https://github.com/search?q=user%3Absikar+topic%3Ara8&type=repositories).

## License

MIT. See [`LICENSE`](LICENSE).
