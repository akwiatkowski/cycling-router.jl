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
# Stored as Int16 DECIMETERS (elevation × 10) → 0.1 m vertical precision. Poland's −1.8…2600 m
# becomes −18…26000, well within Int16 (±32767), leaving −32768 free as the void sentinel.
const DTM_VERTICAL_SCALE = 0.1       # meters per stored Int16 unit

"DTM cache directory: `\$LLM_INPUT/geo/dtm`."
dtm_cache_dir() = joinpath(get(ENV, "LLM_INPUT", homedir()), "geo", "dtm")

# WGS84 (lon,lat) → EPSG:2180 (easting, northing) via gdaltransform.
function _to_2180(lon::Real, lat::Real)
    out = read(pipeline(`gdaltransform -s_srs EPSG:4326 -t_srs EPSG:2180`, stdin = IOBuffer("$lon $lat\n")), String)
    p = split(strip(out))
    return (parse(Float64, p[1]), parse(Float64, p[2]))
end

"""
    fetch_region_dtm(bbox; resolution_m=10, force=false) -> String

Lazily download & cache the GUGiK NMT bare-earth DTM for `bbox` (WGS84). Returns the path to a
cached Int16 GeoTIFF (WGS84, DEFLATE) at ~`resolution_m`. Reuses the cache unless `force`.

Pipeline: 4 corners → EPSG:2180 extent → WCS `GetCoverage` with server-side `SCALEFACTOR`
(downsample from native 1 m) → `gdalwarp` reproject to WGS84 + resample + Int16 + DEFLATE.
"""
# Fetch ONE native-1 m tile (EPSG:2180 GeoTIFF) for a sub-bbox via WCS GetCoverage (SUBSET only).
function _fetch_native_tile(lon1, lat1, lon2, lat2, path)
    pts = [_to_2180(lo, la) for (lo, la) in ((lon1, lat1), (lon2, lat2), (lon1, lat2), (lon2, lat1))]
    emin, emax = extrema(first.(pts))
    nmin, nmax = extrema(last.(pts))
    url = string(GUGIK_NMT_WCS, "?SERVICE=WCS&VERSION=2.0.1&REQUEST=GetCoverage&COVERAGEID=", GUGIK_NMT_COVERAGE,
                 "&SUBSET=x(", emin, ",", emax, ")&SUBSET=y(", nmin, ",", nmax, ")&FORMAT=image/tiff")
    run(`curl -sS --max-time 300 $url -o $path`)
    return path
end

function fetch_region_dtm(bbox::BBox; resolution_m::Real = DTM_DEFAULT_RESOLUTION_M,
                          force::Bool = false, tile_deg::Real = DTM_TILE_DEG)
    dir = dtm_cache_dir()
    mkpath(dir)
    key = @sprintf("dtm_%.4f_%.4f_%.4f_%.4f_%02dm",
                   bbox.min_lat, bbox.min_lon, bbox.max_lat, bbox.max_lon, round(Int, resolution_m))
    out = joinpath(dir, key * ".i16.gz")     # raw Int16 grid, gzipped (smaller than GeoTIFF + pure-Julia read)
    (!force && isfile(out)) && return out

    work = mktempdir()
    deg = resolution_m / 111_320       # target grid step in degrees
    lowres = String[]
    lat = bbox.min_lat
    while lat < bbox.max_lat - 1e-9
        lat2 = min(lat + tile_deg, bbox.max_lat)
        lon = bbox.min_lon
        while lon < bbox.max_lon - 1e-9
            lon2 = min(lon + tile_deg, bbox.max_lon)
            raw = joinpath(work, @sprintf("t_%.4f_%.4f.tif", lat, lon))
            low = joinpath(work, @sprintf("l_%.4f_%.4f.tif", lat, lon))
            _fetch_native_tile(lon, lat, lon2, lat2, raw)
            # downsample 1 m → target res (average), reproject WGS84, snap to common grid (-tap).
            # Keep Float32 meters here; the ×10 → Int16 decimeter conversion happens in Julia below.
            run(`gdalwarp $raw $low -t_srs EPSG:4326 -tr $deg $deg -tap -r average -ot Float32
                 -dstnodata -9999 -overwrite`)
            rm(raw; force = true)        # discard the heavy 1 m tile immediately
            push!(lowres, low)
            lon += tile_deg
        end
        lat += tile_deg
    end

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
    open(io -> write(io, dm), joinpath(work, "dm.i16"), "w")
    run(pipeline(`gzip -9 -c $(joinpath(work, "dm.i16"))`; stdout = out))   # → compact .i16.gz cache
    open(joinpath(dir, key * ".json"), "w") do io
        JSON3.write(io, Dict("min_lon" => gt[1], "max_lat" => gt[4], "xstep" => gt[2], "ystep" => -gt[6],
                             "nx" => nx, "ny" => ny, "resolution_m" => resolution_m, "scale" => DTM_VERTICAL_SCALE))
    end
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
