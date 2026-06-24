# HTTP API server (Oxygen.jl) over the task runtime + job manager.
#
# Long-lived process exposing the build tool: estimate cost, inspect state/inventory, and
# submit async build jobs. Low concurrency expected (matches the design). The request dispatch
# is a PURE function `route(mgr, method, path, params) -> (code, json)` so it's unit-testable
# without binding a socket; the Oxygen layer is a thin shim that extracts params and delegates.

using Oxygen: @get, @post, serve, terminate
import HTTP
import JSON3

# Interactive MapLibre preview page (served at GET /). Vanilla JS, OSM raster base tiles.
# Workflow: pan/zoom to frame an area → "Process this view" (builds graph + scenic async) →
# toggle the diversity/quietness heatmap → click A then B → "Route" with a profile + adventurousness.
const PREVIEW_HTML = raw"""<!DOCTYPE html>
<html><head><meta charset="utf-8"><title>CyclingRouter preview</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<link href="https://unpkg.com/maplibre-gl@4.7.1/dist/maplibre-gl.css" rel="stylesheet"/>
<script src="https://unpkg.com/maplibre-gl@4.7.1/dist/maplibre-gl.js"></script>
<style>
  body{margin:0;font:13px system-ui,sans-serif}
  #map{position:absolute;top:0;bottom:0;left:0;right:320px}
  #panel{position:absolute;top:0;bottom:0;right:0;width:320px;overflow:auto;padding:12px;box-sizing:border-box;background:#f7f7f8;border-left:1px solid #ddd}
  h3{margin:14px 0 6px}
  button{margin:2px 0;padding:5px 9px;cursor:pointer}
  .row{margin:4px 0}
  #status{font-size:12px;color:#444;white-space:pre-wrap;min-height:1.2em}
  #stats{font-size:12px;background:#fff;border:1px solid #e0e0e0;padding:8px;border-radius:4px}
  label{display:inline-block}
  .a{color:#1a7f37;font-weight:bold}.b{color:#b3261e;font-weight:bold}
</style></head><body>
<div id="map"></div>
<div id="panel">
  <h3>1. Area</h3>
  <div class="row"><input id="name" value="preview" size="14"> <button id="process">Process this view</button></div>
  <div id="status">Pan/zoom to your area, then Process.</div>
  <div id="estimate" style="font-size:12px;color:#666;margin-top:4px"></div>
  <h3>2. Scenic field</h3>
  <div class="row">
    <button data-layer="diversity">Diversity</button>
    <button data-layer="quiet">Quietness</button>
    <button id="hideField">Hide</button>
  </div>
  <h3>3. Route</h3>
  <div class="row"><button id="pickA">Pick <span class="a">A</span></button> <button id="pickB">Pick <span class="b">B</span></button></div>
  <div class="row">Profile:
    <select id="profile"><option>gravel</option><option>road</option><option>mtb</option><option>hike</option><option>trekking</option></select>
  </div>
  <div class="row">Adventurousness: <input id="adv" type="range" min="0" max="1" step="0.1" value="0"> <span id="advv">0</span></div>
  <div class="row"><button id="route">Route A → B</button></div>
  <h3>Result</h3>
  <div id="stats">—</div>
</div>
<script>
const style={version:8,sources:{osm:{type:'raster',tiles:['https://tile.openstreetmap.org/{z}/{x}/{y}.png'],tileSize:256,attribution:'© OpenStreetMap'}},layers:[{id:'osm',type:'raster',source:'osm'}]};
const map=new maplibregl.Map({container:'map',style,center:[16.93,52.41],zoom:11});
let region=null, A=null, B=null, mA=null, mB=null, pick=null;
const $=id=>document.getElementById(id), status=t=>$('status').textContent=t;

map.on('load',()=>{
  map.addSource('field',{type:'geojson',data:{type:'FeatureCollection',features:[]}});
  map.addLayer({id:'field',type:'fill',source:'field',paint:{'fill-opacity':0.45,
    'fill-color':['interpolate',['linear'],['get','score'],0,'#d7301f',0.5,'#fee08b',1,'#1a9850']}});
  map.addSource('route',{type:'geojson',data:{type:'FeatureCollection',features:[]}});
  map.addLayer({id:'route',type:'line',source:'route',paint:{'line-color':'#0050ff','line-width':5,'line-opacity':0.85}});
});

function regionParams(){const b=map.getBounds();return {name:$('name').value||'preview',
  minlat:b.getSouth(),minlon:b.getWest(),maxlat:b.getNorth(),maxlon:b.getEast()};}
function qs(o){return Object.entries(o).map(([k,v])=>k+'='+encodeURIComponent(v)).join('&');}

async function refreshEstimate(){
  try{const r=await fetch('/estimate?'+qs(regionParams()));if(!r.ok)return;const e=await r.json();
    $('estimate').textContent='view ≈ '+e.area_km2+' km² · est ~'+e.seconds+'s to process ('+Math.round(e.bytes/1e6)+' MB)'+(e.calibrated?'':' [seed est]');
  }catch(_){}}
map.on('moveend',refreshEstimate); map.on('load',refreshEstimate);

function renderJob(id,j){
  let s='job #'+id+': '+j.status;
  if(j.stage&&j.status==='running') s+='\n▸ '+j.stage;
  if(j.elapsed!==undefined){s+='\n'+j.elapsed+'s elapsed';if(j.est_seconds)s+=' / ~'+j.est_seconds+'s est';}
  if(j.log&&j.log.length) s+='\n'+j.log.map(l=>'  '+Math.round(l.t)+'s · '+l.stage).join('\n');
  return s;
}
$('process').onclick=async()=>{
  region=regionParams();
  status('Submitting…');
  const r=await fetch('/jobs',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(region)});
  const {id,est_seconds}=await r.json();
  status('Processing job #'+id+'  (~'+est_seconds+'s estimated)…');
  const poll=setInterval(async()=>{
    const j=await(await fetch('/jobs/'+id)).json();
    if(j.status==='done'){clearInterval(poll);status(renderJob(id,j)+'\n✓ ready — toggle a field or route A→B.');}
    else if(j.status==='failed'){clearInterval(poll);status(renderJob(id,j)+'\nFAILED: '+(j.error||''));}
    else status(renderJob(id,j));
  },1200);
};

document.querySelectorAll('[data-layer]').forEach(btn=>btn.onclick=async()=>{
  if(!region){status('Process an area first.');return;}
  status('Loading '+btn.dataset.layer+' field…');
  const res=await fetch('/scenic/field?'+qs({...region,layer:btn.dataset.layer}));
  if(!res.ok){status('Field error: '+(await res.json()).error);return;}
  map.getSource('field').setData(await res.json());
  status(btn.dataset.layer+' field shown (red=low, green=high).');
});
$('hideField').onclick=()=>map.getSource('field').setData({type:'FeatureCollection',features:[]});

$('pickA').onclick=()=>{pick='A';status('Click the map to set A.');};
$('pickB').onclick=()=>{pick='B';status('Click the map to set B.');};
$('adv').oninput=e=>$('advv').textContent=e.target.value;
map.on('click',e=>{
  if(!pick)return;
  const ll=[e.lngLat.lng,e.lngLat.lat];
  if(pick==='A'){A=ll;if(mA)mA.remove();mA=new maplibregl.Marker({color:'#1a7f37'}).setLngLat(ll).addTo(map);}
  else{B=ll;if(mB)mB.remove();mB=new maplibregl.Marker({color:'#b3261e'}).setLngLat(ll).addTo(map);}
  pick=null;status('A and B: '+(A?'✓':'–')+' '+(B?'✓':'–'));
});

$('route').onclick=async()=>{
  if(!region){status('Process an area first.');return;}
  if(!A||!B){status('Pick both A and B.');return;}
  status('Routing…');
  const p={...region,profile:$('profile').value,adv:$('adv').value,
    fromlat:A[1],fromlon:A[0],tolat:B[1],tolon:B[0]};
  const res=await fetch('/route?'+qs(p));
  if(!res.ok){status('Route error: '+(await res.json()).error);return;}
  const f=await res.json();
  map.getSource('route').setData(f);
  const pr=f.properties;
  let html='<b>'+pr.length_km+' km</b> ('+pr.profile+', adv='+$('adv').value+')<br>';
  if(pr.diversity!==undefined)html+='diversity '+pr.diversity+' · quiet '+pr.quiet+'<br>';
  html+='<br>surface:<br>'+Object.entries(pr.surface_km).sort((a,b)=>b[1]-a[1]).map(([k,v])=>'· '+k+' '+v+' km').join('<br>');
  $('stats').innerHTML=html;status('Route done.');
};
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
    return Dict("type" => "Feature",
                "geometry" => Dict("type" => "LineString", "coordinates" => coords),
                "properties" => props)
end

# A scenic field as a GeoJSON FeatureCollection of (downsampled) colored cell squares.
function _field_geojson(f; stride::Int = 3, min_score::Float64 = 0.05)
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
            e = estimate_full(mgr.root, _region_from_params(params))
            return (200, JSON3.write(Dict("area_km2" => round(e.area_km2, digits = 1),
                                          "seconds" => round(e.total_seconds, digits = 1),
                                          "graph_seconds" => round(e.graph_seconds, digits = 1),
                                          "scenic_seconds" => round(e.scenic_seconds, digits = 1),
                                          "bytes" => e.bytes, "calibrated" => e.calibrated)))
        elseif method == "GET" && path == "/state"
            st = region_state(mgr.root, _region_from_params(params); source_pbf = mgr.source_pbf)
            return (200, JSON3.write(Dict("valid" => st.valid, "exists" => st.exists,
                                          "bytes" => st.bytes, "hash" => st.hash)))
        elseif method == "POST" && path == "/jobs"
            region = _region_from_params(params)
            est = estimate_full(mgr.root, region)
            id = submit!(mgr, region; label = region.name, est_seconds = est.total_seconds)
            return (202, JSON3.write(Dict("id" => id, "status" => "queued",
                                          "est_seconds" => round(est.total_seconds, digits = 1))))
        elseif method == "GET" && path == "/jobs"
            return (200, JSON3.write([job_dict(j) for j in all_jobs(mgr)]))
        elseif method == "GET" && startswith(path, "/jobs/")
            id = tryparse(Int, path[length("/jobs/")+1:end])
            id === nothing && return (400, JSON3.write(Dict("error" => "bad job id")))
            j = job_status(mgr, id)
            j === nothing && return (404, JSON3.write(Dict("error" => "no such job")))
            return (200, JSON3.write(job_dict(j)))
        elseif method == "GET" && path == "/route"
            region = _region_from_params(params)
            gspec = graph_spec(region; source_pbf = mgr.source_pbf)
            status(mgr.root, gspec).valid ||
                return (404, JSON3.write(Dict("error" => "graph not built for this area — process it first")))
            p = profile(get(params, "profile", "gravel"))
            adv = haskey(params, "adv") ? parse(Float64, params["adv"]) : 0.0
            from = Coord(parse(Float64, params["fromlat"]), parse(Float64, params["fromlon"]))
            to = Coord(parse(Float64, params["tolat"]), parse(Float64, params["tolon"]))
            g = load_graph(mgr.root, gspec)
            idx = build_grid_index(g)
            scenic = nothing
            if adv > 0
                sspec = scenic_spec(region; source_pbf = mgr.source_pbf, graph_hash = version_hash(gspec))
                status(mgr.root, sspec).valid && (scenic = load_region_scenic(mgr.root, region; source_pbf = mgr.source_pbf))
            end
            r = find_route(g, idx, p, from, to; scenic = scenic, adventurousness = adv)
            r === nothing && return (404, JSON3.write(Dict("error" => "no route found under profile $(p.name)")))
            return (200, JSON3.write(_route_geojson(r)))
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
    return nothing
end

"""
    preview_manager(root, source_pbf) -> JobManager

A JobManager whose jobs build the FULL area artifact (graph + scenic). The preview's
"process area" submits these. Pair with `serve_api` to run the interactive map.
"""
preview_manager(root::AbstractString, source_pbf::AbstractString) =
    JobManager(root, source_pbf;
               build_fn = (region, report) -> build_region_full(root, region; source_pbf = source_pbf, report = report))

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
