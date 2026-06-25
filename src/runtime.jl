# Task runtime — the management surface over the artifact store.
#
# A "task" is: build one region's graph artifact. Everything Olek asked for falls out of the
# store + a small cost model:
#   - state(region)        → is it built / valid / how big        (from `status`)
#   - estimate(region)     → {seconds, bytes} BEFORE building     (cost model)
#   - data_on_disk()       → how much have we already got         (from `scan`)
#   - build_region_graph() → run it, recording actuals so the cost model self-calibrates
#
# The cost model is area-based and self-improving: each build records its area and wall-time in
# meta.json; `estimate` averages recorded actuals (bytes/km², s/km²) and falls back to seed
# constants (measured on the Poznań box) until real builds exist. It is density-naive (urban
# builds heavier than rural per km²), so the estimate is a rough preview, not a promise.

# KM_PER_DEGREE, the cost-model seeds, and the byte seeds are defined in constants.jl.

"""
    area_km2(b::BBox) -> Float64

Approximate area of a bbox in km² (equirectangular, longitude scaled by mid-latitude cosine).
"""
function area_km2(b::BBox)
    midlat = (b.min_lat + b.max_lat) / 2
    height = (b.max_lat - b.min_lat) * KM_PER_DEGREE
    width = (b.max_lon - b.min_lon) * KM_PER_DEGREE * cosd(midlat)
    return height * width
end

"The standard graph `ArtifactSpec` for a region (kind=:graph, current routable filter)."
graph_spec(region::Region; source_pbf::AbstractString) =
    ArtifactSpec(region, :graph; source_pbf = source_pbf, osmium_filter = ROUTABLE_FILTER_VERSION)

"State of a region's graph artifact (thin wrapper over `status`)."
region_state(root::AbstractString, region::Region; source_pbf::AbstractString) =
    status(root, graph_spec(region; source_pbf = source_pbf))

# Average (seconds/km², bytes/km²) from recorded actuals of one artifact KIND; `nothing` if none.
function _calibration_for(root::AbstractString, kind)
    area = 0.0
    secs = 0.0
    bytes = 0
    for a in scan(root)
        m = a.meta
        get(m, :kind, "") == String(kind) || continue
        if haskey(m, :area_km2) && haskey(m, :build_seconds) && m.area_km2 > 0
            area += m.area_km2
            secs += m.build_seconds
            bytes += a.bytes
        end
    end
    return area > 0 ? (secs / area, bytes / area) : nothing
end

# Bytes/km² from recorded actuals of `kind`, else the seed (+ whether it was calibrated).
function _bytes_per_km2(root, kind, seed)
    r = _calibration_for(root, kind)
    return r === nothing ? (seed, false) : (r[2], true)
end

"""
    estimate_build(root, region) -> (; area_km2, seconds, bytes, calibrated)

Predict the GRAPH build cost: time = fixed + small area term; disk = area × bytes/km² (calibrated
from recorded graph actuals when available).
"""
function estimate_build(root::AbstractString, region::Region)
    a = area_km2(region.bbox)
    bpkm2, cal = _bytes_per_km2(root, :graph, SEED_BYTES_PER_KM2)
    return (area_km2 = a, seconds = GRAPH_FIXED_S + a * GRAPH_RATE_S_PER_KM2,
            bytes = round(Int, a * bpkm2), calibrated = cal)
end

"""
    estimate_full(root, region) -> (; area_km2, graph_seconds, scenic_seconds, total_seconds, bytes, dtm_cached, calibrated)

Predict the FULL area cost (graph + scenic). Time = fixed-dominated per stage; disk = area-linear.
The interactive build does NOT block on a GUGiK download — it uses the cached DTM if present, else
SRTM — so the slow download is not in the time estimate; `dtm_cached` just flags which terrain
source this area will use (prefetch the DTM out-of-band for precise terrain).
"""
function estimate_full(root::AbstractString, region::Region)
    a = area_km2(region.bbox)
    gb, gc = _bytes_per_km2(root, :graph, SEED_BYTES_PER_KM2)
    sb, sc = _bytes_per_km2(root, :scenic, SEED_SCENIC_BYTES_PER_KM2)
    gsec = GRAPH_FIXED_S + a * GRAPH_RATE_S_PER_KM2
    ssec = SCENIC_FIXED_S + a * SCENIC_RATE_S_PER_KM2
    return (area_km2 = a, graph_seconds = gsec, scenic_seconds = ssec, total_seconds = gsec + ssec,
            bytes = round(Int, a * (gb + sb)), dtm_cached = dtm_cached(region.bbox), calibrated = gc && sc)
end

# Does bbox A contain bbox B (small tolerance for float noise)?
_bbox_contains(A::BBox, B::BBox; tol = 1e-9) =
    A.min_lat ≤ B.min_lat + tol && A.min_lon ≤ B.min_lon + tol &&
    A.max_lat ≥ B.max_lat - tol && A.max_lon ≥ B.max_lon - tol

"""
    canonical_region(region; snap_deg=VIEW_SNAP_DEG, pad_deg=VIEW_PAD_DEG) -> Region

Stabilise an arbitrary viewport into a reusable build region: snap each edge OUTWARD to a
`snap_deg` grid, then pad by `pad_deg`. Identical views (across reloads / zoom / pan) collapse to
one region — so one cached artifact — and the pad gives the router room to leave the visible box.
"""
function canonical_region(region::Region; snap_deg::Real = VIEW_SNAP_DEG, pad_deg::Real = VIEW_PAD_DEG)
    b = region.bbox
    return Region(region.name, BBox(floor(b.min_lat / snap_deg) * snap_deg - pad_deg,
                                    floor(b.min_lon / snap_deg) * snap_deg - pad_deg,
                                    ceil(b.max_lat / snap_deg) * snap_deg + pad_deg,
                                    ceil(b.max_lon / snap_deg) * snap_deg + pad_deg))
end

"""
    find_covering_region(root, bbox; source_pbf, kind=:graph) -> Union{Region,Nothing}

Scan the store for a BUILT artifact of `kind` (same source PBF) whose bbox already CONTAINS `bbox`,
so it can be reused instead of building anew. Returns the smallest such region (least over-coverage)
or `nothing`. This is what lets a reload / panned view reuse existing cached files.
"""
function find_covering_region(root::AbstractString, bbox::BBox; source_pbf::AbstractString, kind::Symbol = :graph)
    best = nothing
    best_area = Inf
    for a in scan(root)
        try
            a.meta.kind == String(kind) || continue
            basename(String(a.meta.source_pbf)) == basename(source_pbf) || continue
            rb = a.meta.region.bbox
            cb = BBox(Float64(rb.min_lat), Float64(rb.min_lon), Float64(rb.max_lat), Float64(rb.max_lon))
            _bbox_contains(cb, bbox) || continue
            ar = area_km2(cb)
            ar < best_area && (best_area = ar; best = Region(String(a.meta.region.name), cb))
        catch
            continue                # ignore any artifact whose meta we can't read in this shape
        end
    end
    return best
end

"""
    resolve_region(root, region; source_pbf) -> (; region, reused)

Map a raw viewport `region` to the region to actually use: an existing covering artifact if one is
present (`reused=true`), else the canonical snapped+padded region to build (`reused=false`).
"""
function resolve_region(root::AbstractString, region::Region; source_pbf::AbstractString)
    cov = find_covering_region(root, region.bbox; source_pbf = source_pbf)
    cov === nothing ? (region = canonical_region(region), reused = false) : (region = cov, reused = true)
end

"""
    data_on_disk(root=default_store_root()) -> (; count, bytes, artifacts)

How much built data the store already holds: artifact count, total bytes, and the raw scan.
"""
function data_on_disk(root::AbstractString = default_store_root())
    arts = scan(root)
    return (count = length(arts), bytes = sum(a -> a.bytes, arts; init = 0), artifacts = arts)
end

"""
    build_region_graph(root, region; source_pbf, force=false, workdir=mktempdir()) -> (; spec, dir, built, seconds)

The task itself: ingest → build → serialize one region's graph, build-or-reuse via the store.
On a cache hit it does not re-render (`built=false`). On a build it records `area_km2`,
`build_seconds`, `rideable_ways`, and node/edge counts into meta.json so future estimates
calibrate against reality.
"""
function build_region_graph(root::AbstractString, region::Region;
                            source_pbf::AbstractString, force::Bool = false,
                            workdir::AbstractString = mktempdir(),
                            report::Function = (_) -> nothing)
    spec = graph_spec(region; source_pbf = source_pbf)
    a = area_km2(region.bbox)
    t0 = time()
    r = ensure_artifact(root, spec; force = force) do dir, _spec
        report("clip + parse OSM roads")
        res = ingest(region; source_pbf = source_pbf, workdir = workdir)
        report("contract road graph")
        g = build_graph(res.nodes, res.ways)
        report("serialize graph")
        dims = write_graph_files(dir, g)
        merge!(dims, Dict{String,Any}(
            "area_km2"      => round(a, digits = 2),
            "build_seconds" => round(time() - t0, digits = 2),
            "rideable_ways" => length(res.rideable),
        ))
        dims
    end
    return (spec = spec, dir = r.dir, built = r.built, seconds = round(time() - t0, digits = 2))
end

"Human-readable byte size (e.g. \"15.2 MB\")."
function format_bytes(n::Real)
    n < 1024 && return "$(round(Int, n)) B"
    units = ("KB", "MB", "GB", "TB")
    x = float(n) / 1024
    for u in units
        x < 1024 && return string(round(x, digits = 2), " ", u)
        x /= 1024
    end
    return string(round(x * 1024, digits = 2), " PB")
end

"Human-readable duration (e.g. \"2.3 s\", \"4.1 min\", \"1.2 h\")."
function format_duration(seconds::Real)
    seconds < 90 && return string(round(seconds, digits = 1), " s")
    seconds < 5400 && return string(round(seconds / 60, digits = 1), " min")
    return string(round(seconds / 3600, digits = 1), " h")
end
