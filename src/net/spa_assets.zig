//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Compact embedded light-mode Swiss/Braun Single Page Application served
//! directly from RA8D2 MRAM with zero external CDNs or runtime heap allocation:
//! - Live telemetry gauges + Decent/Visualizer dual-panel chart (Green P, Blue Q,
//!   Bronze W + synchronized bottom Red Temp strip) over `/ws/telemetry`
//! - Full 12-profile Studio (8 Traditional + Modern presets + 4 custom slots):
//!   create, rename, delete/reset, Weight / Volume / Time / Manual stop triggers,
//!   dose, peak/end pressure, pre-infuse, bloom soak, flow limit
//! - 7-Day Wake Schedule & POSIX TZ dropdown (`/api/schedule`)
//! - Shot History table + JSON/CSV export (`/api/shots`)
//! - Safe Dual-Chip chunked streaming OTA (`/api/ota/{ra8,c6}/{begin,chunk,finalize}`)

const std = @import("std");

pub const index_html: []const u8 =
    "<!doctype html><html lang=en><head><meta charset=utf-8><meta name=viewport content=\"width=device-width,initial-scale=1\"><title>RA8D2 Espresso</title>" ++
    "<style>:root{--b:1px solid #CECEC8}body{font:13px system-ui,sans-serif;background:#F7F7F4;color:#111;margin:0;padding:10px}" ++
    ".b,.c,.t,button,input,select,canvas,#flt{border-radius:4px}" ++
    "header{display:flex;flex-wrap:wrap;gap:8px;align-items:center;justify-content:space-between;padding-bottom:8px;border-bottom:var(--b);margin-bottom:10px}" ++
    "h1{margin:0;font-size:16px}h2{margin:0 0 6px;font-size:11px;text-transform:uppercase;letter-spacing:.05em;color:#626268}" ++
    ".b{padding:3px 8px;font-size:12px;font-weight:700;background:#EEEEE9;color:#626268;border:var(--b)}" ++
    ".ok{background:#E2F3EA;color:#0E7A4D;border-color:#0E7A4D}.err{background:#FDEAEA;color:#C62828;border-color:#C62828}" ++
    ".g{display:grid;grid-template-columns:repeat(auto-fit,minmax(300px,1fr));gap:10px}.c{background:#FFF;padding:10px;border:var(--b)}" ++
    ".ts{display:grid;grid-template-columns:repeat(3,1fr);gap:6px;margin-bottom:6px}.t{background:#F7F7F4;border:1px solid #E2E2DC;padding:5px;text-align:center;font-size:11px;color:#626268}" ++
    ".t b{display:block;font-size:16px;color:#111}.t b.cp{color:#0E7A4D}.t b.cq{color:#006BB6}.t b.cw{color:#9E6300}.t b.ct{color:#C4342D}" ++
    ".r{display:flex;gap:5px;flex-wrap:wrap;align-items:center;margin:5px 0}label{font-size:12px;color:#626268;display:inline-flex;align-items:center;gap:3px}" ++
    "button{background:#111;color:#FFF;border:1px solid #111;padding:5px 9px;cursor:pointer;font-weight:600;font-size:12px}" ++
    "button.d{background:#C62828;border-color:#C62828}button.s{background:#FFF;color:#111;border-color:#CECEC8}" ++
    "input,select{background:#FFF;color:#111;border:var(--b);padding:4px 5px;font-size:12px}input[type=number]{width:48px}" ++
    "canvas{width:100%;height:190px;background:#FFF;border:var(--b);display:block;margin-top:6px}" ++
    "#flt{display:none;background:#FDEAEA;border:1px solid #C62828;color:#C62828;padding:8px;margin-bottom:8px;font-weight:600}" ++
    "table{width:100%;border-collapse:collapse;font-size:12px}td,th{border-bottom:1px solid #E2E2DC;padding:4px;text-align:left}</style></head><body>" ++
    "<header><h1>RA8D2 ESPRESSO</h1><div class=r style=margin:0><span id=conn class=b role=status aria-live=polite>Offline</span>" ++
    "<input id=pin type=password placeholder=PIN aria-label=\"LAN PIN\" style=width:90px></div></header>" ++
    "<div id=flt role=alert><span id=fltMsg></span> <button class=d onclick=\"cmd({action:'clear_fault'})\">Clear</button></div>" ++
    "<div id=toast role=status aria-live=polite style=\"min-height:16px;font-size:12px;font-weight:600;color:#0E7A4D;margin-bottom:4px\"></div>" ++
    "<div class=g><div class=c><h2>Live Telemetry</h2><div class=ts>" ++
    "<div class=t>MODE<b id=gMode>--</b></div><div class=t>BOILER<b id=gTemp class=ct>--C</b></div>" ++
    "<div class=t>BAR<b id=gBar class=cp>0.0</b></div><div class=t>FLOW<b id=gFlow class=cq>0.0</b></div>" ++
    "<div class=t>SCALE<b id=gWt class=cw>0.0g</b></div><div class=t>SHOT<b id=gSec>0.0s</b></div></div>" ++
    "<canvas id=cv width=520 height=190 aria-label=\"Live shot chart\"></canvas>" ++
    "<div class=r><button onclick=\"cmd({action:'preheat'})\">Preheat</button><button class=s onclick=\"cmd({action:'standby'})\">Standby</button>" ++
    "<button class=s onclick=\"cmd({action:'tare'})\">Tare</button><button class=d onclick=\"cmd({action:'stop_shot'})\">Stop</button><button class=s onclick=bf()>Backflush</button></div>" ++
    "<div class=r><label>Brew<input id=bt type=number step=0.5 value=93></label><button onclick=\"cmd({action:'set_target_temp',temp_c_x100:Math.round(+bt.value*100)})\">Set</button>" ++
    "<label>Steam<input id=stT type=number step=0.5 value=148></label><button onclick=\"cmd({action:'set_steam_temp',temp_c_x100:Math.round(+stT.value*100)})\">Set</button></div></div>" ++
    "<div class=c><h2>Profile Studio (Weight/Volume/Time)</h2>" ++
    "<div class=r><select id=psel aria-label=Profile onchange=fillP()></select><button onclick=\"cmd({action:'select_profile',id:+psel.value})\">Use</button><button class=s onclick=newC()>+New</button></div>" ++
    "<div class=r><label>Name<input id=pn maxlength=20 aria-label=Name style=width:108px></label>" ++
    "<label>Stop<select id=psm aria-label=Stop><option value=weight>Weight</option><option value=volume>Volume</option><option value=time>Time</option><option value=manual>Manual</option></select></label></div>" ++
    "<div class=r><label>C<input id=pt type=number step=0.5></label><label>Dose<input id=pd type=number step=0.5></label>" ++
    "<label>Wt<input id=py type=number></label><label>Vol<input id=pv type=number></label></div>" ++
    "<div class=r><label>Sec<input id=ptm type=number></label><label>Pk<input id=pp type=number step=0.5></label>" ++
    "<label>End<input id=pe type=number step=0.5></label><label>Flw<input id=pf type=number step=0.2></label></div>" ++
    "<div class=r><label>PI<input id=ppi type=number></label><label>Blm<input id=pbl type=number></label>" ++
    "<button onclick=saveP()>Save</button><button class=d id=pdel onclick=delP()>Reset</button><button class=s onclick=\"location.href='/api/profiles/export'\">JSON</button></div></div>" ++
    "<div class=c><h2>Wake Schedule</h2><div class=r><select id=tz aria-label=TZ>" ++
    "<option value=\"EST5EDT,M3.2.0,M11.1.0\">US East</option><option value=\"CST6CDT,M3.2.0,M11.1.0\">US Cent</option>" ++
    "<option value=\"MST7MDT,M3.2.0,M11.1.0\">US Mtn</option><option value=\"PST8PDT,M3.2.0,M11.1.0\">US Pac</option>" ++
    "<option value=UTC0>UTC</option><option value=\"CET-1CEST,M3.5.0,M10.5.0/3\">CET</option></select></div>" ++
    "<div id=days></div><div class=r><label><input type=checkbox id=vac>Vac</label><label><input type=checkbox id=skp>Skip</label><button onclick=saveS()>Save</button><button class=s onclick=loadS()>Load</button></div></div>" ++
    "<div class=c><h2>Shot History</h2><div class=r><button class=s onclick=loadSh()>Refresh</button><button class=s onclick=\"location.href='/api/shots?format=csv'\">CSV</button><button class=s onclick=\"location.href='/api/shots'\">JSON</button></div>" ++
    "<table><thead><tr><th>#</th><th>P</th><th>Sec</th><th>Out</th><th>Bar</th></tr></thead><tbody id=shb></tbody></table></div>" ++
    "<div class=c><h2>OTA Update</h2><div id=os style=\"font-size:12px;margin-bottom:4px\">...</div>" ++
    "<div class=r><select id=otgt aria-label=Target><option value=ra8>RA8D2</option><option value=c6>ESP32-C6</option></select><input type=file id=of aria-label=File></div>" ++
    "<progress id=op value=0 max=100 style=width:100%></progress><div class=r><button class=d onclick=upOta()>Flash</button></div></div></div>" ++
    "<script>const DN=['Sun','Mon','Tue','Wed','Thu','Fri','Sat'],R=Math.round,G=i=>document.getElementById(i),Q=[],X=cv.getContext('2d');let P=[];" ++
    "const H=c=>{const h={};if(c)h['Content-Type']=c;if(pin.value)h['X-Espresso-Pin']=pin.value;return h;};" ++
    "const M=(t,b)=>{toast.textContent=t;toast.style.color=b?'#C62828':'#0E7A4D';};" ++
    "const A=async(u,o)=>{const r=await fetch(u,o);if(!r.ok){M('Err '+r.status,1);throw 0;}return r;};" ++
    "const J=(u,b,m='POST')=>A(u,{method:m,headers:H('application/json'),body:JSON.stringify(b)});" ++
    "const cmd=async o=>{await J('/api/command',o);M('OK');};const bf=()=>{if(confirm('Blind basket ready?'))cmd({action:'backflush'});};" ++
    "function D(){X.clearRect(0,0,520,190);X.strokeStyle='#E2E2DC';X.lineWidth=1;X.strokeRect(28,6,460,130);X.strokeRect(28,142,460,32);" ++
    "X.fillStyle='#626268';X.font='10px sans-serif';X.fillText('12',8,14);X.fillText('6',12,74);X.fillText('0',12,134);X.fillText('60g',492,14);X.fillText('C',496,162);" ++
    "if(Q.length<2)return;const L=(f,c,y,h)=>{X.strokeStyle=c;X.lineWidth=2;X.beginPath();Q.forEach((p,i)=>{const x=28+i*(460/600),v=y+h-Math.min(h,Math.max(0,f(p)*h));i?X.lineTo(x,v):X.moveTo(x,v);});X.stroke();};" ++
    "L(p=>p.weight_g_x10/600,'#9E6300',6,130);L(p=>p.flow_ml_s_x100/600,'#006BB6',6,130);L(p=>p.pressure_mbar/12000,'#0E7A4D',6,130);L(p=>(p.temp_c_x100-8800)/1000,'#C4342D',142,32);}" ++
    "async function loadP(){P=(await(await A('/api/profiles')).json()).profiles||[];const v=+psel.value||0;psel.innerHTML='';P.forEach(p=>{if(!p.builtin&&!p.active)return;const o=document.createElement('option');o.value=p.id;o.textContent=(p.builtin?'':'* ')+p.name;psel.appendChild(o);});psel.value=v;fillP();}" ++
    "function fillP(){const p=P[+psel.value]||P[0];if(!p)return;pn.value=p.name;psm.value=p.stop_mode||'weight';pt.value=(p.temp_c_x100/100).toFixed(1);pd.value=((p.dose_g_x10||180)/10).toFixed(1);py.value=(p.yield_g_x10/10).toFixed(0);pv.value=p.volume_ml||45;ptm.value=p.time_s||30;pf.value=((p.flow_limit_x100||350)/100).toFixed(1);pp.value=(p.pressure_mbar/1000).toFixed(1);pe.value=((p.end_pressure_mbar||p.pressure_mbar)/1000).toFixed(1);ppi.value=p.preinfuse_s;pbl.value=p.bloom_s||0;pdel.textContent=p.builtin?'Reset':'Delete';}" ++
    "async function newC(){const f=P.find(p=>!p.builtin&&!p.active);if(!f)return M('Max 4 custom',1);const s=P[+psel.value]||P[1];await J('/api/profiles/import',{...s,id:f.id,name:f.name,active:true});await loadP();psel.value=f.id;fillP();M('Created');}" ++
    "async function saveP(){await J('/api/profiles/import',{id:+psel.value,name:pn.value,stop_mode:psm.value,temp_c_x100:R(+pt.value*100),dose_g_x10:R(+pd.value*10),yield_g_x10:R(+py.value*10),volume_ml:R(+pv.value),time_s:R(+ptm.value),flow_limit_x100:R(+pf.value*100),pressure_mbar:R(+pp.value*1000),end_pressure_mbar:R(+pe.value*1000),preinfuse_s:+ppi.value,bloom_s:+pbl.value});M('Saved');loadP();}" ++
    "async function delP(){const p=P[+psel.value];if(!p||!confirm((p.builtin?'Reset ':'Delete ')+p.name+'?'))return;await J('/api/profiles/delete',{id:p.id});M('Done');loadP();}" ++
    "async function loadS(){const d=await(await A('/api/schedule')).json();tz.value=d.tz||'EST5EDT,M3.2.0,M11.1.0';vac.checked=!!d.vacation;skp.checked=!!d.skip_next;days.innerHTML='';(d.days||[]).forEach((x,i)=>{days.innerHTML+='<div class=r><label style=width:44px><input type=checkbox id=de'+i+(x.e?' checked':'')+'>'+DN[i]+'</label><input type=time id=dt'+i+' value='+String(x.h).padStart(2,'0')+':'+String(x.m).padStart(2,'0')+'></div>';});}" ++
    "async function saveS(){const ds=[];for(let i=0;i<7;i++){const [h,m]=(G('dt'+i).value||'06:30').split(':').map(Number);ds.push({e:G('de'+i).checked?1:0,h,m});}await J('/api/schedule',{tz:tz.value,vacation:vac.checked,skip_next:skp.checked,days:ds},'PUT');M('Saved');}" ++
    "async function loadSh(){const d=await(await A('/api/shots')).json();shb.innerHTML=(d.shots||[]).map((s,i)=>'<tr><td>'+(i+1)+'</td><td>'+s.profile+'</td><td>'+(s.elapsed_ms/1000).toFixed(1)+'</td><td>'+(s.weight_g_x10/10).toFixed(1)+'g</td><td>'+(s.peak_mbar/1000).toFixed(1)+'</td></tr>').join('');}" ++
    "async function loadO(){const d=await(await A('/api/ota/status')).json();os.textContent='RA8 v'+(d.ra8.version||0)+' '+d.ra8.phase+' | C6 v'+(d.c6.version||0)+' '+d.c6.phase;}" ++
    "async function upOta(){if(!of.files[0])return M('Pick file',1);const t=otgt.value;if(!confirm('Flash '+t+'?'))return;const b=new Uint8Array(await of.files[0].arrayBuffer());await J('/api/ota/'+t+'/begin',{size:b.length,version:2});" ++
    "for(let o=0;o<b.length;o+=1024){const sl=b.subarray(o,Math.min(b.length,o+1024));await A('/api/ota/'+t+'/chunk?offset='+o,{method:'POST',headers:H('application/octet-stream'),body:sl});op.value=R((o+sl.length)*100/b.length);}await J('/api/ota/'+t+'/finalize',{});M('OTA OK');loadO();}" ++
    "function wsC(){const w=new WebSocket((location.protocol==='https:'?'wss://':'ws://')+location.host+'/ws/telemetry');" ++
    "w.onopen=()=>{conn.textContent='Live';conn.className='b ok';};w.onclose=()=>{conn.textContent='Offline';conn.className='b err';setTimeout(wsC,3000);};" ++
    "w.onmessage=e=>{try{const p=JSON.parse(e.data);gMode.textContent=p.mode;gTemp.textContent=(p.temp_c_x100/100).toFixed(1)+'C';gBar.textContent=(p.pressure_mbar/1000).toFixed(1);gFlow.textContent=(p.flow_ml_s_x100/100).toFixed(1);gWt.textContent=(p.weight_g_x10/10).toFixed(1)+'g';gSec.textContent=(p.shot_ms/1000).toFixed(1)+'s';" ++
    "flt.style.display=p.fault_flags?'block':'none';fltMsg.textContent=p.fault;Q.push(p);if(Q.length>600)Q.shift();D();}catch(_){}};}" ++
    "wsC();loadP();loadS();loadSh();loadO();</script></body></html>";

test "embedded SPA HTML is pure 7-bit ASCII, fits 12 KiB transport, zero external CDNs, and includes all endpoints" {
    try std.testing.expect(index_html.len <= 11800);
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
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/api/profiles/delete") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/api/schedule") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/api/shots") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "/api/ota/") != null);
    try std.testing.expect(std.mem.indexOf(u8, index_html, "aria-label") != null);
}
