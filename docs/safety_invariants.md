# Safety Invariants (`ra8-espresso`)

## 1. Layered Thermal Protection Hierarchy (Gaggia Classic E24 `SIN035R`)

Every software and hardware thermal limit obeys a strict monotonic hierarchy enforced at compile time in `src/board/gaggia_e24.zig`:

| Layer | Threshold | Mechanism |
| :--- | :--- | :--- |
| Default Brew Setpoint | `93.0 C` | PID + pump-coupled cold-water inlet enthalpy feedforward |
| Brew Mode Ceiling | `105.0 C` | Software brew controller clamp |
| DreamSteam Band | `145.0 - 150.0 C` | Software steam PID + micro-pulse pump replenishment |
| Software Hard Cutoff | `152.0 C` | CPU1 M33 immediate SSR de-energize + latched fault + 16 A relay open |
| Hardware Series Thermostat | `155.0 C` | Shades 155 C mechanical bimetal thermostat in series with heater |
| Thermal Cutoff Fuse (TCO) | `184.0 C` | Non-resettable one-shot thermal fuse on boiler body |

## 2. Mains & Actuator Modulation Invariants

- **Full-Cycle Zero-Cross Switching:** Both the `1,350 W` (`11.25 A` @ `120 V / 60 Hz`) heater SSR and `ULKA EX5/EP5` pump PSM run on complete `16.67 ms` AC cycles via first-order Bresenham / sigma-delta modulation, eliminating half-wave DC offset on resistive heater loads.
- **IEC 60335-1 Switch Arming:** Power-on latched Brew switches are rejected until physically cycled `OFF -> ON`, preventing unexpected pressurized water or steam discharge on power restoration.
- **Dry-Fire Protection:** Loss of boiler water mass reduces thermal capacitance and produces a `> 1.8x` spike in `dT/dt` at full heater power; CPU1 detects anomalous thermal slope and trips the heater latch and 16 A relay before boiler damage.
- **Hard Shot Timeout:** Any active brew shot terminates automatically at `60 s`.
- **Hydraulic Over-Pressure Relief:** The installed Shades 9-bar OPV (`8.85 bar` crack) caps blind-basket pressure near `9.0 bar`; closing the 3-way solenoid vents group pressure below `0.5 bar` within `350 ms`.

## 3. Freestanding Linker & Runtime Invariants

- **Zero Dynamic Heap:** Linker scripts (`src/board/linker_scripts.zig`) are comptime-verified to forbid `.heap`, `end`, and `_end` symbols.
- **Zero External SDRAM:** Any `SDRAM` reference in linker scripts, memory map, or built ELF load segments fails compilation or `emu/e2e_boot.zig`.
- **Symmetric OTA Bank Bound:** `src/net/ota_dualchip.zig` caps `max_ra8_image_bytes` at `448 KiB`, strictly matching `MRAM_APP_SLOT_A/B` so an update cannot overflow into `MRAM_CPU1_SAFETY` (`0x020F_0000`).
- **Independent Watchdog & POEG:** `verify.zon` enforces zero MPU/SAU/bus/ECC/POEG/WDT/IWDT violations in EIL and HIL verification; CPU1 hang trips `IWDT` / `POEG0` / external `TPS3823` `HV_EN` kill in `< 200 ms`.

## 4. Verified Fault-Injection Scenarios (`emu/fault_soak.zig`)

1. Open and shorted `PT1000` RTD mid-shot -> safe state + `POEG0` shutoff.
2. Lost `60 Hz` AC zero-cross signal -> safe state + `POEG0` shutoff.
3. Stuck-ON heater TRIAC/SSR thermal runaway -> `dT/dt` trip + 16 A safety relay open below `155 C`.
4. Power-on latched Brew switch -> rejected per IEC 60335-1 until cycled `OFF -> ON`.
5. Dry-fire empty boiler during unattended `6:15 AM` RTC wake -> `dT/dt` trip + relay open.
6. M33 hang -> `IWDT` / `POEG0` / external `TPS3823` `HV_EN` kill in `< 200 ms`.
7. M85 UI stall -> M33 completes physical-switch House Default fallback shot safely.
