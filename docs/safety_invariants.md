# Safety Invariants (`ra8-espresso-controller`)

> **DANGER -- LETHAL MAINS VOLTAGE, FIRE, AND PRESSURIZED STEAM SCALD HAZARD:**
> Retrofitting a Gaggia Classic E24 exposes operators to lethal `120 VAC` / `230 VAC` mains voltage, `1,350 W` resistive heating loads, and pressurized boiling water / steam (`150 C`, `9+ bar`, up to `15 bar` pump stall).
> - **Uncertified Experimental Software:** This firmware is an experimental DIY project provided **AS IS** with no warranty and **NO UL, CE, CSA, ETL, or IEC 60335-1 certification**. Use strictly at your own risk.
> - **PE Protective Earth Bonding:** Verify continuous, low-impedance Protective Earth (`PE`) grounding to the chassis and brass boiler before applying any mains power. Always test behind a working `GFCI` / `RCD` and isolation transformer.
> - **Hardware Safety Devices Mandatory:** NEVER bypass or remove the physical `155 C` series bimetal thermostat or the `184 C` non-resettable Thermal Cutoff (`TCO`) fuse mounted on the boiler body.
> - **120 V / 60 Hz vs 230 V / 50 Hz Regional Warning:** The default machine profile (`src/board/gaggia_e24.zig`) targets North American `120 V / 60 Hz` (`SIN035R`, `11.25 A`, `ULKA EX5 60 Hz`, `60 Hz` MAX31865 notch). Deploying on `230 V / 50 Hz` EU/UK hardware requires properly rated `250 VAC` SSR/TRIAC/relay components, increased mains creepage/clearance, a `50 Hz` ULKA coil/diode, `AcConfig.forMainsHz(50)`, and `Max31865Config.filter_50hz = true`.

## 1. Layered Thermal Protection Hierarchy (Gaggia Classic E24 `SIN035R`)

Every software and hardware thermal limit obeys a strict monotonic hierarchy enforced at compile time in `src/board/gaggia_e24.zig` and mirrored in `src/board/m33/safety.zig`:

| Layer | Threshold | Mechanism |
| :--- | :--- | :--- |
| Default Brew Setpoint | `93.0 C` | Calibrated PID + flow-gated cold-water inlet enthalpy feedforward |
| Brew Mode Ceiling | `105.0 C` | Software brew controller clamp; non-steam active heating above `105.0 C` trips `over_temp` |
| Post-Steam Cooldown | `148 C -> brew target` | `.cooldown` mode holds heater strictly `0%` while cooling; trips `over_temp` if temperature rises |
| DreamSteam Band | `145.0 - 150.0 C` | Software steam PID (capped at `150.0 C`) + `3.5%` ULKA micro-pulse replenishment (`>= 135 C`) |
| Software Hard Cutoff | `152.0 C` | CPU1 M33 unconditional hard-latch `over_temp`, immediate SSR off, 16 A relay open, POEG + WDI kill |
| Hardware Series Thermostat | `155.0 C` | Shades `155 C` mechanical bimetal thermostat in series with heater |
| Thermal Cutoff Fuse (TCO) | `184.0 C` | Non-resettable one-shot thermal fuse on boiler body |

## 2. Mains, Sensor, and Actuator Invariants

- **RTD `R_REF = 4.02 kOhm` Parity & Offset Safety:** `Max31865Config.r_ref_ohm` defaults to `4020.0 Ohm` matching the BOM `0.1%` reference resistor (`gaggia_e24.profile.rtd_r_ref_ohm`). Configurable `brew_temp_offset_c` (`0.0..15.0 C`, default `0.0 C`) adjusts brew display/PID while all safety ceilings (`105 C`, `150 C`, `152 C`), dry-fire, detached-RTD, and steam regulation strictly inspect un-offset physical `raw_boiler_temp_c`. Transient SPI errors (`spi_transient_err`) withhold heater drive immediately (eliminating any 2-tick blind heating window before `rtd_spi_fail` latches on tick 3).
- **Analog Pressure Divider & Diagnostics (`AN000` / `AN001` / `AN002`):** The `5.0 V` ratiometric `0-16 bar` transducer (`0.5 - 4.5 V`) connects to `3.3 V` `ADC_B` `P000/AN000` through a `10 kOhm / 20 kOhm` (`0.6667x`) voltage divider (`0.333 - 3.000 V`, `410 - 3686` counts). `P001/AN001` (`VREF_5V_DIV_ADC`, `0.50x` divider) enables ratiometric `5 V` rail compensation via `PressureFilter.updateRatiometric()`, and `P002/AN002` (`BOARD_NTC`) monitors the HV PCB against a `75 C` ceiling via `evaluateBoardNtc()`.
- **Full-Cycle Zero-Cross Switching (50 Hz & 60 Hz):** Both the `1,350 W` heater SSR and `ULKA EX5/EP5` pump PSM switch strictly on complete AC cycles via integer Bresenham modulation (zero DC offset). `AcConfig.forMainsHz(50/60)` adapts half-cycle and missing-edge windows (`45 ms` at `50 Hz`, `35 ms` at `60 Hz`). Shared ISR/main state uses PRIMASK critical sections and signed wrap-safe `elapsedSince()` diffs.
- **IEC 60335-1 Switch Arming & Latching Power Rocker:** Brew and Steam switches left ON at cold boot or `6:15 AM` RTC wake are rejected until cycled `OFF -> ON`. The latching Power rocker acts on edges: `OFF -> ON` wakes from Standby, `ON -> OFF` immediately calls `enterStandby()` (canceling shots, steam, backflush, hot water, or descale), and auto-sleep or remote Standby stays asleep even while the rocker remains physically ON.
- **Bounded Steam, Shot Timeout, & Brew Spam Guard:** Continuous steaming automatically enters Standby after `15 min` (`max_continuous_steam_ms`) and never resets auto-sleep indefinitely. Brew shots terminate automatically at `max_shot_ms` (default `60 s`, configurable `10-90 s`), and `BrewRateGuard` enforces a `8 toggles/min` rate limit and `180 s` cumulative brew energy cap.
- **Dry-Fire, Detached RTD, Standby Runaway, Over-Pressure, & Empty Tank:**
  - `dry_fire_dt_dt` (hard latch): window-averaged duty `>= 25%` with `dT/dt >= 2.4 C/s` for `2 s` (cleanly separating full `1.10 kg` brass boiler `~1.55 C/s` from dry `~3.1 C/s`).
  - `rtd_detached` (hard latch): window-averaged duty `>= 80%` with `dT/dt < 0.15 C/s` for `12 s` while below target with zero inflow.
  - `heater_runaway` (hard latch): window-averaged duty `== 0%` with `dT/dt >= 0.6 C/s` for `3 s`, monitored continuously **even in `.standby`**.
  - `over_pressure` (critical): pressure `>= 13.5 bar` sustained `>= 1.5 s` (jammed OPV / blocked line).
  - `empty_tank` (recoverable): pump duty `>= 70%` with pressure `< 0.8 bar` sustained `>= 5 s` cuts pump, closes solenoid, and zeroes heater feedforward.
- **Hydraulic Interlocks:** Simultaneous Brew + Steam enters `.hot_water` (solenoid strictly CLOSED, `60%` open-loop pump, heater OFF during cooldown). Mid-shot `pressure_fault` aborts and vents the 3-way solenoid (`solenoid_open = false`, `pump_duty = 0`). `.backflush` rejects starting from `.steaming` or `> 110 C` and aborts on `blocksBrew()`, `pressure_fault`, or `over_pressure`.

## 3. Hardware Watchdog (`TPS3823-33DBVR`) & `POEG0` Silicon Requirements

- **`TPS3823-33DBVR` Datasheet Behavior (`1.6 s` Timeout, Auto-Releasing):** Per TI's `TPS3823` datasheet, `200 ms` is only the `/RESET` output pulse width (`t_d`), whereas the `WDI` watchdog timeout (`t_tout`) is **`1.6 s` typical (`0.9 - 2.5 s` range)**, and `/RESET` **auto-releases HIGH after `200 ms`** unless externally latched! Hardware boards MUST include an external hardware SR flip-flop / latch on `HV_EN` (or select a dedicated `<= 200 ms` latching watchdog supervisor IC) so an M33 hang permanently drops the `HV_EN` relay rail until manual power-cycle.
- **`POEG0` Requires GPT `GTIOC` Outputs (Not Plain GPIO):** On RA8D2 silicon, `POEG0` (`POEGG.SSF` or external `P100/GTETRGA`) disables ONLY GPT `GTIOC` timer output pins and has **zero electrical effect on plain GPIO `PODR` pins (`P101..P104`)**. Real hardware revisions MUST either route actuator enables through `POEG0`-linked GPT `GTIOC` channels or gate actuator drivers externally via a hardware-latched `HV_EN` AND gate, and CPU1 `faultLoop()` must also mask interrupts and atomically clear actuator outputs via `PORT1.PCNTR3`.

## 4. Freestanding Linker & Dual-Core IPC Invariants

- **Zero Dynamic Heap & Zero External SDRAM:** Linker scripts (`src/board/linker_scripts.zig`) forbid `.heap`, `end`, `_end`, and any `SDRAM` sections.
- **Shared-SRAM IPC (`0x2218_0000`, `152 B`):** `SharedMailbox` uses `dmb sy` memory barriers and acquire/release atomics around seqlocks. `initM33()` never wipes M85-owned `command`, and M33 continues ticking `M85HeartbeatMonitor` even if `readCommand()` returns `null` (stuck odd seqlock), guaranteeing House Default (`93.0 C / 9.0 bar`) fallback.
- **Symmetric OTA Bank Bound:** `src/net/ota_dualchip.zig` caps `max_ra8_image_bytes` at `448 KiB`, strictly matching `MRAM_APP_SLOT_A/B` so an update cannot overflow into `MRAM_CPU1_SAFETY` (`0x020F_0000`).

## 5. Verified Fault-Injection & Safety Scenarios (`tests/m33_safety_e2e.zig`, `emu/fault_soak.zig`)

1. Open, shorted, over-range (`rtd_high_thresh`), transient 2-tick SPI glitch, and `spi_fail` `PT1000` RTD faults.
2. Lost `50/60 Hz` AC zero-cross signal, out-of-band frequency, and ISR-newer timestamp wraparound immunity.
3. Over-temp hard-latch at `152.0 C` (< `155 C` thermostat) and post-steam `148 C -> 93 C` `.cooldown` without false `over_temp`.
4. True `1.10 kg` brass boiler `dT/dt` dry-fire (`2.4 C/s` window-averaged), detached RTD (`12 s`), and stuck-ON SSR runaway (active and `.standby`).
5. Over-pressure (`>= 13.5 bar` for `1.5 s`), mid-shot `pressure_fault` solenoid vent, and recoverable `empty_tank` (`5 s`).
6. Latching Power rocker `OFF->ON` wake, `ON->OFF` immediate standby, auto-sleep / remote standby staying asleep, `15 min` Steam timeout, Brew toggle spam/energy guard, Brew+Steam `.hot_water`, `.backflush` interlocks, and `.descale` `60 C` mode.
7. M33 watchdog task hang (`WdtSupervisor` enabled) -> `IWDT` / `POEG0` / `TPS3823` WDI withheld; M85 UI stall or stuck odd seqlock -> House Default fallback shot.
