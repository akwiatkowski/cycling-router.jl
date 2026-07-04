# Scenic-field raster rendering — turn the cached scenic FIELDS into palette images.
#
# The three scenic ingredients (nature `diversity`, `quiet`ness, `terrain`/hilly-ness) are built
# per region and persisted as grayscale JPEG rasters inside each region's scenic artifact
# (`field_diversity.jpg` / `field_quiet.jpg` / `field_terrain.jpg`, geometry in `meta.json`). This
# module stitches those per-region rasters into ONE image over an arbitrary bbox — the scenic
# analogue of `mosaic_dtm`: discover cached fields cheaply from the store, decode only the ones
# overlapping the frame, sample onto the output grid, colour with a per-layer palette, and paint the
# "no data" background wherever no region has been processed.
#
# Reuses the DTM render machinery (`raster_dims`, `save_image`, `NODATA_COLOR`, `_lerp_rgb`,
# `_bbox_overlaps`, `POLAND_BBOX`) — this file is included right after `dtm_render.jl`.

import JpegTurbo
using ColorTypes: RGB, Gray
using FixedPointNumbers: N0f8

# ── palettes ────────────────────────────────────────────────────────────────────────────────
#
# Anchor ramps (fraction of the [0,1] score → 8-bit RGB), linearly interpolated. Each layer gets a
# palette chosen to read intuitively:
#
#   diversity → viridis: perceptually uniform, dark → bright as the landscape gets richer.
#   quiet     → red-yellow-green (RdYlGn diverging): 0 = noisy (red), 1 = quiet (green).
#   terrain   → yellow-orange-red (YlOrRd sequential): 0 = flat (pale), 1 = steep (deep red).
#
# All three end/begin at colours clearly distinct from `NODATA_COLOR` (dark slate), so "no data"
# never blends into a legitimate low score. Palette RGBs are ColorBrewer / matplotlib samples.

"Viridis (matplotlib) — perceptually-uniform sequential ramp for the scenic-diversity field."
const VIRIDIS_ANCHORS = [
    (0.00, (68, 1, 84)), (0.25, (59, 82, 139)), (0.50, (33, 145, 140)),
    (0.75, (94, 201, 98)), (1.00, (253, 231, 37)),
]
"RdYlGn (ColorBrewer) — diverging red→green ramp: 0 = noisy, 1 = quiet."
const RDYLGN_ANCHORS = [
    (0.00, (215, 48, 39)), (0.25, (253, 174, 97)), (0.50, (255, 255, 191)),
    (0.75, (166, 217, 106)), (1.00, (26, 152, 80)),
]
"YlOrRd (ColorBrewer) — sequential pale→deep-red ramp: 0 = flat, 1 = steep."
const YLORRD_ANCHORS = [
    (0.00, (255, 255, 204)), (0.25, (254, 217, 118)), (0.50, (253, 141, 60)),
    (0.75, (227, 26, 28)), (1.00, (128, 0, 38)),
]

"""
Renderable scenic layers keyed by symbol: the `meta.json` geometry key + JPEG filename written by
`_write_field`, a human title, and the palette to tint with. `terrain` is the hilly-ness field.
"""
const SCENIC_LAYERS = (
    diversity = (meta_key = :field_diversity, file = "field_diversity.jpg",
                 title = "scenic diversity", anchors = VIRIDIS_ANCHORS),
    quiet     = (meta_key = :field_quiet, file = "field_quiet.jpg",
                 title = "quietness", anchors = RDYLGN_ANCHORS),
    terrain   = (meta_key = :field_terrain, file = "field_terrain.jpg",
                 title = "hilliness", anchors = YLORRD_ANCHORS),
)

# Interpolate an anchor ramp at fraction f ∈ [0,1] → RGB. Anchors ascend from 0.0; the last anchor
# is 1.0, so any in-range f falls inside some segment.
function _ramp_color(anchors, f::Real)
    for k in 1:length(anchors)-1
        f0, c0 = anchors[k]
        f1, c1 = anchors[k+1]
        f <= f1 && return _lerp_rgb(c0, c1, clamp((f - f0) / (f1 - f0), 0.0, 1.0))
    end
    return _lerp_rgb(anchors[end][2], anchors[end][2], 0.0)
end

# ── cache discovery ───────────────────────────────────────────────────────────────────────────

"""
    CachedField(bbox, path, min_lat, min_lon, cell_lat, cell_lon, nlat, nlon)

One cached scenic-field raster: its geographic extent `bbox`, the path to its grayscale JPEG, and
the grid geometry needed to map a lat/lon to a cell (cell `[i,j]`: `i` = lat index, 1 = south;
`j` = lon index, 1 = west — matching how `scenic_field.jl` writes the raster).
"""
struct CachedField
    bbox::BBox
    path::String
    min_lat::Float64
    min_lon::Float64
    cell_lat::Float64
    cell_lon::Float64
    nlat::Int
    nlon::Int
end

"""
    cached_scenic_fields(layer; root=default_store_root()) -> Vector{CachedField}

Scan the artifact store for every region whose scenic artifact holds a `layer` field raster
(`layer ∈ (:diversity, :quiet, :terrain)`), returning each one's extent + geometry + JPEG path.
Regions overlap freely; the mosaic just draws them in turn. Empty if nothing is built yet.
"""
function cached_scenic_fields(layer::Symbol; root::AbstractString = default_store_root())
    haskey(SCENIC_LAYERS, layer) || throw(ArgumentError("unknown scenic layer :$layer (want :diversity/:quiet/:terrain)"))
    spec = SCENIC_LAYERS[layer]
    fields = CachedField[]
    for a in scan(root)
        m = a.meta
        get(m, :kind, "") == "scenic" || continue
        haskey(m, spec.meta_key) || continue
        jpg = joinpath(a.dir, spec.file)
        isfile(jpg) || continue
        g = m[spec.meta_key]
        min_lat = Float64(g.min_lat); min_lon = Float64(g.min_lon)
        cell_lat = Float64(g.cell_lat); cell_lon = Float64(g.cell_lon)
        nlat = Int(g.nlat); nlon = Int(g.nlon)
        bbox = BBox(min_lat, min_lon, min_lat + nlat * cell_lat, min_lon + nlon * cell_lon)
        push!(fields, CachedField(bbox, jpg, min_lat, min_lon, cell_lat, cell_lon, nlat, nlon))
    end
    return fields
end

# ── mosaic ────────────────────────────────────────────────────────────────────────────────────

"""
    mosaic_scenic(bbox, nx, ny, layer; root=default_store_root(), fields=nothing,
                  report=(_)->nothing) -> Matrix{Float32}

Stitch the cached `layer` fields overlapping `bbox` into one `ny × nx` score raster ∈ [0,1],
row 1 = north, col 1 = west. Each output pixel is nearest-cell sampled from the covering region's
raster; pixels no processed region covers stay `NaN` (→ "no data" background). Only overlapping
fields are decoded, so a small frame is cheap even with the whole country processed.
"""
function mosaic_scenic(bbox::BBox, nx::Integer, ny::Integer, layer::Symbol;
                       root::AbstractString = default_store_root(),
                       fields::Union{Nothing,AbstractVector{CachedField}} = nothing,
                       report::Function = (_) -> nothing)
    all_fields = fields === nothing ? cached_scenic_fields(layer; root = root) : fields
    covering = [f for f in all_fields if _bbox_overlaps(f.bbox, bbox)]

    out = fill(NaN32, ny, nx)
    dlat = (bbox.max_lat - bbox.min_lat) / ny      # degrees latitude per pixel row (south-ward)
    dlon = (bbox.max_lon - bbox.min_lon) / nx      # degrees longitude per pixel col (east-ward)
    n = length(covering)
    report("mosaic — $n/$(length(all_fields)) cached fields overlap; $(nx)×$(ny) px")

    for (k, f) in enumerate(covering)
        img = JpegTurbo.jpeg_decode(Gray{N0f8}, f.path)   # nlat × nlon, values ∈ [0,1]
        # Output-pixel window covering this field's extent (row grows south, col grows east).
        i0 = clamp(floor(Int, (bbox.max_lat - f.bbox.max_lat) / dlat), 1, ny)
        i1 = clamp(ceil(Int, (bbox.max_lat - f.bbox.min_lat) / dlat) + 1, 1, ny)
        j0 = clamp(floor(Int, (f.bbox.min_lon - bbox.min_lon) / dlon), 1, nx)
        j1 = clamp(ceil(Int, (f.bbox.max_lon - bbox.min_lon) / dlon) + 1, 1, nx)
        @inbounds for i in i0:i1
            lat = bbox.max_lat - (i - 0.5) * dlat
            fi = floor(Int, (lat - f.min_lat) / f.cell_lat) + 1   # field row: 1 = south
            (1 <= fi <= f.nlat) || continue
            for j in j0:j1
                lon = bbox.min_lon + (j - 0.5) * dlon
                fj = floor(Int, (lon - f.min_lon) / f.cell_lon) + 1
                (1 <= fj <= f.nlon) || continue
                out[i, j] = Float32(img[fi, fj])
            end
        end
        (k % 50 == 0 || k == n) && report("mosaic — sampled $k/$n fields")
    end
    return out
end

# ── colorize + output ─────────────────────────────────────────────────────────────────────────

"""
    colorize_score(raster, anchors) -> Matrix{RGB{N0f8}}

Tint a score raster ∈ [0,1] with an anchor palette; `NaN` (no data) → `NODATA_COLOR`.
"""
function colorize_score(raster::AbstractMatrix{<:Real}, anchors)
    img = Matrix{RGB{N0f8}}(undef, size(raster))
    @inbounds for idx in eachindex(raster)
        v = raster[idx]
        img[idx] = isnan(v) ? NODATA_COLOR : _ramp_color(anchors, clamp(Float64(v), 0.0, 1.0))
    end
    return img
end

# ── overall scenic score (all three ingredients combined) ───────────────────────────────────────
#
# The three fields are stored & sampled separately (the router weights them per query), but for a
# single "how good is this ground for a ride" map we blend them into one score. The bias here is a
# fixed persona — MTB / hike / photography — so, unlike the router's neutral terrain knob, HILLS
# COUNT POSITIVELY: more relief ⇒ higher score (climbs to ride, viewpoints to shoot). Weights sum to
# 1 so the blended score stays in [0,1]. Diversity leads (it's the heart of "scenic"), hilliness is a
# strong second, quietness rounds it out.

"Default blend weights for the overall score (MTB/hike/photo persona — hills are a positive)."
const SCORE_WEIGHTS = (diversity = 0.40, quiet = 0.25, terrain = 0.35)

# ── overall-score look: "wilderness bloom" ──────────────────────────────────────────────────────
# A dark, moody base where good ground reveals itself as luminous green. The ramp runs from a SAD
# desaturated slate (dead / urban / busy) through muted moss (ordinary countryside — visible as
# texture but recessive) to a vivid chlorophyll green that only the genuinely good spots reach.
# Green-channel + lightness rise monotonically so the eye reads it as "more alive → brighter green".

"Gray→green ramp for the overall score. `0` = sad slate (urban), `1` = vivid chlorophyll (pops)."
const GRAY_GREEN_ANCHORS = [
    (0.00, (44, 48, 49)),    # sad slate gray — urban centres, busy corridors
    (0.20, (52, 60, 54)),    # faint green-gray — barely there
    (0.40, (60, 82, 62)),    # muted moss — ordinary ground, visible but recessive
    (0.60, (66, 116, 68)),   # honest green — good ground
    (0.80, (72, 170, 84)),   # saturated — very good
    (1.00, (140, 240, 130)), # vivid chlorophyll — the best, pops
]

# Tone-mapping window + gamma, CALIBRATED to the measured all-Poland score distribution (scores run
# ~0.08–0.60, median ~0.29, p95 ~0.54). A linear [0,1] map would waste the whole top of the palette
# and let nothing pop; instead we stretch [LO,HI] onto the ramp and apply GAMMA (>1) to push the
# dense mid-band DOWN into muted green, so the top decile is what blooms. Result: bottom ~¼ dark gray,
# middle muted-green texture, top ~15% vivid. Override per-render via SCENIC_SCORE_LO/_HI/_GAMMA.
const SCORE_DISPLAY_LO = 0.12       # black point — at/below → darkest slate (urban/void floor)
const SCORE_DISPLAY_HI = 0.55       # green point — at/above → full-pop green (≈ p95)
const SCORE_DISPLAY_GAMMA = 1.6     # >1 darkens the mid-band so only genuinely high scores pop

"""
    colorize_scenic_score(raster; lo=SCORE_DISPLAY_LO, hi=SCORE_DISPLAY_HI,
                          gamma=SCORE_DISPLAY_GAMMA, anchors=GRAY_GREEN_ANCHORS) -> Matrix{RGB{N0f8}}

Tone-map an overall-score raster and tint it gray→green. Each score is windowed to `[lo,hi]`,
gamma-shaped (`>1` keeps the mid-band muted so only high scores bloom), then mapped through
`anchors`. `NaN` (no data) → `NODATA_COLOR`. This is what gives the score map its visual hierarchy:
sad-gray urban floor, recessive muted-green countryside, vivid-green highlights.
"""
function colorize_scenic_score(raster::AbstractMatrix{<:Real};
                               lo::Real = SCORE_DISPLAY_LO, hi::Real = SCORE_DISPLAY_HI,
                               gamma::Real = SCORE_DISPLAY_GAMMA, anchors = GRAY_GREEN_ANCHORS)
    hi > lo || throw(ArgumentError("score display window needs hi > lo (got lo=$lo, hi=$hi)"))
    inv = 1.0 / (hi - lo)
    img = Matrix{RGB{N0f8}}(undef, size(raster))
    @inbounds for idx in eachindex(raster)
        v = raster[idx]
        if isnan(v)
            img[idx] = NODATA_COLOR
        else
            f = clamp((Float64(v) - lo) * inv, 0.0, 1.0)^gamma
            img[idx] = _ramp_color(anchors, f)
        end
    end
    return img
end

"""
    mosaic_scenic_score(bbox, nx, ny; weights=SCORE_WEIGHTS, root=default_store_root(),
                        report=(_)->nothing) -> Matrix{Float32}

Blend the three cached scenic fields into ONE overall-score raster ∈ [0,1] over `bbox`
(`row 1` = north). Each ingredient is mosaicked onto the same grid, then combined as
`w_div·diversity + w_quiet·quiet + w_terrain·terrain` (normalised by the weight sum). Hilliness
enters with a POSITIVE weight — the MTB/hike/photo bias where more hills is better. A pixel is
`NaN` (→ "no data") only where NO region covers it; the three fields share coverage (one artifact
holds all three), so this is just "no scenic build here".
"""
function mosaic_scenic_score(bbox::BBox, nx::Integer, ny::Integer;
                             weights = SCORE_WEIGHTS, root::AbstractString = default_store_root(),
                             report::Function = (_) -> nothing)
    report("overall score — diversity layer")
    div = mosaic_scenic(bbox, nx, ny, :diversity; root = root, report = report)
    report("overall score — quietness layer")
    qui = mosaic_scenic(bbox, nx, ny, :quiet; root = root, report = report)
    report("overall score — hilliness layer")
    ter = mosaic_scenic(bbox, nx, ny, :terrain; root = root, report = report)

    wsum = Float32(weights.diversity + weights.quiet + weights.terrain)
    wsum > 0 || throw(ArgumentError("score weights must sum to > 0"))
    wd, wq, wt = Float32(weights.diversity), Float32(weights.quiet), Float32(weights.terrain)
    out = fill(NaN32, ny, nx)
    @inbounds for idx in eachindex(out)
        d, q, t = div[idx], qui[idx], ter[idx]
        (isnan(d) && isnan(q) && isnan(t)) && continue          # no region here → leave "no data"
        dd = isnan(d) ? 0f0 : d; qq = isnan(q) ? 0f0 : q; tt = isnan(t) ? 0f0 : t
        out[idx] = (wd * dd + wq * qq + wt * tt) / wsum
    end
    return out
end

"Default directory for rendered scenic images: `\$LLM_OUTPUT/scenic/renders` (falls back to cwd)."
scenic_render_dir() = joinpath(get(ENV, "LLM_OUTPUT", pwd()), "scenic", "renders")
