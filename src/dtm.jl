# GUGiK NMT — high-resolution bare-earth DTM source (lazy, per-region, cached).
#
# Poland's national LiDAR digital terrain model (1 m, bare-earth — buildings & canopy removed,
# unlike SRTM). Fetched per region from GUGiK's WCS, downsampled server-side, reprojected to
# WGS84, quantized to Int16 and DEFLATE-compressed, then cached under `$LLM_INPUT/geo/dtm/`.
#
# Why bare-earth + per-region: SRTM is a *surface* model whose buildings/canopy add spurious
# "ruggedness" (we had to blur it). NMT is true ground. Sizes (measured): 10 m ≈ 0.7 GB for ALL
# Poland, ~1 MB per 20 km region — so lazy per-region caching is essentially free; 5 m is ~3 GB
# (only worth it for a precise climb ingredient). Needs `gdaltransform`, `curl`, `gdalwarp`.

const GUGIK_NMT_WCS = "https://mapy.geoportal.gov.pl/wss/service/PZGIK/NMT/GRID1/WCS/DigitalTerrainModelFormatTIFF"
const GUGIK_NMT_COVERAGE = "DTM_PL-KRON86-NH_TIFF"   # native 1 m, EPSG:2180
const DTM_DEFAULT_RESOLUTION_M = 10.0                # 10 m = bare-earth quality at ~0.7 GB/PL
# The server's SCALEFACTOR/SCALESIZE downsampling returns mostly-zero rasters (broken), and a
# single huge native-1 m GetCoverage is rejected — so we fetch native 1 m in small TILES and
# downsample locally. ~0.02° ≈ 2.2 km ≈ 5 Mpx/tile, within the proven-good request size.
const DTM_TILE_DEG = 0.02
# The WCS throttles each connection to ~1 MB/s (measured), but aggregate throughput scales
# near-linearly with concurrent connections up to ~6 (≈3 MB/s, where real bandwidth caps it).
# So we fetch tiles concurrently. 6 = near-max throughput while staying polite to the server.
const DTM_FETCH_CONCURRENCY = 4
# How many times to re-fetch+warp a tile before giving up on it. The server returns truncated TIFFs
# or empty replies when pushed, so a re-fetch (after a backoff) usually fixes it. A tile that fails
# every attempt is skipped (its area falls back to SRTM per-cell), not fatal to the whole region.
const DTM_TILE_RETRIES = 3
# Seconds to wait before re-attempting a failed tile, × attempt number — gives the (rate-limited /
# overloaded) WCS time to recover instead of hammering it, which is what causes the failures.
const DTM_RETRY_BACKOFF_S = 3.0

# ── 5 m provider (preferred): static ASCII-GRID sheet download ────────────────────────────────
# GUGiK also publishes NMT at 5 m as STATIC per-sheet ASCII-GRID files (PL-1992 horizontal /
# PL-EVRF2007-NH vertical, ~0.5 m error). Static files have none of the WCS overload fragility and
# are ~25× smaller than 1 m. We find the covering sheets by point-sampling the skorowidz WMS
# GetFeatureInfo (which returns each sheet's opendata `.asc` URL), then download + reproject them.
# The KRON86↔EVRF2007 vertical offset (tens of cm, ~constant) is irrelevant for terrain (slope).
const GUGIK_NMT5M_WMS = "https://mapy.geoportal.gov.pl/wss/service/PZGIK/NMT/WMS/SheetsGrid5mEVRF2007"
const GUGIK_NMT5M_LAYERS = "SkorowidzeNMT2024,SkorowidzeNMT2023,SkorowidzeNMT2022iStarsze"  # newest→oldest
const GUGIK_NMT5M_SRS = "EPSG:2180"          # PL-1992; the .asc carries no CRS, so we set it
# GetFeatureInfo sampling step (deg). A 1:5000 sheet is ~2.2 km × 2.4 km (≈0.02°×0.03°), so a step
# below that hits every covering sheet. Smaller = more index requests but no missed sheets.
const DTM5M_SAMPLE_DEG = 0.012

"DTM source providers to try, in order. 5 m (static files, reliable) first; 1 m WCS as last resort."
const DTM_SOURCES = [:gugik5m, :gugik1m]

"Verbose DTM diagnostics (per-point GetFeatureInfo outcomes, etc.) when `DTM_DEBUG` is set (≠0)."
_dtm_debug() = get(ENV, "DTM_DEBUG", "0") != "0"
# Stored as Int16 DECIMETERS (elevation × 10) → 0.1 m vertical precision. Poland's −1.8…2600 m
# becomes −18…26000, well within Int16 (±32767), leaving −32768 free as the void sentinel.
const DTM_VERTICAL_SCALE = 0.1       # meters per stored Int16 unit

"DTM cache directory: `\$LLM_INPUT/geo/dtm`."
dtm_cache_dir() = joinpath(get(ENV, "LLM_INPUT", homedir()), "geo", "dtm")

"Whether `bbox`'s DTM at `resolution_m` is already cached (so a fetch would be instant)."
dtm_cached(bbox::BBox; resolution_m::Real = DTM_DEFAULT_RESOLUTION_M) =
    isfile(joinpath(dtm_cache_dir(), @sprintf("dtm_%.4f_%.4f_%.4f_%.4f_%02dm.i16.gz",
        bbox.min_lat, bbox.min_lon, bbox.max_lat, bbox.max_lon, round(Int, resolution_m))))

# WGS84 (lon,lat) → EPSG:2180 (easting, northing) via gdaltransform.
function _to_2180(lon::Real, lat::Real)
    out = read(pipeline(`gdaltransform -s_srs EPSG:4326 -t_srs EPSG:2180`, stdin = IOBuffer("$lon $lat\n")), String)
    p = split(strip(out))
    return (parse(Float64, p[1]), parse(Float64, p[2]))
end

"""
    fetch_region_dtm(bbox; resolution_m=10, force=false, tile_deg=DTM_TILE_DEG, report=(_)->nothing) -> String

Lazily download & cache the GUGiK NMT bare-earth DTM for `bbox` (WGS84). Returns the path to a
cached gzipped raw Int16 grid (`.i16.gz`, decimeters) + `.json` geo sidecar at ~`resolution_m`.
Reuses the cache unless `force`. Resume-safe: the gz is committed last via an atomic rename, and
each provider's downloads persist between runs so a re-run only fetches what's still missing.

Tries `sources` in order (default `DTM_SOURCES`): **5 m** static `.asc` sheets (preferred —
reliable, ~25× smaller) then the **1 m** WCS tiles (last resort). Each provider yields WGS84
Float32 tiles downsampled to `resolution_m`; they're mosaicked → ×10 → Int16 decimeters → gzip,
after a degeneracy guard rejects corrupt (all-zero/void) output.
"""
# Fetch ONE native-1 m tile (EPSG:2180 GeoTIFF) for a sub-bbox via WCS GetCoverage (SUBSET only).
function _fetch_native_tile(lon1, lat1, lon2, lat2, path)
    pts = [_to_2180(lo, la) for (lo, la) in ((lon1, lat1), (lon2, lat2), (lon1, lat2), (lon2, lat1))]
    emin, emax = extrema(first.(pts))
    nmin, nmax = extrema(last.(pts))
    url = string(GUGIK_NMT_WCS, "?SERVICE=WCS&VERSION=2.0.1&REQUEST=GetCoverage&COVERAGEID=", GUGIK_NMT_COVERAGE,
                 "&SUBSET=x(", emin, ",", emax, ")&SUBSET=y(", nmin, ",", nmax, ")&FORMAT=image/tiff")
    # -f: fail on HTTP errors; --retry/--retry-all-errors: curl-level retry on transient errors AND
    # empty replies (52). Quiet (-s, no -S) + stderr to devnull — the worker handles & reports
    # failures itself. A SILENTLY truncated body still slips through; gdalwarp catches that later.
    run(pipeline(`curl -fs --retry 3 --retry-delay 2 --retry-all-errors --max-time 300 $url -o $path`,
                 stderr = devnull))
    return path
end

# --- DTM source providers ---------------------------------------------------------------------
# Each returns `(tiles, downloads)`: `tiles` = WGS84 Float32 rasters (downsampled to resolution_m)
# to mosaic; `downloads` = the persistent files to reclaim once the chunk is fully cached. On
# failure those persistent files STAY, so a re-run resumes without re-downloading the good ones.

"1 m WCS provider (last resort): fetch native-1 m tiles concurrently and downsample locally."
function _gugik1m_tiles(bbox::BBox, work, tcache, resolution_m; tile_deg, concurrency, retries, strict, report)
    deg = resolution_m / 111_320
    tiles = NTuple{4,Float64}[]                       # (lat, lon, lat2, lon2)
    lat = bbox.min_lat
    while lat < bbox.max_lat - 1e-9
        lat2 = min(lat + tile_deg, bbox.max_lat)
        lon = bbox.min_lon
        while lon < bbox.max_lon - 1e-9
            push!(tiles, (lat, lon, lat2, min(lon + tile_deg, bbox.max_lon)))
            lon += tile_deg
        end
        lat += tile_deg
    end
    ntiles = length(tiles)
    done = Threads.Atomic{Int}(0)
    report("fetch elevation — 0/$ntiles GUGiK 1m tiles (~$(round(Int, area_km2(bbox) * 4.2)) MB)")
    low_tiles = asyncmap(tiles; ntasks = concurrency) do (tlat, tlon, tlat2, tlon2)
        low = joinpath(tcache, @sprintf("t_%.4f_%.4f_%02dm.tif", tlat, tlon, round(Int, resolution_m)))
        isfile(low) &&                                # downsampled on a previous run → reuse, never re-fetch
            (report("fetch elevation — $(Threads.atomic_add!(done, 1) + 1)/$ntiles (cached tile)"); return low)
        raw = joinpath(work, @sprintf("n_%.4f_%.4f.tif", tlat, tlon))
        # Retry the whole fetch+warp: the server sometimes returns a truncated TIFF that only fails
        # when gdalwarp reads it; a re-fetch (after a backoff) is the fix. Write .part then rename.
        for attempt in 1:retries
            try
                attempt > 1 && sleep(DTM_RETRY_BACKOFF_S * (attempt - 1))
                _fetch_native_tile(tlon, tlat, tlon2, tlat2, raw)
                run(pipeline(`gdalwarp -q $raw $(low * ".part") -t_srs EPSG:4326 -tr $deg $deg -tap -r average
                              -ot Float32 -dstnodata -9999 -overwrite`, stderr = devnull))
                mv(low * ".part", low; force = true); rm(raw; force = true)
                report("fetch elevation — $(Threads.atomic_add!(done, 1) + 1)/$ntiles GUGiK 1m tiles")
                return low
            catch err
                rm(raw; force = true); rm(low * ".part"; force = true)
                attempt == retries && @warn "1m tile failed after $retries attempts" tile = (tlat, tlon)
            end
        end
        return nothing
    end
    present = String[t for t in low_tiles if t !== nothing]
    nfail = ntiles - length(present)
    strict && nfail > 0 &&
        error("$nfail/$ntiles 1m tiles failed for bbox $(bbox); $(length(present)) kept in _tiles/ for resume")
    isempty(present) && error("all $ntiles 1m tiles failed for bbox $(bbox)")
    return present, present                           # downsampled tiles persist in tcache → reclaim on success
end

# One skorowidz GetFeatureInfo at (lat, lon) → HTML listing the covering sheets' opendata .asc URLs.
function _gugik5m_getfeatureinfo(lat, lon)
    d = DTM5M_SAMPLE_DEG / 3
    url = string(GUGIK_NMT5M_WMS, "?SERVICE=WMS&VERSION=1.3.0&REQUEST=GetFeatureInfo",
                 "&LAYERS=", GUGIK_NMT5M_LAYERS, "&QUERY_LAYERS=", GUGIK_NMT5M_LAYERS,
                 "&CRS=EPSG:4326&BBOX=", lat - d, ",", lon - d, ",", lat + d, ",", lon + d,
                 "&WIDTH=101&HEIGHT=101&I=50&J=50&INFO_FORMAT=text/html&FEATURE_COUNT=30")
    return read(pipeline(`curl -fs --retry 2 --retry-all-errors --max-time 60 $url`, stderr = devnull), String)
end

"Resolve the 5 m `.asc` sheet URLs covering `bbox` by point-sampling the skorowidz WMS."
function _gugik5m_sheets(bbox::BBox; report = (_) -> nothing)
    pts = NTuple{2,Float64}[]
    lat = bbox.min_lat
    while lat <= bbox.max_lat + DTM5M_SAMPLE_DEG
        lon = bbox.min_lon
        while lon <= bbox.max_lon + DTM5M_SAMPLE_DEG
            push!(pts, (lat, lon)); lon += DTM5M_SAMPLE_DEG
        end
        lat += DTM5M_SAMPLE_DEG
    end
    np = length(pts)
    report("resolve 5m sheets — probing $np index points")
    rx = r"https://opendata\.geoportal\.gov\.pl/NumDaneWys/NMT/(\d+)/\d+_\d+_([A-Za-z0-9\-]+)\.asc"
    sheets = Dict{String,Tuple{Int,String}}()         # godło → (group, url); keep highest group (newest)
    lk = ReentrantLock()
    responded = Threads.Atomic{Int}(0)                # GetFeatureInfo returned (not a curl error)
    errored = Threads.Atomic{Int}(0)                  # GetFeatureInfo errored (HTTP fail / timeout)
    withdata = Threads.Atomic{Int}(0)                 # response had ≥1 sheet URL
    debug = _dtm_debug()
    asyncmap(pts; ntasks = DTM_FETCH_CONCURRENCY) do (plat, plon)
        html = try
            h = _gugik5m_getfeatureinfo(plat, plon); Threads.atomic_add!(responded, 1); h
        catch e
            Threads.atomic_add!(errored, 1)
            debug && @warn "5m GetFeatureInfo errored" point = (round(plat, digits = 4), round(plon, digits = 4)) err = sprint(showerror, e)
            return nothing
        end
        ms = collect(eachmatch(rx, html))
        isempty(ms) ? (debug && @info "5m point: response had no sheet URLs" point = (round(plat, digits = 4), round(plon, digits = 4)) bytes = length(html)) :
            Threads.atomic_add!(withdata, 1)
        for m in ms
            grp = parse(Int, m.captures[1])
            godlo = m.captures[2]
            lock(lk) do
                (!haskey(sheets, godlo) || sheets[godlo][1] < grp) && (sheets[godlo] = (grp, m.match))
            end
        end
        nothing
    end
    report("resolve 5m sheets — $(length(sheets)) sheets ($(responded[])/$np responded, $(errored[]) errored, $(withdata[]) with data)")
    isempty(sheets) && error("no 5m sheets for bbox $(bbox): probed $np pts → $(responded[]) responded, " *
                             "$(errored[]) errored, $(withdata[]) had sheet URLs " *
                             "(high 'errored' ⇒ WMS throttling/transient; responded-but-0-data ⇒ no 5m coverage or parse miss)")
    return String[v[2] for v in values(sheets)]
end

"5 m provider (preferred): download covering `.asc` sheets and reproject+downsample to resolution_m."
function _gugik5m_tiles(bbox::BBox, work, ascdir, resolution_m; concurrency, strict, report)
    urls = _gugik5m_sheets(bbox; report = report)
    isempty(urls) && error("no 5m sheets found for bbox $(bbox)")
    deg = resolution_m / 111_320
    n = length(urls)
    done = Threads.Atomic{Int}(0)
    report("fetch elevation — 0/$n GUGiK 5m sheets")
    res = asyncmap(urls; ntasks = concurrency) do url
        asc = joinpath(ascdir, basename(url))         # the downloaded source sheet — persists for resume
        low = joinpath(work, replace(basename(url), ".asc" => ".tif"))
        try
            if !isfile(asc)
                run(pipeline(`curl -fs --retry 3 --retry-delay 2 --retry-all-errors --max-time 300 $url -o $(asc * ".part")`, stderr = devnull))
                mv(asc * ".part", asc; force = true)
            end
            # .asc carries no CRS → set PL-1992; reproject to WGS84 + downsample to resolution_m.
            run(pipeline(`gdalwarp -q -s_srs $GUGIK_NMT5M_SRS -t_srs EPSG:4326 -tr $deg $deg -tap -r average
                          -ot Float32 -dstnodata -9999 -overwrite $asc $low`, stderr = devnull))
            report("fetch elevation — $(Threads.atomic_add!(done, 1) + 1)/$n GUGiK 5m sheets")
            return (low, asc)
        catch err
            rm(asc * ".part"; force = true); rm(low; force = true)
            @warn "5m sheet failed" sheet = basename(url)
            return nothing
        end
    end
    ok = [r for r in res if r !== nothing]
    nfail = n - length(ok)
    strict && nfail > 0 &&
        error("$nfail/$n 5m sheets failed for bbox $(bbox); downloaded ones kept in _asc/ for resume")
    isempty(ok) && error("all $n 5m sheets failed for bbox $(bbox)")
    return String[r[1] for r in ok], String[r[2] for r in ok]   # (tiles to mosaic, .asc to reclaim)
end

function fetch_region_dtm(bbox::BBox; resolution_m::Real = DTM_DEFAULT_RESOLUTION_M,
                          force::Bool = false, tile_deg::Real = DTM_TILE_DEG,
                          concurrency::Integer = DTM_FETCH_CONCURRENCY, retries::Integer = DTM_TILE_RETRIES,
                          strict::Bool = false, sources::AbstractVector{Symbol} = DTM_SOURCES,
                          report::Function = (_) -> nothing)
    dir = dtm_cache_dir()
    mkpath(dir)
    key = @sprintf("dtm_%.4f_%.4f_%.4f_%.4f_%02dm",
                   bbox.min_lat, bbox.min_lon, bbox.max_lat, bbox.max_lon, round(Int, resolution_m))
    out = joinpath(dir, key * ".i16.gz")     # raw Int16 grid, gzipped (smaller than GeoTIFF + pure-Julia read)
    (!force && isfile(out)) && (report("elevation — using cached DTM"); return out)

    work = mktempdir()
    tcache = joinpath(dir, "_tiles"); mkpath(tcache)   # 1m downsampled tiles persist here (resume)
    ascdir = joinpath(dir, "_asc"); mkpath(ascdir)     # 5m source .asc sheets persist here (resume)

    # Try each provider in order — 5 m static sheets preferred, 1 m WCS as last resort. The first
    # that yields tiles wins; a provider that can't cover the bbox (under strict) raises → next one.
    lowres = String[]
    reclaim = String[]                                 # downloaded files to delete once fully cached
    for src in sources
        try
            report("elevation — source: $(src)")
            lowres, reclaim = src === :gugik5m ?
                _gugik5m_tiles(bbox, work, ascdir, resolution_m; concurrency = concurrency, strict = strict, report = report) :
                _gugik1m_tiles(bbox, work, tcache, resolution_m; tile_deg = tile_deg, concurrency = concurrency,
                               retries = retries, strict = strict, report = report)
            isempty(lowres) || break
        catch err
            @warn "DTM source $(src) failed; trying next" exception = err
            lowres = String[]
            reclaim = String[]
        end
    end
    isempty(lowres) && (rm(work; recursive = true, force = true);
                        error("all DTM sources $(sources) failed for bbox $(bbox)"))

    report("elevation — mosaic + compress ($(length(lowres)) tiles)")
    vrt = joinpath(work, "mosaic.vrt")
    run(`gdalbuildvrt -q $vrt $lowres`)
    info = JSON3.read(read(`gdalinfo -json $vrt`, String))
    gt = info.geoTransform                    # [ulx, xres, 0, uly, 0, yres]
    nx, ny = Int(info.size[1]), Int(info.size[2])
    img = joinpath(work, "m.f32")
    run(`gdal_translate -q -of ENVI -ot Float32 $vrt $img`)        # raw Float32 meters, row-major

    # meters → Int16 decimeters (×10); void (-9999/NaN) → -32768 sentinel
    raw = reinterpret(Float32, read(img))
    dm = Vector{Int16}(undef, length(raw))
    @inbounds for i in eachindex(raw)
        v = raw[i]
        dm[i] = (isnan(v) || v <= -9000f0) ? Int16(-32768) : round(Int16, clamp(v * 10f0, -32760f0, 32760f0))
    end

    # Reject degenerate/corrupt output BEFORE caching — e.g. an all-zero raster from a broken fetch.
    # SRTM-free + city-safe: real terrain over a fetched region always varies by > DTM_MIN_RELIEF_M
    # and isn't mostly void, whereas garbage is constant/zero (relief ≈ 0). City building height
    # never trips this (we look at GUGiK's own relief, not a diff against SRTM).
    vmin, vmax, nvalid = typemax(Int16), typemin(Int16), 0
    @inbounds for d in dm
        d == Int16(-32768) && continue
        nvalid += 1; d < vmin && (vmin = d); d > vmax && (vmax = d)
    end
    void_frac = 1 - nvalid / length(dm)
    relief_m = nvalid == 0 ? 0.0 : (vmax - vmin) * DTM_VERTICAL_SCALE
    (void_frac > DTM_SANITY_MAX_VOID_FRAC || relief_m < DTM_MIN_RELIEF_M) &&
        error("DTM for bbox $(bbox) failed sanity (void=$(round(void_frac, digits = 2)), " *
              "relief=$(round(relief_m, digits = 1))m, from $(length(lowres)) source tiles) — not caching " *
              "(high void ⇒ the resolved sheets/tiles didn't cover the chunk; likely missed sheets)")

    open(io -> write(io, dm), joinpath(work, "dm.i16"), "w")
    open(joinpath(dir, key * ".json"), "w") do io       # sidecar first
        JSON3.write(io, Dict("min_lon" => gt[1], "max_lat" => gt[4], "xstep" => gt[2], "ystep" => -gt[6],
                             "nx" => nx, "ny" => ny, "resolution_m" => resolution_m, "scale" => DTM_VERTICAL_SCALE))
    end
    tmp = out * ".tmp"
    run(pipeline(`gzip -9 -c $(joinpath(work, "dm.i16"))`; stdout = tmp))   # → compact .i16.gz cache
    mv(tmp, out; force = true)        # commit the gz LAST (atomic rename) ⇒ isfile(out) means complete
    # The chunk is now fully cached, so the downloaded source files are redundant — reclaim the disk.
    for t in reclaim; rm(t; force = true); end
    rm(work; recursive = true, force = true)
    return out
end

# A loaded DTM grid (WGS84), row-major with row 0 = north. Read dep-free: geometry from
# `gdalinfo -json`, pixels via a transient ENVI raw export. -32768 = void/no-data.
struct DTMGrid
    min_lon::Float64
    max_lat::Float64
    xstep::Float64        # degrees lon per pixel (east, > 0)
    ystep::Float64        # degrees lat per pixel (south, > 0)
    nx::Int
    ny::Int
    scale::Float64        # meters per stored Int16 unit (0.1 for decimeter storage)
    data::Vector{Int16}
end

"""
    load_dtm_grid(gz) -> DTMGrid

Read a cached `.i16.gz` DTM (+ its `.json` geo sidecar) into memory — pure Julia, no GDAL at
read time: gunzip the raw Int16 grid (like SRTM `.hgt.gz`) and take geometry from the sidecar.
"""
function load_dtm_grid(gz::AbstractString)
    meta = JSON3.read(read(replace(gz, ".i16.gz" => ".json"), String))
    data = collect(reinterpret(Int16, read(`gzip -dc $gz`)))   # row-major, north-first, host-endian
    scale = haskey(meta, :scale) ? Float64(meta.scale) : 1.0   # default 1.0 for legacy meter caches
    return DTMGrid(Float64(meta.min_lon), Float64(meta.max_lat), Float64(meta.xstep),
                   Float64(meta.ystep), Int(meta.nx), Int(meta.ny), scale, data)
end

"""
    sample_dtm(grid, lat, lon) -> Float64

Bilinear elevation (meters) from a `DTMGrid`, or `NaN` outside the grid / on void cells (so the
caller can fall back to SRTM).
"""
function sample_dtm(grid::DTMGrid, lat::Real, lon::Real)
    fx = (lon - grid.min_lon) / grid.xstep
    fy = (grid.max_lat - lat) / grid.ystep
    (0 <= fx <= grid.nx - 1 && 0 <= fy <= grid.ny - 1) || return NaN
    c0 = floor(Int, fx); c1 = min(c0 + 1, grid.nx - 1)
    r0 = floor(Int, fy); r1 = min(r0 + 1, grid.ny - 1)
    tx = fx - c0; ty = fy - r0
    @inbounds v(r, c) = (e = grid.data[r * grid.nx + c + 1]; e == Int16(-32768) ? NaN : Float64(e) * grid.scale)
    a = v(r0, c0); b = v(r0, c1); cc = v(r1, c0); d = v(r1, c1)
    (isnan(a) || isnan(b) || isnan(cc) || isnan(d)) && return NaN
    top = a * (1 - tx) + b * tx
    bot = cc * (1 - tx) + d * tx
    return top * (1 - ty) + bot * ty
end

"""
    sanity_check_dtm(gz; samples=400) -> (; void_frac, mean_abs_diff, max_abs_diff, srtm_present, ok)

Cross-check a cached DTM against SRTM as an independent baseline. Samples a lattice over the grid
and compares GUGiK bare-earth vs SRTM (a SURFACE model — GUGiK is normally a bit LOWER under
canopy/buildings, so modest diffs are expected). Flags corruption: a mostly-void grid
(`> DTM_SANITY_MAX_VOID_FRAC`) or implausible divergence (`mean |Δ| > DTM_SANITY_MAX_DIFF_M`).
`ok=false` ⇒ the chunk looks bad and should be re-fetched. Where SRTM is absent (`elevation_at`
returns 0), only the void test applies.
"""
function sanity_check_dtm(gz::AbstractString; samples::Int = 400)
    grid = load_dtm_grid(gz)
    side = max(2, round(Int, sqrt(samples)))
    latspan = grid.ny * grid.ystep
    lonspan = grid.nx * grid.xstep
    nvoid = nsrtm = ntot = 0
    sumabs = maxabs = 0.0
    for i in 0:side-1, j in 0:side-1
        lat = grid.max_lat - (i + 0.5) / side * latspan
        lon = grid.min_lon + (j + 0.5) / side * lonspan
        ntot += 1
        d = sample_dtm(grid, lat, lon)
        isnan(d) && (nvoid += 1; continue)
        s = elevation_at(lat, lon)               # SRTM meters; 0.0 when no tile / void
        if s != 0.0
            nsrtm += 1
            ad = abs(d - s); sumabs += ad; maxabs = max(maxabs, ad)
        end
    end
    void_frac = nvoid / ntot
    srtm_present = nsrtm > 0
    mean_abs = srtm_present ? sumabs / nsrtm : NaN
    ok = void_frac <= DTM_SANITY_MAX_VOID_FRAC && (!srtm_present || mean_abs <= DTM_SANITY_MAX_DIFF_M)
    return (void_frac = void_frac, mean_abs_diff = mean_abs, max_abs_diff = maxabs,
            srtm_present = srtm_present, ok = ok)
end
