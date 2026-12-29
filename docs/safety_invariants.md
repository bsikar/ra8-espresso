# Safety Invariants (`ra8-espresso`)

## 1. Layered Thermal Protection Hierarchy (Gaggia Classic E24 `SIN035R`)

Every software and hardware thermal limit obeys a strict monotonic hierarchy enforced at compile time in `src/board/gaggia_e24.zig`:

| Layer | Threshold | Mechanism |
| :--- | :--- | :--- |
| Default Brew Setpoint | `93.0 C` | PID + pump-coupled cold-water inlet enthalpy feedforward |
| Brew Mode Ceiling | `105.0 C` | Software brew controller clamp |
| DreamSteam Band | `145.0 - 150.0 C` | Software steam PID + micro-pulse pump replenishment |
| Software Hard Cutoff | `152.0 C` | CPU1 M33 immediate SSR de-energize + latched fault |
| Hardware Series Thermostat | `155.0 C` | Shades 155 C mechanical bimetal thermostat in series with heater |
| Thermal Cutoff Fuse (TCO) | `184.0 C` | Non-resettable one-shot thermal fuse on boiler body |

## 2. Mains & Actuator Modulation Invariants

- **Full-Cycle Zero-Cross Switching:** Both the 1,350 W (`11.25 A` @ `120 V / 60 Hz`) heater SSR and ULKA EX5/EP5 pump PSM run on complete `16.67 ms` AC cycles via first-order Bresenham / sigma-delta modulation, eliminating half-wave DC offset on resistive heater loads.
- **Dry-Fire Protection:** Loss of boiler water mass reduces thermal capacitance and produces a >1.8x spike in `dT/dt` at full heater power; CPU1 detects anomalous thermal slope and trips the heater latch before boiler damage.
- **Hydraulic Over-Pressure Relief:** The installed Shades 9-bar OPV (`8.85 bar` crack) caps blind-basket pressure near `9.0 bar`; closing the 3-way solenoid vents group pressure below `0.5 bar` within `350 ms`.

## 3. Freestanding Linker & Runtime Invariants

- **Zero Dynamic Heap:** Linker scripts (`src/board/linker_scripts.zig`) are comptime-verified to forbid `.heap`, `end`, and `_end` symbols.
- **Zero External SDRAM:** Any `SDRAM` reference in linker scripts or memory map fails compilation.
- **Independent Watchdog & POEG:** `verify.zon` enforces zero MPU/SAU/bus/ECC/POEG/WDT/IWDT violations in EIL and HIL verification.
