# `src/board/` -- RA8D2 Board Support & M33 Safety Core

Board-level memory contracts, machine ratings, linker scripts, and the isolated Cortex-M33 (`cpu1`) safety/control stack.

| File / Directory | Purpose |
| :--- | :--- |
| `memory_map.zig` | RA8D2 on-chip TCM, MRAM, and `1,664 KiB` SRAM map (`has_external_sdram = false`) |
| `linker_contract.zig` | Comptime-verified partition table (`MRAM_APP_SLOT_A/B = 448 KiB`, `SRAM_DISPLAY_FB = 1,216 KiB`, `SRAM_IPC @ 0x2218_0000`) |
| `linker_scripts.zig` | Generates `ra8d2_cpu0_m85.ld` and `ra8d2_cpu1_m33.ld` from `linker_contract.zig` (forbids `.heap`, `end`, `_end`, `SDRAM`) |
| `gaggia_e24.zig` | Canonical Gaggia Classic E24 (`SIN035R`) electrical, hydraulic, and monotonic thermal safety profile |
| `m33/ac_zero_cross.zig` | `H11AA1` 120 Hz zero-cross tracker and full-cycle Bresenham SSR / `ULKA` pump PSM modulator |
| `m33/ipc.zig` | Lock-free `ESP1` v1 seqlock `SharedMailbox` (`152 B` @ `0x2218_0000`) |
| `m33/pid.zig` | Zero-heap PID + pump-coupled cold-water enthalpy feedforward controller |
| `m33/ra8d2_hw.zig` | Bare-metal RA8D2 MMIO helpers (`PORT0`/`PORT1`/`PORT7`, `SPI0`, `ADC_B`, `POEG0`, `IWDT`, `RTC`, `SysTick`) |
| `m33/rtc_schedule.zig` | `VBATT` RTC wake-on-schedule engine and CRC-32 `MramScheduleRecord` |
| `m33/safety.zig` | Over-temp (`152 C`), `dT/dt` dry-fire, runaway, `60 s` shot cap, and watchdog supervisor |
| `m33/sensors.zig` | `MAX31865` PT1000 Callendar-Van Dusen decoder and `ADC_B` ratiometric pressure converter |
| `m33/switches.zig` | Debounced Brew/Steam/Power dry-contact inputs with IEC 60335-1 power-on latch rejection |
| `m33/root.zig` | Integrated zero-heap `EspressoM33Controller` orchestrating all CPU1 safety and control loops |
