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

# 1° of latitude ≈ 111.32 km (mean); longitude scaled by cos(latitude). Good enough for areas.
const KM_PER_DEGREE = 111.32

# Seed cost constants, measured on the Poznań box (~486 km², ~11 s end-to-end, ~15.2 MB) on
# 2026-06-23. Used only until the store has real builds to calibrate from.
const SEED_SECONDS_PER_KM2 = 11.0 / 486
const SEED_BYTES_PER_KM2 = 15.2e6 / 486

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

# Average (seconds/km², bytes/km²) from recorded actuals in the store; seed if none yet.
function _calibration(root::AbstractString)
    area = 0.0
    secs = 0.0
    bytes = 0
    for a in scan(root)
        m = a.meta
        if haskey(m, :area_km2) && haskey(m, :build_seconds) && m.area_km2 > 0
            area += m.area_km2
            secs += m.build_seconds
            bytes += a.bytes
        end
    end
    area > 0 ? (secs / area, bytes / area, true) : (SEED_SECONDS_PER_KM2, SEED_BYTES_PER_KM2, false)
end

"""
    estimate_build(root, region) -> (; area_km2, seconds, bytes, calibrated)

Predict the time and disk cost of building `region`'s graph, BEFORE doing it. Uses recorded
actuals from the store when available (`calibrated=true`), else seed constants from the Poznań
measurement (`calibrated=false`).
"""
function estimate_build(root::AbstractString, region::Region)
    a = area_km2(region.bbox)
    spkm2, bpkm2, calibrated = _calibration(root)
    return (area_km2 = a, seconds = a * spkm2, bytes = round(Int, a * bpkm2), calibrated = calibrated)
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
                            workdir::AbstractString = mktempdir())
    spec = graph_spec(region; source_pbf = source_pbf)
    a = area_km2(region.bbox)
    t0 = time()
    r = ensure_artifact(root, spec; force = force) do dir, _spec
        res = ingest(region; source_pbf = source_pbf, workdir = workdir)
        g = build_graph(res.nodes, res.ways)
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
