# `emu/` -- Dual-Core Emulation, Fault Soak & Web Preview

Runs the real compiled freestanding RA8D2 ELFs (`ra8_espresso_cpu0_m85.elf` and `ra8_espresso_cpu1_m33.elf`) on `ra8-emulator` with the virtual `espresso` `CustomPart` from `parts/`.

| File | Purpose |
| :--- | :--- |
| `e2e_boot.zig` | Boots both compiled ELFs on unmodified `catalog.ra8d2`, verifies zero SDRAM segments, strict `1,664 KiB` SRAM bound (`<= 0x221A_0000`), `ESP1` IPC mailbox init at `0x2218_0000`, CPU1 guest `SPI0`/`MAX31865` POR init + `ADC_B` + `POEG0` wiring, and `1024x600` PNG frame capture |
| `fault_soak.zig` | Executes all 7 safety fault-injection scenarios (`SIL fault 1` through `SIL fault 7`) directly on the compiled CPU0 + CPU1 ELFs: RTD open/short, lost ZCD, stuck-ON SSR runaway, IEC 60335-1 power-on latched Brew, empty-boiler dry-fire (`1.10 kg` true brass mass) during `6:15 AM` RTC wake, M33 hang `TPS3823-33DBVR` (`1.6 s` typ) `HV_EN` kill, and M85 UI stall House Default fallback |
| `web_main.zig` | Serves live `1024x600` `ER-TFT070-6` `--web` preview (auto-loading both CPU0 and CPU1 ELFs when built) and MCP servers (stdio default and `--mcp-http`) via `ra8.web` and `ra8.mcp` |
| `root.zig` | Aggregates emulator test suites for `zig build test-emu -Dwith-emu=true` |

## Commands

```sh
zig build test-emu -Dwith-emu=true --summary all
zig build web -Dwith-emu=true
zig build mcp -Dwith-emu=true
zig build mcp-http -Dwith-emu=true
```
