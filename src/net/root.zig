//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Public entry point for `ra8-espresso-controller` networking & dual-chip OTA (`RA8FW-2086`):
//! - Zero-heap freestanding HTTP/1.1 server + REST + SPA (`http1_server.zig`, `spa_assets.zig`)
//! - RFC 6455 WebSocket 10-20 Hz shot telemetry (`ws_telemetry.zig`)
//! - Home Assistant MQTT auto-discovery & alerts (`mqtt_ha.zig`)
//! - SNTPv4 + POSIX TZ/DST -> M33 VBATT RTC MRAM sync (`ntp_rtc.zig`)
//! - RA8D2 MRAM A/B + ESP32-C6 co-processor dual-chip OTA (`ota_dualchip.zig`)

pub const state = @import("state.zig");
pub const ws_telemetry = @import("ws_telemetry.zig");
pub const spa_assets = @import("spa_assets.zig");
pub const http1_server = @import("http1_server.zig");
pub const mqtt_ha = @import("mqtt_ha.zig");
pub const ntp_rtc = @import("ntp_rtc.zig");
pub const ota_dualchip = @import("ota_dualchip.zig");
pub const c6_transport = @import("c6_transport.zig");
pub const mdns_prov = @import("mdns_prov.zig");
pub const ipc_bridge = @import("ipc_bridge.zig");

comptime {
    _ = state;
    _ = ws_telemetry;
    _ = spa_assets;
    _ = http1_server;
    _ = mqtt_ha;
    _ = ntp_rtc;
    _ = ota_dualchip;
    _ = c6_transport;
    _ = mdns_prov;
    _ = ipc_bridge;
}

test {
    _ = state;
    _ = ws_telemetry;
    _ = spa_assets;
    _ = http1_server;
    _ = mqtt_ha;
    _ = ntp_rtc;
    _ = ota_dualchip;
    _ = c6_transport;
    _ = mdns_prov;
    _ = ipc_bridge;
}
