# DTM raster rendering — turn the cached bare-earth DTM into images.
#
# The reusable core here is `mosaic_dtm`: it stitches the per-chunk cached DTM grids
# (`$LLM_INPUT/geo/dtm/*.i16.gz`) into ONE elevation raster sampled over an arbitrary bbox at an
# arbitrary pixel size, with `NaN` wherever we have no valid data (no covering chunk, OR a void
# cell inside a partially-covered chunk — the common case now that we prefer 5 m and skip 1 m).
# Everything else (coverage map, hypsometric height map, and future ideas — hillshade, slope,
# aspect …) is just a colormap over that same raster, so those tasks reuse this one code path.
#
# Output is JPEG via JpegTurbo (already a dependency, used for scenic-field previews). JPEG has no
# alpha, so "no data" is drawn as an explicit background colour rather than transparency.

import JpegTurbo
import JSON3
using ColorTypes: RGB
using FixedPointNumbers: N0f8

"Poland's WGS84 bounding box (generous — matches the DTM prefetch grid). Default render extent."
const POLAND_BBOX = BBox(49.00, 14.07, 54.84, 24.15)

# ── cache discovery ───────────────────────────────────────────────────────────────────────────

"""
    CachedDTM(bbox, path)

One cached DTM chunk: its TRUE data extent `bbox` (from the `.json` sidecar geometry — NOT the
coarser bbox in the filename, which is only the *requested* chunk and can be far larger than what
actually got covered) and the path to its `.i16.gz` grid.
"""
struct CachedDTM
    bbox::BBox
    path::String
end

# Read a chunk's true geographic extent from its cheap `.json` sidecar (no gunzip of the grid).
function _dtm_sidecar_extent(json_path::AbstractString)
    m = JSON3.read(read(json_path, String))
    min_lon = Float64(m.min_lon)
    max_lat = Float64(m.max_lat)
    max_lon = min_lon + Int(m.nx) * Float64(m.xstep)
    min_lat = max_lat - Int(m.ny) * Float64(m.ystep)
    return BBox(min_lat, min_lon, max_lat, max_lon)
end

"""
    cached_dtm_tiles(; resolution_m=DTM_DEFAULT_RESOLUTION_M, dir=dtm_cache_dir()) -> Vector{CachedDTM}

List every cached DTM chunk at `resolution_m`, each with its TRUE data extent (from the sidecar).
Chunks whose sidecar is unreadable are skipped with a warning (a half-written cache entry).
"""
function cached_dtm_tiles(; resolution_m::Real = DTM_DEFAULT_RESOLUTION_M, dir::AbstractString = dtm_cache_dir())
    tiles = CachedDTM[]
    isdir(dir) || return tiles
    suffix = @sprintf("_%02dm.i16.gz", round(Int, resolution_m))
    for f in readdir(dir)
        endswith(f, suffix) || continue
        gz = joinpath(dir, f)
        json = replace(gz, ".i16.gz" => ".json")
        isfile(json) || continue
        try
            push!(tiles, CachedDTM(_dtm_sidecar_extent(json), gz))
        catch err
            @warn "skipping DTM chunk with bad sidecar" file = f err = sprint(showerror, err)
        end
    end
    return tiles
end

# Do two bboxes overlap (open intersection — touching edges don't count)?
_bbox_overlaps(a::BBox, b::BBox) =
    a.min_lat < b.max_lat && a.max_lat > b.min_lat && a.min_lon < b.max_lon && a.max_lon > b.min_lon

"""
    cached_dtm_extent(tiles) -> BBox

The union bbox of a set of cached chunks — the tight extent actually covered by data.
Errors if `tiles` is empty (nothing to render).
"""
function cached_dtm_extent(tiles::AbstractVector{CachedDTM})
    isempty(tiles) && error("no cached DTM chunks — nothing to render (fetch some first)")
    min_lat = minimum(t.bbox.min_lat for t in tiles); max_lat = maximum(t.bbox.max_lat for t in tiles)
    min_lon = minimum(t.bbox.min_lon for t in tiles); max_lon = maximum(t.bbox.max_lon for t in tiles)
    return BBox(min_lat, min_lon, max_lat, max_lon)
end

# ── raster geometry ───────────────────────────────────────────────────────────────────────────

"""
    raster_dims(bbox, width_px) -> (nx, ny)

Pixel dimensions for a `bbox` rendered `width_px` wide, preserving geographic aspect. A degree of
longitude is `cos(lat)` shorter than a degree of latitude, so the height is scaled by the mean
latitude — otherwise the map looks horizontally stretched (Poland ≈ 51.9°N ⇒ ×0.62 on lon).
"""
function raster_dims(bbox::BBox, width_px::Integer)
    width_px >= 1 || throw(ArgumentError("width_px must be ≥ 1, got $width_px"))
    mean_lat = deg2rad((bbox.min_lat + bbox.max_lat) / 2)
    lon_km = (bbox.max_lon - bbox.min_lon) * cos(mean_lat)   # 111.32 km/° cancels in the ratio
    lat_km = (bbox.max_lat - bbox.min_lat)
    height_px = max(1, round(Int, width_px * lat_km / lon_km))
    return (Int(width_px), height_px)
end

# ── the reusable core: mosaic cached DTM into one elevation raster ──────────────────────────────

"""
    mosaic_dtm(bbox, nx, ny; resolution_m=DTM_DEFAULT_RESOLUTION_M, dir=dtm_cache_dir(),
               tiles=nothing, report=(_)->nothing) -> Matrix{Float32}

Stitch the cached DTM chunks overlapping `bbox` into one `ny × nx` elevation raster (metres),
row 1 = north. Each output pixel is bilinearly sampled from the covering chunk; pixels with no
covering chunk, or that fall on a void cell, stay `NaN`. Row/col orientation matches an image
(row 1 top, col 1 west), so the result feeds straight into a colormap + JpegTurbo.

Only chunks intersecting `bbox` are gunzipped, so rendering a small sub-bbox is cheap even with a
country-sized cache. Pass a precomputed `tiles` list (from `cached_dtm_tiles`) to avoid re-scanning
the directory. `report(msg)` receives progress strings.
"""
function mosaic_dtm(bbox::BBox, nx::Integer, ny::Integer;
                    resolution_m::Real = DTM_DEFAULT_RESOLUTION_M,
                    dir::AbstractString = dtm_cache_dir(),
                    tiles::Union{Nothing,AbstractVector{CachedDTM}} = nothing,
                    report::Function = (_) -> nothing)
    all_tiles = tiles === nothing ? cached_dtm_tiles(; resolution_m = resolution_m, dir = dir) : tiles
    covering = [t for t in all_tiles if _bbox_overlaps(t.bbox, bbox)]

    out = fill(NaN32, ny, nx)
    dlat = (bbox.max_lat - bbox.min_lat) / ny      # degrees latitude per pixel row (south-ward)
    dlon = (bbox.max_lon - bbox.min_lon) / nx      # degrees longitude per pixel col (east-ward)
    n = length(covering)
    report("mosaic — $n/$(length(all_tiles)) cached chunks overlap; $(nx)×$(ny) px")

    for (k, t) in enumerate(covering)
        grid = load_dtm_grid(t.path)
        # Output-pixel window covering this chunk's extent. Row grows southward (lat decreases),
        # col grows eastward (lon increases). Pad by one pixel so edge cells aren't clipped.
        i0 = clamp(floor(Int, (bbox.max_lat - t.bbox.max_lat) / dlat), 1, ny)
        i1 = clamp(ceil(Int, (bbox.max_lat - t.bbox.min_lat) / dlat) + 1, 1, ny)
        j0 = clamp(floor(Int, (t.bbox.min_lon - bbox.min_lon) / dlon), 1, nx)
        j1 = clamp(ceil(Int, (t.bbox.max_lon - bbox.min_lon) / dlon) + 1, 1, nx)
        @inbounds for i in i0:i1
            lat = bbox.max_lat - (i - 0.5) * dlat
            for j in j0:j1
                lon = bbox.min_lon + (j - 0.5) * dlon
                v = sample_dtm(grid, lat, lon)
                isnan(v) || (out[i, j] = Float32(v))   # keep NaN on void / outside-grid cells
            end
        end
        (k % 200 == 0 || k == n) && report("mosaic — sampled $k/$n chunks")
    end
    return out
end

# ── point sampler over the cached chunk mosaic ──────────────────────────────────────────────────

"""
    cached_dtm_sampler(bbox; resolution_m=DTM_DEFAULT_RESOLUTION_M, dir=dtm_cache_dir())
        -> Union{Function,Nothing}

A `(lat, lon) -> elevation_m | NaN` sampler backed by the pre-fetched per-chunk DTM cache that
overlaps `bbox`. Loads each overlapping chunk once, then bilinearly samples the first chunk that
covers a point (falling through to `NaN` on voids / gaps between chunks). Returns `nothing` when no
cached chunk overlaps `bbox` at all — so callers can fall back to SRTM.

This is what lets a scenic/terrain build over an ARBITRARY region reuse the bulk `fetch-poland-dtm`
prefetch: the prefetch caches on a 0.1° grid, so an exact per-region-bbox cache lookup rarely hits,
but the chunk mosaic covers the region regardless of how it was framed.
"""
function cached_dtm_sampler(bbox::BBox; resolution_m::Real = DTM_DEFAULT_RESOLUTION_M,
                            dir::AbstractString = dtm_cache_dir())
    tiles = cached_dtm_tiles(; resolution_m = resolution_m, dir = dir)
    covering = [t for t in tiles if _bbox_overlaps(t.bbox, bbox)]
    isempty(covering) && return nothing
    grids = [(t.bbox, load_dtm_grid(t.path)) for t in covering]
    return function (lat::Real, lon::Real)
        @inbounds for (bb, g) in grids
            (bb.min_lat <= lat <= bb.max_lat && bb.min_lon <= lon <= bb.max_lon) || continue
            v = sample_dtm(g, lat, lon)
            isnan(v) || return v
        end
        return NaN
    end
end

# ── colormaps ───────────────────────────────────────────────────────────────────────────────

# Linear interpolation between two 8-bit RGB triples at t ∈ [0,1].
_lerp_rgb(a::NTuple{3,Int}, b::NTuple{3,Int}, t::Float64) =
    RGB{N0f8}((a[1] + (b[1] - a[1]) * t) / 255, (a[2] + (b[2] - a[2]) * t) / 255,
              (a[3] + (b[3] - a[3]) * t) / 255)

# Hypsometric tint anchors (fraction of the rendered elevation range → colour): lowland green →
# olive → tan → brown → rock grey → snow. A conventional relief palette; the fraction is relative
# to the data's own [lo, hi] so flat regions still show contrast.
const _HYPSO_ANCHORS = [
    (0.00, (44, 95, 45)), (0.15, (107, 142, 35)), (0.35, (200, 184, 106)),
    (0.55, (160, 118, 58)), (0.75, (122, 80, 42)), (0.90, (154, 143, 136)), (1.00, (255, 255, 255)),
]
"Background colour for cells with no DTM data (dark slate — lets terrain colours pop)."
const NODATA_COLOR = RGB{N0f8}(16 / 255, 21 / 255, 28 / 255)

"Map an elevation `m` to a hypsometric-tint colour, stretched over `[lo, hi]` metres."
function hypsometric_color(m::Real, lo::Real, hi::Real)
    hi > lo || return _lerp_rgb(_HYPSO_ANCHORS[1][2], _HYPSO_ANCHORS[1][2], 0.0)
    f = clamp((m - lo) / (hi - lo), 0.0, 1.0)
    for k in 1:length(_HYPSO_ANCHORS)-1
        f0, c0 = _HYPSO_ANCHORS[k]; f1, c1 = _HYPSO_ANCHORS[k+1]
        f <= f1 && return _lerp_rgb(c0, c1, (f - f0) / (f1 - f0))
    end
    return _lerp_rgb(_HYPSO_ANCHORS[end][2], _HYPSO_ANCHORS[end][2], 0.0)
end

"""
    colorize_elevation(elev; lo=nothing, hi=nothing) -> (img, lo, hi)

Hypsometric-tint an elevation raster (`NaN` = no data → `NODATA_COLOR`). The stretch range
defaults to the 1st/99th percentiles of the valid data (robust to a few outlier peaks/pits);
pass `lo`/`hi` in metres to fix it. Returns the RGB image plus the range actually used.
"""
function colorize_elevation(elev::AbstractMatrix{<:Real}; lo = nothing, hi = nothing)
    if lo === nothing || hi === nothing
        vals = sort!(Float64[v for v in elev if !isnan(v)])
        isempty(vals) && return (fill(NODATA_COLOR, size(elev)), 0.0, 1.0)
        lo === nothing && (lo = vals[max(1, round(Int, 0.01 * length(vals)))])
        hi === nothing && (hi = vals[max(1, round(Int, 0.99 * length(vals)))])
    end
    img = Matrix{RGB{N0f8}}(undef, size(elev))
    @inbounds for idx in eachindex(elev)
        v = elev[idx]
        img[idx] = isnan(v) ? NODATA_COLOR : hypsometric_color(v, lo, hi)
    end
    return (img, Float64(lo), Float64(hi))
end

"Colours for the coverage map: valid data vs missing."
const COVERAGE_PRESENT = RGB{N0f8}(46 / 255, 125 / 255, 50 / 255)   # green
const COVERAGE_MISSING = RGB{N0f8}(198 / 255, 40 / 255, 40 / 255)   # red

"""
    colorize_coverage(elev) -> (img, present, total)

Two-colour coverage map from an elevation raster: green where a valid elevation exists, red where
it's missing (`NaN` — no covering chunk or a void cell). Returns the image and the present/total
pixel counts (so the caller can print a coverage percentage).
"""
function colorize_coverage(elev::AbstractMatrix{<:Real})
    img = Matrix{RGB{N0f8}}(undef, size(elev))
    present = 0
    @inbounds for idx in eachindex(elev)
        if isnan(elev[idx])
            img[idx] = COVERAGE_MISSING
        else
            img[idx] = COVERAGE_PRESENT
            present += 1
        end
    end
    return (img, present, length(elev))
end

# ── output ──────────────────────────────────────────────────────────────────────────────────

"Default directory for rendered DTM images: `\$LLM_OUTPUT/dtm/renders` (falls back to cwd)."
dtm_render_dir() = joinpath(get(ENV, "LLM_OUTPUT", pwd()), "dtm", "renders")

"""
    save_image(path, img; quality=92) -> path

Write an RGB image matrix to `path` as JPEG (creating parent dirs). Quality 92 is visually
lossless for these maps while staying compact.
"""
function save_image(path::AbstractString, img::AbstractMatrix{<:RGB}; quality::Integer = 92)
    mkpath(dirname(path))
    JpegTurbo.jpeg_encode(path, img; quality = quality)
    return path
end
