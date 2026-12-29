# RA8-Espresso Architecture

`bsikar/ra8-espresso` is a dual-core freestanding Zig (`0.17.0`) firmware stack targeting the Renesas **RA8D2** (`ek-ra8d2`) for precision espresso machine control, starting with the **Gaggia Classic E24 (`SIN035R`)**.

## Dual-Core Split (RA8D2, ZERO External SDRAM)

- **CPU0 (Cortex-M85):** OS services, profile scheduler, touchscreen UI (backed by on-chip SRAM display framebuffers), telemetry, and `fw_ota` A/B firmware updates.
- **CPU1 (Cortex-M33):** Deterministic 60 Hz AC control & safety core. Owns zero-cross full-cycle Bresenham SSR modulation, ULKA EX5/EP5 pump PSM, RTD/pressure acquisition, and hardware/software thermal interlocks.

## Memory Map (`src/board/memory_map.zig` & `linker_contract.zig`)

All runtime buffers fit strictly inside the RA8D2's **1,664 KiB on-chip SRAM** and **1 MiB on-chip MRAM** â€” **zero external SDRAM** is used or permitted by the linker contract:

| Region | Base | Size | Owner | Purpose |
| :--- | :--- | :--- | :--- | :--- |
| `ITCM` | `0x0000_0000` | 64 KiB | CPU0 M85 | Fast ISR code |
| `DTCM` | `0x2000_0000` | 64 KiB | CPU0 M85 | Hot data + 32 KiB M85 stack |
| `MRAM_BOOTLOADER` | `0x0200_0000` | 64 KiB | Bootloader | MCUboot verified boot |
| `MRAM_APP_SLOT_A` | `0x0201_0000` | 448 KiB | CPU0 M85 | Active `fw_ota` slot A |
| `MRAM_APP_SLOT_B` | `0x0208_0000` | 448 KiB | CPU0 M85 | Symmetric `fw_ota` slot B |
| `MRAM_CPU1_SAFETY` | `0x020F_0000` | 64 KiB | CPU1 M33 | Deterministic AC control/safety image |
| `SRAM_CPU0_OS` | `0x2200_0000` | 1024 KiB - 256 B | CPU0 M85 | OS, UI, telemetry |
| `NOINIT_CRASHLOG` | `0x220F_FF00` | 256 B | CPU0 M85 | Warm-reset crashlog |
| `SRAM_DISPLAY_FB` | `0x2210_0000` | 896 KiB | CPU0 M85 | On-chip display framebuffer |
| `SRAM_IPC` | `0x2218_0000` | 64 KiB | Shared | Lock-free CPU0 <-> CPU1 IPC mailbox |
| `SRAM_CPU1` | `0x2219_0000` | 64 KiB | CPU1 M33 | Safety core RAM + 8 KiB stack |

## Pure-Zig Plant & Control Core (`src/plant/`)

The plant model (`plant_params.zig`, `espresso_plant_core.zig`, `control_laws.zig`, `profiles.zig`) is 100% pure Zig, freestanding-safe, zero-heap, and deterministic at 60 Hz (`16.667 ms` full-cycle resolution with 4x hydraulic sub-stepping). It validates five canonical profiles:

1. **9-bar Flat**
2. **Blooming**
3. **Londinium**
4. **Turbo**
5. **DreamSteam** (`93 C -> 145-150 C` dry steam with micro-pulse replenishment)
