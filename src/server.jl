# HTTP API server (Oxygen.jl) over the task runtime + job manager.
#
# Long-lived process exposing the build tool: estimate cost, inspect state/inventory, and
# submit async build jobs. Low concurrency expected (matches the design). The request dispatch
# is a PURE function `route(mgr, method, path, params) -> (code, json)` so it's unit-testable
# without binding a socket; the Oxygen layer is a thin shim that extracts params and delegates.

using Oxygen: @get, @post, serve, terminate
import HTTP
import JSON3

# Interactive MapLibre preview (served at GET /). CARTO light base, sky/grass/wheat theme,
# Fraunces + Hanken Grotesk. Workflow: frame an area → process (graph+scenic, live progress) →
# diversity/quietness heatmap → pick A/B → find route (profile + adventurousness) → GPX.
const PREVIEW_HTML = raw"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<title>CyclingRouter · scenic routes for Poland</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<link href="https://unpkg.com/maplibre-gl@4.7.1/dist/maplibre-gl.css" rel="stylesheet"/>
<script src="https://unpkg.com/maplibre-gl@4.7.1/dist/maplibre-gl.js"></script>
<link rel="preconnect" href="https://fonts.googleapis.com"><link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link href="https://fonts.googleapis.com/css2?family=Fraunces:opsz,wght@9..144,400;9..144,500;9..144,600;9..144,700&family=Hanken+Grotesk:wght@400;500;600;700&display=swap" rel="stylesheet">
<style>
:root{
  --sky:#3a8fc4;--sky-deep:#235d86;--sky-pale:#e3f0f8;
  --grass:#5f9a37;--grass-deep:#3d6b28;--grass-pale:#e7efd6;
  --wheat:#e2c66f;--wheat-deep:#c39a3f;--wheat-pale:#efe6cf;--earth:#7d4f25;--cream:#f4eede;--paper:#fbf7ec;
  --ink:#27331c;--ink-soft:#6c7359;--line:#e7dec7;--card:#fffdf6;
  --shadow:0 8px 26px -12px rgba(39,51,28,.4);
}
*{box-sizing:border-box}
html,body{margin:0;height:100%}
body{font-family:'Hanken Grotesk',system-ui,sans-serif;color:var(--ink);font-size:13.5px;-webkit-font-smoothing:antialiased}
#map{position:absolute;inset:0 400px 0 0;background:var(--sky-pale)}
.maplibregl-ctrl-attrib{font-size:10px}
#panel{position:absolute;top:0;bottom:0;right:0;width:400px;overflow:auto;padding:0 20px 30px;
  border-left:3px solid;border-image:linear-gradient(180deg,var(--sky) 0%,var(--grass) 52%,var(--wheat-deep) 100%) 1;
  background:radial-gradient(130% 55% at 100% 0,rgba(58,143,196,.12),transparent 62%),linear-gradient(180deg,var(--paper),var(--cream))}
#panel::after{content:"";position:fixed;top:0;bottom:0;right:0;width:400px;pointer-events:none;z-index:1;
  background-image:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='140' height='140'%3E%3Cfilter id='n'%3E%3CfeTurbulence type='fractalNoise' baseFrequency='.9' numOctaves='2'/%3E%3C/filter%3E%3Crect width='100%25' height='100%25' filter='url(%23n)' opacity='.04'/%3E%3C/svg%3E");mix-blend-mode:multiply}
#panel>*{position:relative;z-index:2}
header{position:sticky;top:0;z-index:6;display:flex;align-items:center;gap:12px;padding:18px 0 14px;
  background:linear-gradient(180deg,var(--paper) 72%,rgba(251,247,236,0))}
.logo{width:40px;height:40px;flex:none;border-radius:12px;display:grid;place-items:center;
  background:linear-gradient(150deg,var(--sky),var(--grass));box-shadow:var(--shadow)}
.brand h1{font-family:'Fraunces',serif;font-weight:600;font-size:21px;margin:0;line-height:1}
.brand p{margin:3px 0 0;font-size:10.5px;color:var(--ink-soft);letter-spacing:.13em;text-transform:uppercase}
.card{background:var(--card);border:1px solid var(--line);border-radius:16px;padding:15px 16px;margin:12px 0;
  box-shadow:var(--shadow);opacity:0;transform:translateY(10px);animation:rise .55s cubic-bezier(.2,.7,.2,1) forwards}
.card:nth-of-type(1){animation-delay:.05s}.card:nth-of-type(2){animation-delay:.12s}
.card:nth-of-type(3){animation-delay:.19s}.card:nth-of-type(4){animation-delay:.26s}
@keyframes rise{to{opacity:1;transform:none}}
.head{display:flex;align-items:center;gap:10px;margin-bottom:11px}
.num{width:24px;height:24px;border-radius:50%;flex:none;display:grid;place-items:center;color:#fff;
  font-family:'Fraunces',serif;font-weight:600;font-size:13px;background:linear-gradient(145deg,var(--grass),var(--grass-deep))}
.head h2{font-family:'Fraunces',serif;font-weight:600;font-size:16px;margin:0}
.hint{color:var(--ink-soft);font-size:12px;line-height:1.45;margin:0 0 11px}
label.fld{display:block;font-size:10.5px;color:var(--ink-soft);text-transform:uppercase;letter-spacing:.07em;margin-bottom:5px}
input[type=text],select{width:100%;padding:9px 11px;border:1px solid var(--line);border-radius:10px;background:#fff;font:inherit;color:var(--ink)}
input[type=text]:focus,select:focus{outline:none;border-color:var(--sky);box-shadow:0 0 0 3px var(--sky-pale)}
.btn{display:flex;align-items:center;justify-content:center;gap:7px;width:100%;padding:11px 14px;border:0;border-radius:12px;
  font:inherit;font-weight:600;font-size:14px;cursor:pointer;color:#fff;
  background:linear-gradient(145deg,var(--grass),var(--grass-deep));box-shadow:0 5px 16px -7px rgba(61,107,40,.8);
  transition:transform .12s,filter .12s}
.btn:hover{transform:translateY(-1px);filter:brightness(1.05)}.btn:active{transform:translateY(0)}
.btn.sky{background:linear-gradient(145deg,var(--sky),var(--sky-deep));box-shadow:0 5px 16px -7px rgba(35,93,134,.8)}
.btn:disabled{filter:grayscale(.6);opacity:.6;cursor:wait;transform:none}
.seg{display:flex;border:1px solid var(--line);border-radius:12px;overflow:hidden;background:#fff}
.seg button{flex:1;padding:10px 6px;border:0;background:transparent;font:inherit;font-weight:600;color:var(--ink-soft);cursor:pointer;transition:.15s}
.seg button+button{border-left:1px solid var(--line)}
.seg button.on{color:#fff;background:linear-gradient(145deg,var(--sky),var(--sky-deep))}
.picks{display:flex;gap:10px;margin-bottom:11px}
.pick{flex:1;display:flex;align-items:center;gap:8px;padding:10px 11px;border:1px solid var(--line);border-radius:12px;
  background:#fff;font:inherit;font-weight:600;cursor:pointer;transition:.15s}
.pick .dot{width:12px;height:12px;border-radius:50%;flex:none}
.pick.A .dot{background:#4e7a2a}.pick.B .dot{background:#c8772f}
.pick.on{box-shadow:0 0 0 2px var(--sky) inset;border-color:var(--sky)}
.pick small{margin-left:auto;color:var(--ink-soft);font-weight:500}
.slider{display:flex;align-items:center;gap:11px}
input[type=range]{flex:1;accent-color:var(--wheat-deep)}
.advv{font-family:'Fraunces',serif;font-weight:600;font-size:16px;min-width:28px;text-align:right}
.opts{display:flex;flex-direction:column;gap:8px;margin-bottom:13px}
.opt{border:1.5px solid var(--grass-pale);border-radius:11px;padding:9px 12px;cursor:pointer;transition:border-color .15s,background .15s}
.opt:hover{border-color:var(--sky)}
.opt.sel{border-color:var(--grass-deep);background:var(--grass-pale)}
.opt .ohead{display:flex;justify-content:space-between;align-items:baseline}
.opt .ohead b{font-family:'Fraunces',serif;font-size:15px}
.opt .ohead span{font-size:12px;color:var(--ink-soft);font-weight:600}
.opt .omini{font-size:11.5px;color:var(--ink-soft);margin-top:3px}
.est{font-size:12px;color:var(--ink-soft);margin:0 0 12px;line-height:1.5}
.est b{color:var(--ink);font-weight:600}.est em{font-style:normal;opacity:.7}
.bar{height:7px;border-radius:6px;background:var(--grass-pale);overflow:hidden;margin:11px 0 7px;display:none}
.bar>i{display:block;height:100%;width:0;border-radius:6px;background:linear-gradient(90deg,var(--grass),var(--sky));transition:width .7s ease}
.stage{font-size:12.5px;font-weight:600;color:var(--grass-deep);min-height:1.1em;line-height:1.4}
.stage.err{color:#b3261e}
details.log summary{font-size:11px;color:var(--ink-soft);cursor:pointer;margin-top:7px}
details.log pre{font:11px/1.55 ui-monospace,SFMono-Regular,monospace;color:var(--ink-soft);white-space:pre-wrap;margin:6px 0 0}
.legend{display:none;margin-top:12px}
.legend .ramp{height:11px;border-radius:6px;margin-bottom:5px}
.legend .lbl{display:flex;justify-content:space-between;font-size:11px;color:var(--ink-soft)}
#result .empty{color:var(--ink-soft);font-size:12px;line-height:1.5;margin:0}
.dist{font-family:'Fraunces',serif;font-weight:600;font-size:32px;line-height:1}
.dist span{font-family:'Hanken Grotesk';font-size:13px;color:var(--ink-soft);font-weight:500;margin-left:7px}
.chips{display:flex;gap:9px;margin:13px 0 4px}
.chip{flex:1;border-radius:12px;padding:9px 10px;text-align:center}
.chip .k{font-size:10px;text-transform:uppercase;letter-spacing:.06em;color:var(--ink-soft)}
.chip .v{font-family:'Fraunces',serif;font-weight:600;font-size:19px}
.chip.div{background:var(--grass-pale)}.chip.div .v{color:var(--grass-deep)}
.chip.qui{background:var(--sky-pale)}.chip.qui .v{color:var(--sky-deep)}
.chip.ter{background:var(--wheat-pale)}.chip.ter .v{color:var(--earth)}
.surf{margin-top:12px}
.surf .s{display:flex;align-items:center;gap:9px;margin:6px 0;font-size:12px}
.surf .s b{font-weight:600;width:82px;text-transform:capitalize}
.surf .s i{height:9px;border-radius:5px;flex:none;background:linear-gradient(90deg,var(--wheat),var(--grass))}
.surf .s u{font-style:normal;color:var(--ink-soft);margin-left:auto}
</style></head><body>
<div id="map"></div>
<div id="panel">
  <header>
    <div class="logo"><svg width="23" height="23" viewBox="0 0 24 24" fill="none" stroke="#fff" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3.5 18.5c3.2 0 3.2-9.5 7.3-9.5s4.2 6.3 8.4 5.2"/><circle cx="3.5" cy="18.5" r="1.7" fill="#fff" stroke="none"/><circle cx="19.2" cy="14.2" r="1.7" fill="#fff" stroke="none"/></svg></div>
    <div class="brand"><h1>CyclingRouter</h1><p>scenic routes · Poland</p></div>
  </header>

  <section class="card">
    <div class="head"><div class="num">1</div><h2>Choose an area</h2></div>
    <p class="hint">Pan &amp; zoom the map to frame where you'll ride, then build its data.</p>
    <label class="fld" for="name">Area name</label>
    <input id="name" type="text" value="preview" style="margin-bottom:11px">
    <p class="est" id="estimate">Move the map to estimate cost…</p>
    <button class="btn" id="process">Process this view</button>
    <div class="bar" id="bar"><i></i></div>
    <div class="stage" id="stage"></div>
    <details class="log" id="logwrap" style="display:none"><summary>build log</summary><pre id="log"></pre></details>
  </section>

  <section class="card">
    <div class="head"><div class="num">2</div><h2>Scenic field</h2></div>
    <p class="hint">Three independent layers — <b>Diversity</b> (nature mosaic), <b>Quietness</b> (away from traffic), <b>Terrain</b> (hilly).</p>
    <div class="seg" id="seg">
      <button data-layer="diversity">Diversity</button>
      <button data-layer="quiet">Quietness</button>
      <button data-layer="terrain">Terrain</button>
      <button data-layer="off" class="on">Off</button>
    </div>
    <div class="legend" id="legend"><div class="ramp" id="ramp"></div><div class="lbl"><span id="lo"></span><span id="hi"></span></div></div>
  </section>

  <section class="card">
    <div class="head"><div class="num">3</div><h2>Plan a route</h2></div>
    <div class="picks">
      <button class="pick A" id="pickA"><span class="dot"></span>Start<small id="aset">tap map</small></button>
      <button class="pick B" id="pickB"><span class="dot"></span>End<small id="bset">tap map</small></button>
    </div>
    <label class="fld" for="profile">Bike profile</label>
    <select id="profile" style="margin-bottom:12px">
      <option value="gravel">Gravel</option><option value="road">Road</option>
      <option value="mtb">MTB</option><option value="hike">Hike</option><option value="trekking">Trekking</option>
    </select>
    <label class="fld">Hilliness — flat ↔ hilly (50 = neutral)</label>
    <div class="slider"><input id="hill" type="range" min="0" max="100" step="5" value="65"><span class="advv" id="hillv">65</span></div>
    <p class="hint">Routes always favour scenic, quiet roads. You'll get a few options — a fast one, plus longer detours that trade kilometres for prettier riding.</p>
    <button class="btn sky" id="route" style="margin-top:13px">Find routes</button>
  </section>

  <section class="card">
    <div class="head"><div class="num">★</div><h2>Your route</h2></div>
    <div id="result"><p class="empty">No route yet — drop a start &amp; end on the map, then Find route.</p></div>
  </section>
</div>
<script>
const $=id=>document.getElementById(id);
const ATTR='© OpenStreetMap contributors';
const style={version:8,sources:{base:{type:'raster',tileSize:256,attribution:ATTR,
  tiles:['https://tile.openstreetmap.org/{z}/{x}/{y}.png']}},
  layers:[{id:'base',type:'raster',source:'base'}]};
const map=new maplibregl.Map({container:'map',style,center:[16.93,52.41],zoom:11});
map.addControl(new maplibregl.NavigationControl({showCompass:false}),'top-left');
const fc=f=>({type:'FeatureCollection',features:f});
const RAMPS={
  diversity:{stops:[[0,'#efe3b8'],[0.4,'#cdd98f'],[0.7,'#8db257'],[1,'#3d6b28']],lo:'sparse',hi:'rich mosaic'},
  quiet:{stops:[[0,'#e0a04a'],[0.4,'#ecd9a6'],[0.7,'#a9d2e6'],[1,'#2f86bd']],lo:'busy',hi:'quiet'},
  terrain:{stops:[[0,'#eee7d2'],[0.5,'#cdab73'],[1,'#7d4f25']],lo:'flat',hi:'hilly'}};
const rampExpr=s=>['interpolate',['linear'],['get','score'],...s.flat()];
const rampCss=s=>'linear-gradient(90deg,'+s.map(p=>p[1]+' '+(p[0]*100)+'%').join(',')+')';
let region=null,A=null,B=null,mA=null,mB=null,pick=null,lastRoute=null,routeSet=[],selIdx=0;

map.on('load',()=>{
  map.addSource('field',{type:'geojson',data:fc([])});
  map.addLayer({id:'field',type:'fill',source:'field',paint:{
    'fill-opacity':0,'fill-opacity-transition':{duration:450},
    'fill-color':rampExpr(RAMPS.diversity.stops),'fill-outline-color':'rgba(0,0,0,0)'}});
  map.addSource('route',{type:'geojson',data:fc([])});
  map.addLayer({id:'route-case',type:'line',source:'route',layout:{'line-cap':'round','line-join':'round'},paint:{'line-color':'#ffffff','line-width':8}});
  map.addLayer({id:'route',type:'line',source:'route',layout:{'line-cap':'round','line-join':'round'},paint:{'line-color':'#1f74b3','line-width':4.5}});
  refreshView();
});
map.on('moveend',refreshView);
function refreshView(){refreshEstimate();refreshState();}
// On load / pan, reuse any already-processed area that covers this view — so a reload doesn't
// force reprocessing. When covered, adopt the server's resolved region for field/route calls.
async function refreshState(){
  try{const r=await fetch('/state?'+qs(regionParams()));if(!r.ok)return;const s=await r.json();
    if(s.valid){region=s.region;          // covering artifact → ready, no reprocess
      $('process').textContent='Re-process this view';
      setStage('✓ This area is ready'+(s.reused?' (cached)':'')+' — explore the field or plan a route.');
    }else{region=null;
      $('process').textContent='Process this view';
    }
  }catch(_){}}

function regionParams(){const b=map.getBounds();return{name:$('name').value||'preview',
  minlat:b.getSouth(),minlon:b.getWest(),maxlat:b.getNorth(),maxlon:b.getEast()};}
const qs=o=>Object.entries(o).map(e=>e[0]+'='+encodeURIComponent(e[1])).join('&');

async function refreshEstimate(){
  try{const r=await fetch('/estimate?'+qs(regionParams()));if(!r.ok)return;const e=await r.json();
    const dtm=e.dtm_cached?' <em>(precise GUGiK terrain)</em>':' <em>(SRTM terrain — prefetch for precise)</em>';
    $('estimate').innerHTML='This view ≈ <b>'+e.area_km2+' km²</b> · est <b>~'+e.seconds+'s</b> to process'+dtm+' · '+Math.round(e.bytes/1e6)+' MB'+(e.calibrated?'':' · seed est');
  }catch(_){}}

function setStage(t,err){const s=$('stage');s.textContent=t;s.classList.toggle('err',!!err);}
$('process').onclick=async()=>{
  region=regionParams();
  $('process').disabled=true;$('bar').style.display='block';
  setStage('Submitting…');
  const r=await fetch('/jobs',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(region)});
  const j0=await r.json();const id=j0.id,est=j0.est_seconds||30;
  const poll=setInterval(async()=>{
    const j=await(await fetch('/jobs/'+id)).json();
    const el=j.elapsed||0;$('bar').firstElementChild.style.width=Math.min(100,el/est*100)+'%';
    if(j.log&&j.log.length){$('logwrap').style.display='block';$('log').textContent=j.log.map(l=>Math.round(l.t)+'s · '+l.stage).join('\n');}
    if(j.status==='running')setStage('▸ '+(j.stage||'working')+'   ·   '+el+'s / ~'+est+'s');
    else if(j.status==='done'){clearInterval(poll);$('bar').firstElementChild.style.width='100%';$('process').disabled=false;refreshState();/* adopt the built (snapped) region for field/route */}
    else if(j.status==='failed'){clearInterval(poll);setStage('Failed: '+(j.error||''),true);$('process').disabled=false;}
  },1000);
};

$('seg').querySelectorAll('button').forEach(btn=>btn.onclick=async()=>{
  $('seg').querySelectorAll('button').forEach(b=>b.classList.remove('on'));btn.classList.add('on');
  const layer=btn.dataset.layer;
  if(layer==='off'){map.setPaintProperty('field','fill-opacity',0);$('legend').style.display='none';return;}
  if(!region){setStage('Process an area first.',true);btn.classList.remove('on');$('seg').querySelector('[data-layer=off]').classList.add('on');return;}
  const res=await fetch('/scenic/field?'+qs(Object.assign({},region,{layer})));
  if(!res.ok){setStage('Field error: '+(await res.json()).error,true);return;}
  map.getSource('field').setData(await res.json());
  const r=RAMPS[layer];
  map.setPaintProperty('field','fill-color',rampExpr(r.stops));
  map.setPaintProperty('field','fill-opacity',0.62);
  $('ramp').style.background=rampCss(r.stops);$('lo').textContent=r.lo;$('hi').textContent=r.hi;$('legend').style.display='block';
});

function pickMode(w){pick=w;map.getCanvas().style.cursor=w?'crosshair':'';
  $('pickA').classList.toggle('on',w==='A');$('pickB').classList.toggle('on',w==='B');}
$('pickA').onclick=()=>pickMode(pick==='A'?null:'A');
$('pickB').onclick=()=>pickMode(pick==='B'?null:'B');
$('hill').oninput=e=>$('hillv').textContent=e.target.value;
map.on('click',e=>{
  if(!pick)return;const ll=[e.lngLat.lng,e.lngLat.lat];
  if(pick==='A'){A=ll;mA&&mA.remove();mA=new maplibregl.Marker({color:'#4e7a2a'}).setLngLat(ll).addTo(map);$('aset').textContent='✓ set';}
  else{B=ll;mB&&mB.remove();mB=new maplibregl.Marker({color:'#c8772f'}).setLngLat(ll).addTo(map);$('bset').textContent='✓ set';}
  pickMode(null);
});

$('route').onclick=async()=>{
  if(!region){setStage('Process an area first.',true);return;}
  if(!A||!B){$('result').innerHTML='<p class="empty">Drop a start and an end on the map first.</p>';return;}
  const btn=$('route');btn.disabled=true;btn.textContent='Routing…';
  const p=Object.assign({},region,{profile:$('profile').value,hilliness:$('hill').value,fromlat:A[1],fromlon:A[0],tolat:B[1],tolon:B[0]});
  const res=await fetch('/route?'+qs(p));btn.disabled=false;btn.textContent='Find routes';
  if(!res.ok){$('result').innerHTML='<p class="empty">'+((await res.json()).error||'No route found')+'</p>';return;}
  const fc=await res.json();routeSet=(fc.features||[]);
  if(!routeSet.length){$('result').innerHTML='<p class="empty">No route found</p>';return;}
  renderOptions();
  selectOption(routeSet.length>1?1:0);   // default to the first scenic option if there is one
};
// One selectable card per option (Fast / Balanced / Scenic / Grand Tour), then a detail pane.
function renderOptions(){
  let h='<div class="opts">';
  routeSet.forEach((f,i)=>{const pr=f.properties;
    h+='<div class="opt" data-i="'+i+'"><div class="ohead"><b>'+(pr.label||'Route')+'</b>'+
       '<span>'+pr.length_km+' km'+(pr.detour_pct>0?' · +'+Math.round(pr.detour_pct)+'%':'')+'</span></div>'+
       (pr.diversity!==undefined?'<div class="omini">scenic '+Math.round(pr.diversity*100)+'%'+
         ' · quiet '+Math.round(pr.quiet*100)+'%'+(pr.terrain!==undefined?' · hilly '+Math.round(pr.terrain*100)+'%':'')+'</div>':'')+
       '</div>';});
  h+='</div><div id="detail"></div>';
  $('result').innerHTML=h;
  document.querySelectorAll('.opt').forEach(el=>el.onclick=()=>selectOption(+el.dataset.i));
}
function selectOption(i){
  selIdx=i;const f=routeSet[i];lastRoute=f;
  document.querySelectorAll('.opt').forEach(el=>el.classList.toggle('sel',+el.dataset.i===i));
  map.getSource('route').setData(f);
  const g=f.geometry.coordinates;
  map.fitBounds(g.reduce((bb,c)=>bb.extend(c),new maplibregl.LngLatBounds(g[0],g[0])),{padding:70,maxZoom:14});
  renderDetail(f.properties);
}
function renderDetail(pr){
  let h='<div class="dist">'+pr.length_km+'<span>km · '+pr.profile+' · '+(pr.label||'')+'</span></div>';
  if(pr.diversity!==undefined)h+='<div class="chips">'+
    '<div class="chip div"><div class="k">diversity</div><div class="v">'+pr.diversity.toFixed(2)+'</div></div>'+
    '<div class="chip qui"><div class="k">quietness</div><div class="v">'+pr.quiet.toFixed(2)+'</div></div>'+
    '<div class="chip ter"><div class="k">hilly</div><div class="v">'+(pr.terrain!==undefined?pr.terrain.toFixed(2):'–')+'</div></div></div>';
  const tot=Object.values(pr.surface_km).reduce((a,b)=>a+b,0)||1;
  h+='<div class="surf">'+Object.entries(pr.surface_km).sort((a,b)=>b[1]-a[1]).map(e=>
    '<div class="s"><b>'+e[0].toLowerCase()+'</b><i style="width:'+Math.max(5,e[1]/tot*150)+'px"></i><u>'+e[1]+' km</u></div>').join('')+'</div>';
  h+='<button class="btn" id="gpx" style="margin-top:14px">Download GPX</button>';
  $('detail').innerHTML=h;
  $('gpx').onclick=()=>downloadGpx(lastRoute);
}
function downloadGpx(f){
  const pts=f.geometry.coordinates.map(c=>'<trkpt lat="'+c[1].toFixed(7)+'" lon="'+c[0].toFixed(7)+'"></trkpt>').join('');
  const gpx='<?xml version="1.0"?>\n<gpx version="1.1" creator="CyclingRouter"><trk><name>'+f.properties.profile+'</name><trkseg>'+pts+'</trkseg></trk></gpx>';
  const a=document.createElement('a');a.href=URL.createObjectURL(new Blob([gpx],{type:'application/gpx+xml'}));
  const lbl=(f.properties.label||'').toLowerCase().replace(/ /g,'-');
  a.download='route-'+f.properties.profile+(lbl?'-'+lbl:'')+'-'+f.properties.length_km+'km.gpx';a.click();
}
</script></body></html>"""

# --- pure dispatcher (tested directly) -----------------------------------------------------

function _region_from_params(p::AbstractDict)
    name = string(p["name"])
    f(k) = parse(Float64, string(p[k]))
    return Region(name, BBox(f("minlat"), f("minlon"), f("maxlat"), f("maxlon")))
end

# A routed result as a GeoJSON Feature (LineString + scenic/length/surface properties).
function _route_geojson(r::Route)
    coords = [[c.lon, c.lat] for c in r.coords]
    props = Dict{String,Any}(
        "length_km" => round(r.length_m / 1000, digits = 2),
        "profile" => r.profile,
        "surface_km" => Dict(string(k) => round(v / 1000, digits = 2) for (k, v) in r.surface_m),
    )
    isnan(r.diversity) || (props["diversity"] = round(r.diversity, digits = 3))
    isnan(r.quiet) || (props["quiet"] = round(r.quiet, digits = 3))
    isnan(r.terrain) || (props["terrain"] = round(r.terrain, digits = 3))
    return Dict("type" => "Feature",
                "geometry" => Dict("type" => "LineString", "coordinates" => coords),
                "properties" => props)
end

# A suggested route SET as a GeoJSON FeatureCollection — one LineString per option (Fast/Balanced/
# Scenic/Grand Tour), each carrying its label + detour% on top of the usual route properties.
function _route_set_geojson(opts::Vector{RouteOption})
    feats = map(opts) do o
        f = _route_geojson(o.route)
        f["properties"]["label"] = o.label
        f["properties"]["detour_pct"] = round(o.detour_pct, digits = 1)
        f
    end
    return Dict("type" => "FeatureCollection", "features" => feats)
end

# A scenic field as a GeoJSON FeatureCollection of (downsampled) colored cell squares.
# Stride is derived so any field renders at ~FIELD_DISPLAY_CELL_M, keeping the map light.
function _field_geojson(f; display_m::Real = FIELD_DISPLAY_CELL_M, min_score::Float64 = FIELD_DISPLAY_MIN_SCORE)
    stride = max(1, round(Int, display_m / (f.cell_lat * 111_320)))
    feats = Vector{Any}()
    for j in 1:stride:f.nlon, i in 1:stride:f.nlat
        s = f.scores[(j - 1) * f.nlat + i]          # column-major matrix[i,j]
        s < min_score && continue
        lat0 = f.min_lat + (i - 1) * f.cell_lat
        lon0 = f.min_lon + (j - 1) * f.cell_lon
        lat1 = lat0 + f.cell_lat * stride
        lon1 = lon0 + f.cell_lon * stride
        push!(feats, Dict("type" => "Feature",
            "properties" => Dict("score" => round(s, digits = 3)),
            "geometry" => Dict("type" => "Polygon", "coordinates" =>
                [[[lon0, lat0], [lon1, lat0], [lon1, lat1], [lon0, lat1], [lon0, lat0]]])))
    end
    return Dict("type" => "FeatureCollection", "features" => feats)
end

"""
    route(mgr, method, path, params) -> (code::Int, body::String)

Dispatch one API request to the runtime/job manager and return an HTTP status + JSON body.
`params` merges query string and (for POST) JSON body into a string-keyed dict.

Routes:
  GET  /data                inventory the store
  GET  /estimate  ?region   time + disk estimate
  GET  /state     ?region   artifact state
  POST /jobs       region   submit an async build job → 202 {id}
  GET  /jobs                list jobs
  GET  /jobs/{id}           one job's status
(?region = name, minlat, minlon, maxlat, maxlon)
"""
function route(mgr::JobManager, method::AbstractString, path::AbstractString, params::AbstractDict)
    try
        if method == "GET" && path == "/data"
            d = data_on_disk(mgr.root)
            return (200, JSON3.write(Dict("count" => d.count, "bytes" => d.bytes,
                                          "human" => format_bytes(d.bytes))))
        elseif method == "GET" && path == "/estimate"
            e = estimate_full(mgr.root, canonical_region(_region_from_params(params)))
            return (200, JSON3.write(Dict("area_km2" => round(e.area_km2, digits = 1),
                                          "seconds" => round(e.total_seconds, digits = 1),
                                          "graph_seconds" => round(e.graph_seconds, digits = 1),
                                          "scenic_seconds" => round(e.scenic_seconds, digits = 1),
                                          "dtm_cached" => e.dtm_cached,
                                          "bytes" => e.bytes, "calibrated" => e.calibrated)))
        elseif method == "GET" && path == "/state"
            # Reuse any cached artifact that already covers the view; else report the canonical
            # (snapped+padded) region the Process button would build. So a reload of a processed
            # area resolves to its covering artifact and shows ready — no reprocessing.
            res = resolve_region(mgr.root, _region_from_params(params); source_pbf = mgr.source_pbf)
            st = region_state(mgr.root, res.region; source_pbf = mgr.source_pbf)
            rb = res.region.bbox
            return (200, JSON3.write(Dict("valid" => st.valid, "exists" => st.exists, "bytes" => st.bytes,
                                          "hash" => st.hash, "reused" => res.reused,
                                          "region" => Dict("name" => res.region.name,
                                                           "minlat" => rb.min_lat, "minlon" => rb.min_lon,
                                                           "maxlat" => rb.max_lat, "maxlon" => rb.max_lon))))
        elseif method == "POST" && path == "/jobs"
            region = canonical_region(_region_from_params(params))   # build the stable, reusable area
            est = estimate_full(mgr.root, region)
            id = submit!(mgr, region; label = region.name, est_seconds = est.total_seconds)
            return (202, JSON3.write(Dict("id" => id, "status" => "queued",
                                          "est_seconds" => round(est.total_seconds, digits = 1))))
        elseif method == "POST" && path == "/route-job"
            # Async A→B route generation for possible-trips: builds the corridor if needed, then
            # routes. Poll GET /route-job/{id}; the result carries the full option set + detail.
            f(k) = parse(Float64, string(params[k]))
            prof = string(get(params, "profile", "gravel"))
            try
                profile(prof)
            catch
                return (400, JSON3.write(Dict("error" => "unknown profile '$(prof)'")))
            end
            h0 = haskey(params, "hilliness") ? parse(Float64, string(params["hilliness"])) : HILLINESS_DEFAULT_0_100
            req = RouteRequest(Coord(f("fromlat"), f("fromlon")), Coord(f("tolat"), f("tolon")),
                               prof, clamp((h0 - 50.0) / 50.0, -1.0, 1.0), string(get(params, "name", "route")))
            id = submit!(mgr, req; label = "route $(req.name)")
            return (202, JSON3.write(Dict("id" => id, "status" => "queued")))
        elseif method == "GET" && startswith(path, "/route-job/")
            id = tryparse(Int, path[length("/route-job/")+1:end])
            id === nothing && return (400, JSON3.write(Dict("error" => "bad job id")))
            j = job_status(mgr, id)
            j === nothing && return (404, JSON3.write(Dict("error" => "no such job")))
            return (200, JSON3.write(job_dict(j)))
        elseif method == "GET" && path == "/jobs"
            return (200, JSON3.write([job_dict(j) for j in all_jobs(mgr)]))
        elseif method == "GET" && startswith(path, "/jobs/")
            id = tryparse(Int, path[length("/jobs/")+1:end])
            id === nothing && return (400, JSON3.write(Dict("error" => "bad job id")))
            j = job_status(mgr, id)
            j === nothing && return (404, JSON3.write(Dict("error" => "no such job")))
            return (200, JSON3.write(job_dict(j)))
        elseif method == "GET" && path == "/route"
            res = resolve_region(mgr.root, _region_from_params(params); source_pbf = mgr.source_pbf)
            region = res.region                       # route on the covering/canonical artifact
            gspec = graph_spec(region; source_pbf = mgr.source_pbf)
            status(mgr.root, gspec).valid ||
                return (404, JSON3.write(Dict("error" => "graph not built for this area — process it first")))
            p = profile(get(params, "profile", "gravel"))
            # hilliness comes from the UI as 0–100 (50 = flat-neutral) → internal [−1,+1] knob
            h0 = haskey(params, "hilliness") ? parse(Float64, params["hilliness"]) : HILLINESS_DEFAULT_0_100
            hilliness = clamp((h0 - 50.0) / 50.0, -1.0, 1.0)
            from = Coord(parse(Float64, params["fromlat"]), parse(Float64, params["fromlon"]))
            to = Coord(parse(Float64, params["tolat"]), parse(Float64, params["tolon"]))
            g = load_graph(mgr.root, gspec)
            idx = build_grid_index(g)
            # scenic is always maximised; load ingredients when built (else only the Fast option)
            scenic = nothing
            sspec = scenic_spec(region; source_pbf = mgr.source_pbf, graph_hash = version_hash(gspec))
            status(mgr.root, sspec).valid && (scenic = load_region_scenic(mgr.root, region; source_pbf = mgr.source_pbf))
            opts = suggest_routes(g, idx, p, from, to; scenic = scenic, hilliness = hilliness)
            isempty(opts) && return (404, JSON3.write(Dict("error" => "no route found under profile $(p.name)")))
            return (200, JSON3.write(_route_set_geojson(opts)))
        elseif method == "GET" && path == "/scenic/field"
            region = _region_from_params(params)
            gspec = graph_spec(region; source_pbf = mgr.source_pbf)
            sspec = scenic_spec(region; source_pbf = mgr.source_pbf, graph_hash = version_hash(gspec))
            status(mgr.root, sspec).valid ||
                return (404, JSON3.write(Dict("error" => "scenic not built for this area — process it first")))
            layer = Symbol(get(params, "layer", "diversity"))
            f = load_scenic_field(mgr.root, region; source_pbf = mgr.source_pbf, layer = layer)
            return (200, JSON3.write(_field_geojson(f)))
        end
        return (404, JSON3.write(Dict("error" => "not found: $method $path")))
    catch err
        return (400, JSON3.write(Dict("error" => sprint(showerror, err))))
    end
end

# --- Oxygen shim ---------------------------------------------------------------------------

# Merge query string + (POST) JSON body into a string-keyed dict for the dispatcher.
function _params(req)
    p = Dict{String,String}()
    for (k, v) in HTTP.queryparams(HTTP.URI(req.target))
        p[k] = v
    end
    if req.method == "POST" && !isempty(req.body)
        try
            j = JSON3.read(String(req.body))
            for (k, v) in pairs(j)
                p[string(k)] = string(v)
            end
        catch
            # leave params as-is; the dispatcher will report the missing fields
        end
    end
    return p
end

_resp((code, body)) = HTTP.Response(code, ["Content-Type" => "application/json"], body)

"Register API routes on Oxygen's default router, delegating to `route`."
function register_routes!(mgr::JobManager)
    @get "/" req -> HTTP.Response(200, ["Content-Type" => "text/html; charset=utf-8"], PREVIEW_HTML)
    @get "/data" req -> _resp(route(mgr, "GET", "/data", _params(req)))
    @get "/estimate" req -> _resp(route(mgr, "GET", "/estimate", _params(req)))
    @get "/state" req -> _resp(route(mgr, "GET", "/state", _params(req)))
    @get "/route" req -> _resp(route(mgr, "GET", "/route", _params(req)))
    @get "/scenic/field" req -> _resp(route(mgr, "GET", "/scenic/field", _params(req)))
    @post "/jobs" req -> _resp(route(mgr, "POST", "/jobs", _params(req)))
    @get "/jobs" req -> _resp(route(mgr, "GET", "/jobs", _params(req)))
    @get "/jobs/{id}" (req, id::Int) -> _resp(route(mgr, "GET", "/jobs/$id", _params(req)))
    @post "/route-job" req -> _resp(route(mgr, "POST", "/route-job", _params(req)))
    @get "/route-job/{id}" (req, id::Int) -> _resp(route(mgr, "GET", "/route-job/$id", _params(req)))
    return nothing
end

"""
    preview_manager(root, source_pbf) -> JobManager

A JobManager whose jobs build the FULL area artifact (graph + scenic). The preview's
"process area" submits these. Pair with `serve_api` to run the interactive map.
"""
preview_manager(root::AbstractString, source_pbf::AbstractString) =
    JobManager(root, source_pbf;
               build_fn = (payload, report) -> payload isa RouteRequest ?
                   run_route_job(root, source_pbf, payload; report = report) :
                   build_region_full(root, payload; source_pbf = source_pbf, report = report))

"""
    serve_api(mgr; host=\"127.0.0.1\", port=8080, async=true)

Start the job worker and the Oxygen HTTP server. With `async=true` returns immediately (server
runs in the background); call `stop_api()` to shut down.
"""
function serve_api(mgr::JobManager; host::AbstractString = "127.0.0.1", port::Int = 8080, async::Bool = true)
    start!(mgr)
    register_routes!(mgr)
    return serve(; host = host, port = port, show_banner = false, async = async)
end

"Stop the Oxygen HTTP server."
stop_api() = terminate()
