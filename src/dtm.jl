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
function fetch_region_dtm(bbox::BBox; resolution_m::Real = DTM_DEFAULT_RESOLUTION_M, force::Bool = false)
    dir = dtm_cache_dir()
    mkpath(dir)
    key = @sprintf("dtm_%.4f_%.4f_%.4f_%.4f_%02dm",
                   bbox.min_lat, bbox.min_lon, bbox.max_lat, bbox.max_lon, round(Int, resolution_m))
    out = joinpath(dir, key * ".tif")
    (!force && isfile(out)) && return out

    corners = ((bbox.min_lon, bbox.min_lat), (bbox.max_lon, bbox.max_lat),
               (bbox.min_lon, bbox.max_lat), (bbox.max_lon, bbox.min_lat))
    pts = [_to_2180(lon, lat) for (lon, lat) in corners]
    emin, emax = extrema(first.(pts))
    nmin, nmax = extrema(last.(pts))
    sf = 1.0 / resolution_m            # native grid is 1 m → SCALEFACTOR shrinks it server-side

    raw = joinpath(dir, key * "_raw.tif")
    url = string(GUGIK_NMT_WCS, "?SERVICE=WCS&VERSION=2.0.1&REQUEST=GetCoverage&COVERAGEID=", GUGIK_NMT_COVERAGE,
                 "&SUBSET=x(", emin, ",", emax, ")&SUBSET=y(", nmin, ",", nmax, ")&SCALEFACTOR=", sf,
                 "&FORMAT=image/tiff")
    run(`curl -sS --max-time 600 $url -o $raw`)

    deg = resolution_m / 111_320       # ~degrees per metre (target grid in WGS84)
    run(`gdalwarp $raw $out -t_srs EPSG:4326 -tr $deg $deg -r bilinear -ot Int16
         -co COMPRESS=DEFLATE -co PREDICTOR=2 -co TILED=YES -overwrite`)
    rm(raw; force = true)
    return out
end
