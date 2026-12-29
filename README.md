# ra8-espresso

Pure-Zig dual-core **Renesas RA8D2** Espresso Controller firmware and virtual **Gaggia Classic E24 (`SIN035R`, 120 V / 60 Hz / 1,350 W)** digital twin.

- **Compute:** Renesas RA8D2 (Cortex-M33 250 MHz zero-heap safety/control core + Cortex-M85 1 GHz GLCDC/DRW UI, HTTP/MQTT/BLE/OTA core), zero external SDRAM.
- **Display:** EastRising ER-TFT070-6 (7.0" 1024x600 Parallel RGB + CTP).
- **Wireless:** ESP32-C6 (`ra8_c6proto` Wi-Fi 6 + BLE 5.3) behind plastic RF rear cap.
- **Hardware / Schematics / ngspice / CAD:** `bsikar/ra8-hardware` under `ra8-espresso/`.
- **Default branch for PRs:** `dev`.
