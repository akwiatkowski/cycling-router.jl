#!/usr/bin/env julia
#
# Bulk-prefetch the GUGiK NMT bare-earth DTM for ALL of Poland into the per-region cache.
#
#   mise exec -- julia --project=. bin/fetch-poland-dtm.jl
#
# This warms the DTM cache (`$LLM_INPUT/geo/dtm/`) so later per-region scenic builds are
# instant. It walks a fixed grid of chunks over Poland and calls `fetch_region_dtm` on each —
# which fetches native-1 m WCS tiles (concurrently), downsamples to `resolution_m`, and stores
# a compact gzipped Int16-decimeter grid.
#
# ⚠️  SCALE: the WCS only serves native 1 m, throttled to ~1 MB/s/connection (~3 MB/s aggregate).
#     Poland is ~312,000 km² × ~4.2 MB/km² of 1 m source ≈ **1.3 TB to transfer** (we keep only
#     the ~1 GB downsampled result). At ~3 MB/s that is a **multi-day** download. It is fully
#     RESUME-SAFE: re-run any time — already-cached chunks are skipped instantly.
#
# FUTURE (faster all-Poland path): GUGiK also publishes the NMT as BULK DOWNLOADABLE FILES via
#     its file repository (per-arkusz GeoTIFF/ASC archives, and ready EPSG:2180 mosaics), which
#     would be far faster than tile-by-tile WCS for the whole country. The WCS path here is the
#     right tool for LAZY PER-REGION fetch (the common case); a bulk-file importer is only worth
#     building if we genuinely need all 312k km² warmed. See the project plan for the TODO.
#
# Knobs (env):
#   DTM_CHUNK_DEG   chunk size in degrees (default 0.10 ≈ 8×11 km, ~25 native tiles/chunk)
#   DTM_RES_M       output resolution in meters (default DTM_DEFAULT_RESOLUTION_M = 10)
#   DTM_BBOX        "minlat,minlon,maxlat,maxlon" to prefetch a sub-area instead of all Poland

using CyclingRouter
using Printf
const M = CyclingRouter

# Poland bounding box (WGS84), generous enough to cover the whole country. The grid will include
# chunks over sea / neighbouring countries with no NMT coverage — those fail fast and are skipped.
const POLAND = BBox(49.00, 14.07, 54.84, 24.15)

parse_bbox(s) = (p = parse.(Float64, split(s, ",")); BBox(p[1], p[2], p[3], p[4]))

const AREA  = haskey(ENV, "DTM_BBOX") ? parse_bbox(ENV["DTM_BBOX"]) : POLAND
const STEP  = parse(Float64, get(ENV, "DTM_CHUNK_DEG", "0.10"))
const RES_M = parse(Float64, get(ENV, "DTM_RES_M", string(DTM_DEFAULT_RESOLUTION_M)))
const SANITY = get(ENV, "DTM_SANITY", "1") != "0"   # cross-check each chunk against SRTM (1=on)
# Bulk-prefetch fetch effort: gentler concurrency + more retries than interactive use, since a
# multi-day run can afford patience and we want COMPLETE GUGiK coverage (strict — no SRTM gaps).
const CONC    = parse(Int, get(ENV, "DTM_CONCURRENCY", "3"))
const RETRIES = parse(Int, get(ENV, "DTM_RETRIES", "6"))
# Provider order to try, comma-separated (e.g. "gugik5m" for 5 m only, skipping the 1 m WCS fallback).
const SOURCES = Symbol.(strip.(split(get(ENV, "DTM_SOURCES", "gugik5m,gugik1m"), ",")))

# Enumerate chunk bboxes snapped to a global STEP grid, so chunk keys are stable across runs
# (a resumed run hits the exact same cache files).
function chunk_bboxes(b::BBox, step::Float64)
    out = BBox[]
    lat = floor(b.min_lat / step) * step
    while lat < b.max_lat - 1e-9
        lon = floor(b.min_lon / step) * step
        while lon < b.max_lon - 1e-9
            push!(out, BBox(lat, lon, lat + step, lon + step))
            lon += step
        end
        lat += step
    end
    return out
end

function main()
    chunks = chunk_bboxes(AREA, STEP)
    n = length(chunks)
    total_km2 = sum(area_km2(c) for c in chunks)

    # Upfront cache audit — how much is left to fetch, and (crucially for the 1 m gap-fill) HOW BIG
    # that transfer is BEFORE we commit to it. Only MISSING chunks cost bandwidth; already-cached
    # ones are skipped instantly. Source transfer rate (measured): 1 m native WCS tiles ≈ 4.2 MB/km²,
    # 5 m static `.asc` sheets ≈ 0.23 MB/km² (~18× smaller) — so the estimate depends on the source.
    is5m_only = SOURCES == [:gugik5m]
    is1m_only = SOURCES == [:gugik1m]
    missing_chunks = [c for c in chunks if !dtm_cached(c; resolution_m = RES_M)]
    n_missing = length(missing_chunks)
    missing_km2 = sum(area_km2(c) for c in missing_chunks; init = 0.0)
    rate_mb_per_km2 = is1m_only ? 4.2 : 0.23
    est_transfer = round(Int, missing_km2 * rate_mb_per_km2 * 1e6)
    src_note = is5m_only ? "5 m only (no 1 m fallback)" :
               is1m_only ? "1 m only — WCS gap-fill for what 5 m couldn't cover" :
               "5 m preferred → 1 m fallback"

    println("GUGiK NMT prefetch")
    println("  area      : $(round(AREA.min_lat,digits=2)),$(round(AREA.min_lon,digits=2)) → " *
            "$(round(AREA.max_lat,digits=2)),$(round(AREA.max_lon,digits=2))")
    println("  chunks    : $n × $(STEP)°   (~$(round(Int, total_km2)) km², $(RES_M) m output)")
    println("  cached    : $(n - n_missing)/$n already on disk — skipped instantly")
    println("  to fetch  : $n_missing chunks (~$(round(Int, missing_km2)) km²) ≈ " *
            "$(M.format_bytes(est_transfer)) of $(is1m_only ? "1 m" : "5 m") source")
    println("  cache dir : $(dtm_cache_dir())")
    println("  source    : $(join(SOURCES, " → "))  ($src_note)")
    println("  resume    : re-run any time — Ctrl-C is safe, cached chunks are never re-fetched")
    println("  mode      : strict — a chunk with any failed tile is retried next run, never SRTM-filled " *
            "($(CONC) conn, $(RETRIES) retries/tile)")
    SANITY && println("  sanity    : each chunk cross-checked vs SRTM (re-fetched once if it diverges)")
    println(repeat("─", 72))

    t0 = time()
    done = failed = cached = suspicious = 0
    bytes = 0
    km2_built = 0.0
    fetch_time = 0.0
    fetched = 0

    # Transient within-chunk status (per-tile fetch progress), overwritten in place via \r.
    prog(i) = msg -> print("\r  chunk $i/$n · ", rpad(msg, 60))

    for (i, c) in enumerate(chunks)
        tchunk = @elapsed try
            # strict: a chunk with ANY failed tile errors out (not cached) → retried on the next
            # run, never silently filled with coarser SRTM. The build/preview path stays lenient.
            p = fetch_region_dtm(c; resolution_m = RES_M, report = prog(i), sources = SOURCES,
                                 concurrency = CONC, retries = RETRIES, strict = true)
            # SRTM cross-check (validates cached chunks too); re-fetch ONCE if it looks corrupt.
            if SANITY
                chk = sanity_check_dtm(p)
                if !chk.ok
                    suspicious += 1
                    md = isnan(chk.mean_abs_diff) ? "n/a" : string(round(chk.mean_abs_diff, digits = 1), "m")
                    @warn "chunk $i diverges from SRTM — re-fetching" bbox = c void = round(chk.void_frac, digits = 2) meandiff = md
                    p = fetch_region_dtm(c; resolution_m = RES_M, force = true, report = prog(i), sources = SOURCES,
                                         concurrency = CONC, retries = RETRIES, strict = true)
                    sanity_check_dtm(p).ok || @warn "chunk $i still off after re-fetch — left for review" bbox = c
                end
            end
            bytes += filesize(p)
            km2_built += area_km2(c)
            done += 1
        catch e
            failed += 1
            @warn "chunk $i skipped" bbox = c err = sprint(showerror, e)
        end
        was_cached = tchunk < 1.0                        # resume hit (+ sanity sample) returns near-instantly
        was_cached ? (cached += 1) : (fetched += 1; fetch_time += tchunk)

        # Predicted total final cache size: extrapolate bytes/km² from what we've built so far.
        pred = km2_built > 0 ? round(Int, bytes / km2_built * total_km2) : 0
        # ETA from the average cost of an actually-fetched chunk (cached ones are ~free).
        eta = fetched > 0 ? fetch_time / fetched * (n - i) : 0.0
        @printf("\r[%4d/%d %5.1f%%] ok=%d cached=%d susp=%d fail=%d  cache=%s  pred-total≈%s  elapsed=%s  eta=%s%s\n",
                i, n, 100i / n, done, cached, suspicious, failed, M.format_bytes(bytes),
                M.format_bytes(pred), M.format_duration(time() - t0), M.format_duration(eta), " "^12)
    end

    println(repeat("─", 72))
    @printf("DONE: %d built (%d from cache), %d suspicious, %d failed — %s on disk in %s\n",
            done, cached, suspicious, failed, M.format_bytes(bytes), M.format_duration(time() - t0))
end

main()
