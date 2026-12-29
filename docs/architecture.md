# ra8-espresso Architecture

`bsikar/ra8-espresso` is a dual-core freestanding Zig (`0.17.0`) firmware stack and software simulator targeting the Renesas **RA8D2** for precision espresso control, starting with the **Gaggia Classic E24 (`SIN035R`, `120 V~ / 60 Hz / 1,350 W`)**.

For the visual block diagram, see [`docs/architecture.svg`](architecture.svg).

## Dual-Core Split (RA8D2, Zero External SDRAM)

- **CPU0 (Cortex-M85 @ 1 GHz, `src/main.zig`):** `1024x600` `ER-TFT070-6` touchscreen dashboard (`GLCDC` + `DRW`), live shot telemetry, profile and schedule editor, `ESP32-C6` network/OTA stack (`src/net/`), BLE 5.3 scale GATT client and Brew-by-Weight (`src/ble/`), and warm-reset crashlog.
- **CPU1 (Cortex-M33 @ 250 MHz, `src/cpu1_main.zig`):** Physically isolated, zero-heap deterministic 60 Hz AC control and safety core. Owns `H11AA1` zero-cross full-cycle Bresenham SSR modulation, `ULKA EX5/EP5` pump PSM, `MAX31865` PT1000 RTD (`SPI0`), `ADC_B` ratiometric pressure, IEC 60335-1 edge-armed dry-contact switches, `VBATT` RTC wake schedules, 16 A safety relay control, `POEG0`/`IWDT`/`TPS3823` watchdogs, and House Default fallback if CPU0 stalls.

## Memory Map (`src/board/memory_map.zig` & `src/board/linker_contract.zig`)

All runtime buffers fit strictly inside the RA8D2's **1,664 KiB contiguous on-chip SRAM** (`0x2200_0000..0x221A_0000`) and **1 MiB on-chip MRAM** (`0x0200_0000..0x0210_0000`) -- **zero external SDRAM** is used or permitted by the linker contract:

| Region | Base | Size | Owner | Purpose |
| :--- | :--- | :--- | :--- | :--- |
| `ITCM` | `0x0000_0000` | `64 KiB` | CPU0 M85 | Fast ISR code |
| `DTCM` | `0x2000_0000` | `64 KiB` | CPU0 M85 | Hot data + `32 KiB` M85 stack |
| `MRAM_BOOTLOADER` | `0x0200_0000` | `64 KiB` | Bootloader | MCUboot verified boot |
| `MRAM_APP_SLOT_A` | `0x0201_0000` | `448 KiB` | CPU0 M85 | Active `fw_ota` slot A |
| `MRAM_APP_SLOT_B` | `0x0208_0000` | `448 KiB` | CPU0 M85 | Symmetric `fw_ota` slot B |
| `MRAM_CPU1_SAFETY` | `0x020F_0000` | `64 KiB` | CPU1 M33 | Deterministic AC control & safety image |
| `SRAM_CPU0_OS` | `0x2200_0000` | `320 KiB - 256 B` | CPU0 M85 | OS, UI state, networking, telemetry |
| `NOINIT_CRASHLOG` | `0x2204_FF00` | `256 B` | CPU0 M85 | Warm-reset crashlog |
| `SRAM_DISPLAY_FB` | `0x2205_0000` | `1,216 KiB` | CPU0 M85 | On-chip `1024x600` framebuffer (`1,228,800 B`) |
| `SRAM_IPC` | `0x2218_0000` | `64 KiB` | Shared | Lock-free CPU0 <-> CPU1 `ESP1` IPC mailbox |
| `SRAM_CPU1` | `0x2219_0000` | `64 KiB` | CPU1 M33 | Safety core RAM + stack |

## Shared-SRAM IPC Mailbox (`ESP1` v1 @ `0x2218_0000`)

CPU0 (`src/apps/ui/schedule.zig`) and CPU1 (`src/board/m33/ipc.zig`) share a byte-identical **152-byte** `extern struct` placed in `.ipc_mailbox` inside `SRAM_IPC` (`0x2218_0000`):

- **Single-writer ownership:** `header` (`16 B`), `telemetry` (`64 B`), and `ack` (`8 B`) are written only by M33; `command` (`64 B`) is written only by M85.
- **Lock-free concurrency:** Both `telemetry` and `command` use a seqlock (`seq` odd = write in progress, even = consistent snapshot). Torn reads are discarded cleanly without blocking M33's 60 Hz AC control loop.
- **Compile-time parity:** Both `src/main.zig` and `src/cpu1_main.zig` tests assert exact agreement with `board.linker_contract.ipc_mailbox_base` (`0x2218_0000`).

## Subsystems

- **Pure-Zig Plant (`src/plant/`):** Freestanding-safe, zero-heap thermohydraulic model (`plant_params.zig`, `espresso_plant_core.zig`, `control_laws.zig`, `profiles.zig`) running at 60 Hz (`16.667 ms` full cycle with 4x hydraulic sub-stepping). Validates 5 canonical profiles: **9-bar Flat**, **Blooming**, **Londinium**, **Turbo**, and **DreamSteam** (`93 C -> 145-150 C`).
- **Display UI (`src/apps/ui/`):** Zero-SDRAM `1024x600` `ER-TFT070-6` dashboard supporting both double-buffered 8-bit `GLCDC` CLUT (`.clut8_double`, `1,228,800 B`) and single-buffered RGB565 with VSYNC dirty-rectangle coalescing (`.rgb565_single`, `1,228,800 B`). Includes Home/Ready, Live Shot (`10-20 Hz` curves), Profile/Schedule editor, Auto-Backflush, touch, and rotary input.
- **Networking & Dual-Chip OTA (`src/net/`):** Zero-heap HTTP/1.1 embedded SPA + REST API, RFC 6455 WebSocket telemetry stream, MQTT with Home Assistant auto-discovery, SNTPv4 with POSIX TZ/DST rules persisted via CRC-32 `MramRtcSyncRecord`, and dual-chip OTA (`Ra8OtaManager` enforcing `max_ra8_image_bytes = 448 KiB` matching `MRAM_APP_SLOT_A/B`, plus chunked `C6CoprocessorOta` with hardware recovery fallback).
- **BLE 5.3 Scales & BBW (`src/ble/`):** Zero-heap GATT Client over `ESP32-C6` HCI frames with modular adapters for Bookoo, Decent, and Acaia scales, predictive drip-stop Brew-by-Weight control, auto-reconnect, and unconditional no-scale fallback.
- **Virtual Hardware & SIL (`parts/`, `emu/`):** Declarative `CustomPart` `"espresso"` layered on unmodified `catalog.ra8d2` in `ra8-emulator`, exercising the real compiled M85 and M33 ELFs across boot, sensor/actuator MMIO, `--web` visual preview, `--mcp` / `--mcp-http`, and 7 fault-injection safety scenarios.
