//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Compact embedded local HTML/JS Single Page Application served directly from
//! RA8D2 MRAM with zero external CDNs or runtime heap allocation:
//! - Live shot telemetry curve plot (<canvas>) over `/ws/telemetry` (10-20 Hz)
//! - Profile JSON editor / import / export (`/api/profiles`, `/api/profiles/import`, `/api/profiles/export`)
//! - Wake schedule & POSIX TZ editor (`/api/schedule`)
//! - Dual-chip RA8D2 & ESP32-C6 OTA upload form (`/api/ota/ra8`, `/api/ota/c6`)

const std = @import("std");

pub const index_html: []const u8 =
    "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">" ++
    "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" ++
    "<title>RA8D2 Espresso Controller</title>" ++
    "<style>body{font-family:system-ui,sans-serif;background:#111418;color:#eef2f6;margin:0;padding:16px}" ++
    ".grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(300px,1fr));gap:12px}" ++
    ".card{background:#1b222c;border-radius:10px;padding:14px;border:1px solid #2b3544}" ++
    "h1,h2{margin:0 0 8px 0}button{background:#d97706;color:#fff;border:0;border-radius:6px;padding:7px 12px;cursor:pointer;margin:4px 4px 0 0}" ++
    "textarea,input{width:100%;box-sizing:border-box;background:#0e1217;color:#dbeafe;border:1px solid #334155;border-radius:6px;padding:8px;font-family:monospace}" ++
    "canvas{width:100%;height:160px;background:#0b0f14;border:1px solid #334155;border-radius:6px;display:block;margin-top:8px}" ++
    "</style></head><body><h1>RA8D2 Espresso Controller</h1><div class=\"grid\">" ++
    "<div class=\"card\"><h2>Live Shot Telemetry</h2><pre id=\"st\">connecting...</pre>" ++
    "<canvas id=\"cv\" width=\"480\" height=\"160\"></canvas>" ++
    "<div><button onclick=\"cmd('power_on')\">Preheat</button>" ++
    "<button onclick=\"cmd('power_off')\">Standby</button>" ++
    "<button onclick=\"cmd('backflush')\">Backflush</button>" ++
    "<button onclick=\"cmd('stop_shot')\">Stop</button></div></div>" ++
    "<div class=\"card\"><h2>Profiles (JSON)</h2><textarea id=\"pj\" rows=\"7\"></textarea>" ++
    "<button onclick=\"loadP()\">Reload</button><button onclick=\"impP()\">Import</button>" ++
    "<button onclick=\"expP()\">Export</button></div>" ++
    "<div class=\"card\"><h2>Wake Schedule &amp; TZ</h2><textarea id=\"sj\" rows=\"7\"></textarea>" ++
    "<button onclick=\"loadS()\">Reload</button><button onclick=\"saveS()\">Save MRAM</button></div>" ++
    "<div class=\"card\"><h2>Dual-Chip OTA (RA8D2 / ESP32-C6)</h2><div id=\"os\">-</div>" ++
    "<input type=\"file\" id=\"of\"><button onclick=\"up('ra8')\">Upload RA8D2</button>" ++
    "<button onclick=\"up('c6')\">Upload C6</button></div></div>" ++
    "<script>" ++
    "const pts=[];const ctx=cv.getContext('2d');" ++
    "function draw(){ctx.clearRect(0,0,480,160);if(pts.length<2)return;" ++
    "const plot=(fn,col)=>{ctx.strokeStyle=col;ctx.beginPath();pts.forEach((p,i)=>{const x=i*480/120,y=155-fn(p);i?ctx.lineTo(x,y):ctx.moveTo(x,y);});ctx.stroke();};" ++
    "plot(p=>p.temp_c_x100/100*1.4,'#f97316');plot(p=>p.pressure_mbar/100,'#38bdf8');plot(p=>p.flow_ml_s_x100/4,'#4ade80');}" ++
    "async function cmd(a){await fetch('/api/command',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({action:a})});}" ++
    "async function loadP(){pj.value=await (await fetch('/api/profiles')).text();}" ++
    "async function impP(){await fetch('/api/profiles/import',{method:'POST',headers:{'Content-Type':'application/json'},body:pj.value});}" ++
    "function expP(){location.href='/api/profiles/export';}" ++
    "async function loadS(){sj.value=await (await fetch('/api/schedule')).text();}" ++
    "async function saveS(){await fetch('/api/schedule',{method:'PUT',headers:{'Content-Type':'application/json'},body:sj.value});}" ++
    "async function loadO(){os.textContent=await (await fetch('/api/ota/status')).text();}" ++
    "async function up(t){if(!of.files[0])return;const b=await of.files[0].arrayBuffer();await fetch('/api/ota/'+t,{method:'POST',body:b});loadO();}" ++
    "const ws=new WebSocket((location.protocol==='https:'?'wss://':'ws://')+location.host+'/ws/telemetry');" ++
    "ws.onmessage=e=>{st.textContent=e.data;try{pts.push(JSON.parse(e.data));if(pts.length>120)pts.shift();draw();}catch(_){}};loadP();loadS();loadO();" ++
    "</script></body></html>";

test "embedded SPA HTML is pure 7-bit ASCII, zero external CDNs, and includes all endpoints" {
    for (index_html) |b| {
        try std.testing.expect(b < 0x80);
    }
    try std.testing.expect(std.mem.indexOf(u8, index_html, "http://") == null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "https://") == null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "<canvas") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/ws/telemetry") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/api/profiles/import") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/api/profiles/export") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/api/schedule") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/api/ota/") != null);
}
