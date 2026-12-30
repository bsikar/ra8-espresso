//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Compact embedded mobile-first HTML/JS Single Page Application served directly
//! from RA8D2 MRAM with zero external CDNs or runtime heap allocation:
//! - Structured live telemetry gauges + Online/Offline badge + fault banner/reset
//! - 4-trace labeled 60s shot chart (<canvas>) over `/ws/telemetry`
//! - Structured Profile Editor form (`/api/profiles`, `/api/profiles/import`, `/api/profiles/export`)
//! - 7-Day Wake Schedule & POSIX TZ dropdown (`/api/schedule`)
//! - Shot History table + JSON/CSV export (`/api/shots`)
//! - Safe Dual-Chip chunked streaming OTA (`/api/ota/{ra8,c6}/{begin,chunk,finalize}`)

const std = @import("std");

pub const index_html: []const u8 =
    "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">" ++
    "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" ++
    "<title>RA8D2 Espresso Controller</title>" ++
    "<style>body{font-family:system-ui,sans-serif;background:#0e1116;color:#f8fafc;margin:0;padding:14px}" ++
    "header{display:flex;flex-wrap:wrap;gap:10px;align-items:center;justify-content:space-between;margin-bottom:12px}" ++
    ".badge{padding:4px 10px;border-radius:99px;font-size:12px;font-weight:700;background:#334155}" ++
    ".ok{background:#15803d}.err{background:#b91c1c}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(310px,1fr));gap:12px}" ++
    ".card{background:#181d26;border-radius:10px;padding:14px;border:1px solid #334155}" ++
    ".tiles{display:grid;grid-template-columns:repeat(3,1fr);gap:8px;margin-bottom:8px}" ++
    ".tile{background:#0e1116;border-radius:8px;padding:8px;text-align:center}" ++
    ".tile b{display:block;font-size:18px;color:#f5b056}.row{display:flex;gap:6px;flex-wrap:wrap;align-items:center;margin:6px 0}" ++
    "button{background:#b45309;color:#fff;border:0;border-radius:6px;padding:8px 12px;cursor:pointer;font-weight:600}" ++
    "button.danger{background:#b91c1c}button.sec{background:#334155}" ++
    "input,select{background:#0e1116;color:#f8fafc;border:1px solid #475569;border-radius:6px;padding:6px 8px}" ++
    "canvas{width:100%;height:180px;background:#0b0f14;border:1px solid #334155;border-radius:6px;display:block;margin-top:8px}" ++
    "#flt{display:none;background:#5c0e0e;border:1px solid #ef4444;border-radius:8px;padding:10px;margin-bottom:10px}" ++
    "table{width:100%;border-collapse:collapse;font-size:13px}td,th{border-bottom:1px solid #334155;padding:4px;text-align:left}" ++
    "</style></head><body>" ++
    "<header><h1>RA8D2 Espresso Controller</h1><div class=\"row\">" ++
    "<span id=\"conn\" class=\"badge\" role=\"status\" aria-live=\"polite\">Offline</span>" ++
    "<input id=\"pin\" type=\"password\" placeholder=\"LAN PIN (optional)\" aria-label=\"LAN PIN\" style=\"width:140px\">" ++
    "</div></header>" ++
    "<div id=\"flt\" role=\"alert\"><span id=\"fltMsg\"></span> <button class=\"danger\" onclick=\"cmd({action:'clear_fault'})\">Clear Fault</button></div>" ++
    "<div id=\"toast\" role=\"status\" aria-live=\"polite\" style=\"min-height:20px;color:#4ade80;margin-bottom:6px\"></div>" ++
    "<div class=\"grid\">" ++
    "<div class=\"card\"><h2>Live Telemetry</h2><div class=\"tiles\">" ++
    "<div class=\"tile\">Mode<b id=\"gMode\">--</b></div>" ++
    "<div class=\"tile\">Boiler<b id=\"gTemp\">-- &deg;C</b></div>" ++
    "<div class=\"tile\">Pressure<b id=\"gBar\">0.0 bar</b></div>" ++
    "<div class=\"tile\">Flow<b id=\"gFlow\">0.0 mL/s</b></div>" ++
    "<div class=\"tile\">Scale<b id=\"gWt\">0.0 g</b></div>" ++
    "<div class=\"tile\">Shot<b id=\"gSec\">0.0 s</b></div></div>" ++
    "<canvas id=\"cv\" width=\"520\" height=\"180\" aria-label=\"Live espresso shot telemetry chart\"></canvas>" ++
    "<div class=\"row\"><button onclick=\"cmd({action:'preheat'})\">Preheat</button>" ++
    "<button class=\"sec\" onclick=\"cmd({action:'standby'})\">Standby</button>" ++
    "<button class=\"sec\" onclick=\"cmd({action:'tare'})\">Tare Scale</button>" ++
    "<button class=\"danger\" onclick=\"cmd({action:'stop_shot'})\">Stop</button>" ++
    "<button class=\"sec\" onclick=\"confirmBackflush()\">Backflush</button></div>" ++
    "<div class=\"row\"><label>Brew &deg;C <input id=\"bt\" type=\"number\" step=\"0.5\" min=\"85\" max=\"98\" value=\"93.0\" style=\"width:72px\"></label>" ++
    "<button onclick=\"cmd({action:'set_target_temp',temp_c_x100:Math.round(+bt.value*100)})\">Set Brew</button>" ++
    "<label>Steam &deg;C <input id=\"stT\" type=\"number\" step=\"0.5\" min=\"135\" max=\"150\" value=\"148.0\" style=\"width:72px\"></label>" ++
    "<button onclick=\"cmd({action:'set_steam_temp',temp_c_x100:Math.round(+stT.value*100)})\">Set Steam</button></div></div>" ++
    "<div class=\"card\"><h2>Profile Editor</h2>" ++
    "<div class=\"row\"><select id=\"psel\" aria-label=\"Select Profile\" onchange=\"fillP()\"></select>" ++
    "<button onclick=\"cmd({action:'select_profile',id:+psel.value})\">Activate</button></div>" ++
    "<div class=\"row\"><label>Name <input id=\"pn\" style=\"width:130px\"></label>" ++
    "<label>Temp &deg;C <input id=\"pt\" type=\"number\" step=\"0.5\" style=\"width:70px\"></label></div>" ++
    "<div class=\"row\"><label>Peak bar <input id=\"pp\" type=\"number\" step=\"0.5\" style=\"width:65px\"></label>" ++
    "<label>PI s <input id=\"ppi\" type=\"number\" style=\"width:55px\"></label>" ++
    "<label>Yield g <input id=\"py\" type=\"number\" step=\"1\" style=\"width:65px\"></label></div>" ++
    "<div class=\"row\"><button onclick=\"saveP()\">Save Profile</button>" ++
    "<button class=\"sec\" onclick=\"loadP()\">Reload</button>" ++
    "<button class=\"sec\" onclick=\"location.href='/api/profiles/export'\">Export JSON</button></div></div>" ++
    "<div class=\"card\"><h2>7-Day Wake Schedule</h2>" ++
    "<div class=\"row\"><label>Timezone <select id=\"tz\" aria-label=\"Timezone\">" ++
    "<option value=\"EST5EDT,M3.2.0,M11.1.0\">US Eastern (EST/EDT)</option>" ++
    "<option value=\"CST6CDT,M3.2.0,M11.1.0\">US Central (CST/CDT)</option>" ++
    "<option value=\"MST7MDT,M3.2.0,M11.1.0\">US Mountain (MST/MDT)</option>" ++
    "<option value=\"PST8PDT,M3.2.0,M11.1.0\">US Pacific (PST/PDT)</option>" ++
    "<option value=\"UTC0\">UTC</option>" ++
    "<option value=\"CET-1CEST,M3.5.0,M10.5.0/3\">Central Europe (CET/CEST)</option>" ++
    "<option value=\"AEST-10AEDT,M10.1.0,M4.1.0/3\">Sydney (AEST/AEDT)</option>" ++
    "</select></label></div>" ++
    "<div id=\"days\"></div>" ++
    "<div class=\"row\"><label><input type=\"checkbox\" id=\"vac\"> Vacation Mode</label>" ++
    "<label><input type=\"checkbox\" id=\"skp\"> Skip Next Wake</label></div>" ++
    "<div class=\"row\"><button onclick=\"saveS()\">Save Schedule</button><button class=\"sec\" onclick=\"loadS()\">Reload</button></div></div>" ++
    "<div class=\"card\"><h2>Shot History</h2>" ++
    "<div class=\"row\"><button class=\"sec\" onclick=\"loadShots()\">Refresh</button>" ++
    "<button class=\"sec\" onclick=\"location.href='/api/shots?format=csv'\">Download CSV</button>" ++
    "<button class=\"sec\" onclick=\"location.href='/api/shots'\">JSON</button></div>" ++
    "<table><thead><tr><th>#</th><th>Prof</th><th>Time</th><th>Yield</th><th>Peak</th></tr></thead><tbody id=\"shb\"></tbody></table></div>" ++
    "<div class=\"card\"><h2>Safe Firmware Update (OTA)</h2><div id=\"os\" style=\"font-size:13px;margin-bottom:6px\">Loading...</div>" ++
    "<div class=\"row\"><label>Target <select id=\"otgt\" aria-label=\"Firmware Target\">" ++
    "<option value=\"ra8\">Main Controller (RA8D2 .bin)</option>" ++
    "<option value=\"c6\">Wi-Fi/BLE Co-Processor (ESP32-C6 .bin)</option></select></label></div>" ++
    "<div class=\"row\"><input type=\"file\" id=\"of\" aria-label=\"Firmware image file\"></div>" ++
    "<progress id=\"op\" value=\"0\" max=\"100\" style=\"width:100%\"></progress>" ++
    "<div class=\"row\"><button class=\"danger\" onclick=\"upOta()\">Verify &amp; Flash Firmware</button></div></div></div>" ++
    "<script>" ++
    "const DN=['Sun','Mon','Tue','Wed','Thu','Fri','Sat'];let profs=[];const pts=[];const ctx=cv.getContext('2d');" ++
    "function hdrs(ct){const h={};if(ct)h['Content-Type']=ct;if(pin.value)h['X-Espresso-Pin']=pin.value;return h;}" ++
    "function msg(t,bad){toast.textContent=t;toast.style.color=bad?'#f87171':'#4ade80';}" ++
    "async function api(u,o){const r=await fetch(u,o);if(!r.ok){msg('Error '+r.status+': '+await r.text(),1);throw 0;}return r;}" ++
    "async function cmd(o){await api('/api/command',{method:'POST',headers:hdrs('application/json'),body:JSON.stringify(o)});msg('Command sent');}" ++
    "function confirmBackflush(){if(confirm('Insert blind basket and detergent before starting backflush. Continue?'))cmd({action:'backflush'});}" ++
    "function draw(){ctx.clearRect(0,0,520,180);ctx.fillStyle='#94a3b8';ctx.font='10px sans-serif';" ++
    "ctx.fillText('12 bar',4,12);ctx.fillText('6 bar',4,92);ctx.fillText('0',4,174);ctx.fillText('0s',36,176);ctx.fillText('60s',494,176);" ++
    "if(pts.length<2)return;const pl=(fn,c)=>{ctx.strokeStyle=c;ctx.beginPath();pts.forEach((p,i)=>{const x=34+i*(480/600),y=168-Math.min(160,Math.max(0,fn(p)));i?ctx.lineTo(x,y):ctx.moveTo(x,y);});ctx.stroke();};" ++
    "pl(p=>p.temp_c_x100/100,'#fb7185');pl(p=>p.pressure_mbar/75,'#38bdf8');pl(p=>p.flow_ml_s_x100/5,'#34d399');pl(p=>p.weight_g_x10/5,'#fcd34d');}" ++
    "async function loadP(){const d=await (await api('/api/profiles')).json();profs=d.profiles||[];psel.innerHTML='';profs.forEach(p=>{const o=document.createElement('option');o.value=p.id;o.textContent=p.id+': '+p.name;psel.appendChild(o);});fillP();}" ++
    "function fillP(){const p=profs[+psel.value]||profs[0];if(!p)return;pn.value=p.name;pt.value=(p.temp_c_x100/100).toFixed(1);pp.value=(p.pressure_mbar/1000).toFixed(1);ppi.value=p.preinfuse_s;py.value=(p.yield_g_x10/10).toFixed(0);}" ++
    "async function saveP(){const id=+psel.value;const body={id,name:pn.value,temp_c_x100:Math.round(+pt.value*100),pressure_mbar:Math.round(+pp.value*1000),preinfuse_s:+ppi.value,yield_g_x10:Math.round(+py.value*10)};await api('/api/profiles/import',{method:'POST',headers:hdrs('application/json'),body:JSON.stringify(body)});msg('Profile saved');loadP();}" ++
    "async function loadS(){const d=await (await api('/api/schedule')).json();tz.value=d.tz||'EST5EDT,M3.2.0,M11.1.0';vac.checked=!!d.vacation;skp.checked=!!d.skip_next;days.innerHTML='';(d.days||[]).forEach((x,i)=>{days.innerHTML+='<div class=\"row\"><label style=\"width:52px\"><input type=\"checkbox\" id=\"de'+i+'\"'+(x.e?' checked':'')+'> '+DN[i]+'</label><input type=\"time\" id=\"dt'+i+'\" value=\"'+String(x.h).padStart(2,'0')+':'+String(x.m).padStart(2,'0')+'\"></div>';});}" ++
    "async function saveS(){const ds=[];for(let i=0;i<7;i++){const [h,m]=(document.getElementById('dt'+i).value||'06:30').split(':').map(Number);ds.push({e:document.getElementById('de'+i).checked?1:0,h,m});}await api('/api/schedule',{method:'PUT',headers:hdrs('application/json'),body:JSON.stringify({tz:tz.value,vacation:vac.checked,skip_next:skp.checked,days:ds})});msg('Schedule saved');}" ++
    "async function loadShots(){const d=await (await api('/api/shots')).json();shb.innerHTML=(d.shots||[]).map((s,i)=>'<tr><td>'+(i+1)+'</td><td>'+s.profile+'</td><td>'+(s.elapsed_ms/1000).toFixed(1)+'s</td><td>'+(s.weight_g_x10/10).toFixed(1)+'g</td><td>'+(s.peak_mbar/1000).toFixed(1)+'</td></tr>').join('');}" ++
    "async function loadO(){const d=await (await api('/api/ota/status')).json();os.textContent='RA8D2: v'+(d.ra8.version||0)+' ('+d.ra8.phase+') | C6: v'+(d.c6.version||0)+' ('+d.c6.phase+')';}" ++
    "async function upOta(){if(!of.files[0])return msg('Pick a firmware file first',1);const t=otgt.value;if(!confirm('Ensure machine is in STANDBY before flashing '+t.toUpperCase()+'. Proceed?'))return;" ++
    "const buf=new Uint8Array(await of.files[0].arrayBuffer());await api('/api/ota/'+t+'/begin',{method:'POST',headers:hdrs('application/json'),body:JSON.stringify({size:buf.length,version:2})});" ++
    "for(let o=0;o<buf.length;o+=1024){const sl=buf.subarray(o,Math.min(buf.length,o+1024));await api('/api/ota/'+t+'/chunk?offset='+o,{method:'POST',headers:hdrs('application/octet-stream'),body:sl});op.value=Math.round((o+sl.length)*100/buf.length);}" ++
    "await api('/api/ota/'+t+'/finalize',{method:'POST',headers:hdrs('application/json'),body:'{}'});msg('Firmware update finalized!');loadO();}" ++
    "function connectWs(){const ws=new WebSocket((location.protocol==='https:'?'wss://':'ws://')+location.host+'/ws/telemetry');" ++
    "ws.onopen=()=>{conn.textContent='Live';conn.className='badge ok';};ws.onclose=()=>{conn.textContent='Offline';conn.className='badge err';setTimeout(connectWs,3000);};" ++
    "ws.onmessage=e=>{try{const p=JSON.parse(e.data);gMode.textContent=p.mode;gTemp.textContent=(p.temp_c_x100/100).toFixed(1)+' C';gBar.textContent=(p.pressure_mbar/1000).toFixed(1)+' bar';gFlow.textContent=(p.flow_ml_s_x100/100).toFixed(1)+' mL/s';gWt.textContent=(p.weight_g_x10/10).toFixed(1)+' g';gSec.textContent=(p.shot_ms/1000).toFixed(1)+' s';" ++
    "flt.style.display=p.fault_flags?'block':'none';fltMsg.textContent='Alert: '+p.fault;pts.push(p);if(pts.length>600)pts.shift();draw();}catch(_){}};}" ++
    "connectWs();loadP();loadS();loadShots();loadO();</script></body></html>";

test "embedded SPA HTML is pure 7-bit ASCII, zero external CDNs, structured forms, and includes all endpoints" {
    for (index_html) |b| {
        try std.testing.expect(b < 0x80);
    }
    try std.testing.expect(std.mem.indexOf(u8, index_html, "http://") == null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "https://") == null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "<textarea") == null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "<canvas") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/ws/telemetry") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/api/profiles/import") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/api/profiles/export") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/api/schedule") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/api/shots") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/api/ota/") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "aria-label") != null);
}
