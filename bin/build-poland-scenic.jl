#!/usr/bin/env julia
#
# Check & fill the scenic cache for ALL of Poland — the three scenic ingredients at once:
# nature DIVERSITY, QUIETNESS, and HILLINESS (terrain). One scenic artifact holds all three.
#
#   mise exec -- julia --project=. bin/build-poland-scenic.jl
#
# Tiles Poland into a stable grid and, for each tile, builds (or reuses) the graph + scenic
# artifact. Resume-safe: already-built tiles are skipped, so re-running only fills the gaps.
# The run prints an upfront audit (how many tiles are cached vs still to build, and a rough time
# estimate) BEFORE doing any work.
#
# HILLINESS quality depends on elevation: the build uses the precise GUGiK bare-earth DTM wherever
# prefetched chunks overlap a tile (via the chunk mosaic), else SRTM. Run the DTM fetch FIRST
# (`make fetch-dtm-country` [+ `fetch-dtm-country-1m`]) for precise relief.
#
# Requires $LLM_OSM/poland-latest.osm.pbf (same as the CLI build/scenic commands).
#
# Knobs (env):
#   SCENIC_BBOX       "minlat,minlon,maxlat,maxlon" to fill a sub-area (default: all Poland)
#   SCENIC_TILE_DEG   tile size in degrees (default 0.5 ≈ 56×34 km; smaller = lighter per-tile RAM)
#   SCENIC_FORCE      set (≠0) to rebuild even cached tiles
#   SCENIC_DRY_RUN    set (≠0) to only print the check summary and exit (no building)

using CyclingRouter
using Printf
const M = CyclingRouter

parse_bbox(s) = (p = parse.(Float64, split(s, ",")); BBox(p[1], p[2], p[3], p[4]))

# Same generous Poland box as the DTM prefetch (tiles over sea / abroad just build tiny/empty graphs).
const POLAND = BBox(49.00, 14.07, 54.84, 24.15)
const AREA   = haskey(ENV, "SCENIC_BBOX") ? parse_bbox(ENV["SCENIC_BBOX"]) : POLAND
const STEP   = parse(Float64, get(ENV, "SCENIC_TILE_DEG", "0.5"))
const FORCE  = get(ENV, "SCENIC_FORCE", "0") != "0"
const DRY    = get(ENV, "SCENIC_DRY_RUN", "0") != "0"
const PBF    = joinpath(get(ENV, "LLM_OSM", ""), "poland-latest.osm.pbf")

# Tiles snapped to a stable global STEP grid, so tile keys are reproducible across runs (a resumed
# run hits the exact same artifacts). Integer-centidegree names keep slugs clean & collision-free.
function scenic_tiles(b::BBox, step::Float64)
    out = Region[]
    lat = floor(b.min_lat / step) * step
    while lat < b.max_lat - 1e-9
        lon = floor(b.min_lon / step) * step
        while lon < b.max_lon - 1e-9
            bb = BBox(lat, lon, lat + step, lon + step)
            name = @sprintf("pl_%d_%d", round(Int, lat * 100), round(Int, lon * 100))
            push!(out, Region(name, bb))
            lon += step
        end
        lat += step
    end
    return out
end

# Is a tile's scenic artifact already built & valid? (Needs a valid graph, then the scenic keyed to it.)
function scenic_built(root, region)
    gspec = graph_spec(region; source_pbf = PBF)
    status(root, gspec).valid || return false
    sspec = scenic_spec(region; source_pbf = PBF, graph_hash = version_hash(gspec))
    return status(root, sspec).valid
end

function main()
    isfile(PBF) || error("source PBF not found: $PBF (set \$LLM_OSM)")
    root = default_store_root()
    ts = scenic_tiles(AREA, STEP)
    n = length(ts)
    total_km2 = sum(area_km2(r.bbox) for r in ts)

    # Upfront check: how much is already cached, how much is left, and a rough time to fill it.
    todo = FORCE ? ts : [r for r in ts if !scenic_built(root, r)]
    n_done = n - length(todo)
    est_secs = sum(todo; init = 0.0) do r
        a = area_km2(r.bbox)
        (M.GRAPH_FIXED_S + a * M.GRAPH_RATE_S_PER_KM2) + (M.SCENIC_FIXED_S + a * M.SCENIC_RATE_S_PER_KM2)
    end

    println("scenic cache — check & fill (nature diversity · quietness · hilliness)")
    println("  area      : $(round(AREA.min_lat,digits=2)),$(round(AREA.min_lon,digits=2)) → " *
            "$(round(AREA.max_lat,digits=2)),$(round(AREA.max_lon,digits=2))")
    println("  tiles     : $n × $(STEP)°   (~$(round(Int, total_km2)) km²)")
    println("  built     : $n_done/$n already cached — skipped")
    println("  to build  : $(length(todo)) tiles  ≈ $(M.format_duration(est_secs)) (rough, fixed-cost dominated)")
    println("  elevation : $(cached_dtm_sampler(AREA) === nothing ? "SRTM (no GUGiK DTM cached — fetch it for precise hilliness)" : "GUGiK DTM where cached, else SRTM")")
    println("  store     : $root")
    println("  resume    : re-run any time — cached tiles are skipped; Ctrl-C is safe")
    println(repeat("─", 72))

    if DRY
        println("DRY RUN — $(length(todo)) tile(s) would be built. Unset SCENIC_DRY_RUN to build.")
        return
    end
    isempty(todo) && (println("Nothing to do — the whole area is already cached."); return)

    t0 = time()
    built = reused = failed = 0
    prog(i) = msg -> print("\r  tile $i/$n · ", rpad(msg, 60))
    for (i, r) in enumerate(ts)
        (!FORCE && scenic_built(root, r)) && (reused += 1; continue)
        try
            res = build_region_full(root, r; source_pbf = PBF, force = FORCE, report = prog(i))
            res.built ? (built += 1) : (reused += 1)
        catch e
            failed += 1
            print("\r")
            @warn "tile $i skipped" tile = r.name bbox = r.bbox err = sprint(showerror, e)
        end
        @printf("\r[%4d/%d %5.1f%%] built=%d reused=%d failed=%d  elapsed=%s%s\n",
                i, n, 100i / n, built, reused, failed, M.format_duration(time() - t0), " "^16)
    end

    println(repeat("─", 72))
    @printf("DONE: %d built, %d reused, %d failed in %s\n",
            built, reused, failed, M.format_duration(time() - t0))
end

main()
