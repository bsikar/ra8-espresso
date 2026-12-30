# `parts/` -- Virtual Gaggia Classic E24 Hardware Models

Declarative `ra8-emulator` `CustomPart` (`"espresso"`) layering simulated Gaggia Classic E24 (`SIN035R`) peripherals onto unmodified `catalog.ra8d2`.

| File | Purpose |
| :--- | :--- |
| `manifest.toml` | Declarative hardware manifest parsed by `ra8-emulator --parts-dir parts` (pinned to `bsikar/ra8-hardware` `ra8-espresso-controller/specs/pinmux.json`) |
| `board.zig` | Registers `CustomPart` `"espresso"`, binds `SPI0`, `ADC_B`, `IRQ0`, `PORT0`, `PORT1`, `GPT3 B`, `POEG0`, and exposes `1024x600` preview surface + interactive control commands |
| `espresso_plant.zig` | Virtual E24 plant wrapper coupling `src/plant/` (true `1.10 kg` brass boiler mass) to virtual SSR/TRIAC/relay actuators, `H11AA1` 120 Hz zero-cross edges, `TPS3823-33DBVR` (`1.6 s` typ timeout) watchdog, and fault injection |
| `max31865.zig` | `MAX31865ATP+` PT1000 RTD SPI0 model (`4020 Ohm` reference, POR `CONFIG = 0x00`, Callendar-Van Dusen encoding, open/short/over-range/SPI fault injection) |
| `root.zig` | Standalone host export of virtual IC models (zero `ra8-emulator` dependency) |

Interactive controls exposed in `--web` and `emu/fault_soak.zig`: `sw.power`, `sw.brew`, `sw.steam`, `fault.rtd`, `fault.pressure`, `fault.zcd_lost`, `fault.ssr_stuck`, `fault.dry_fire`, `fault.poeg`, `plant.temp_c`, `plant.reset`, and `faults.clear`. See [`docs/bringup_and_debug.md`](../docs/bringup_and_debug.md) for details.
