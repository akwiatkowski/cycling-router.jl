#!/usr/bin/env julia
#
# Render palette maps of the cached scenic FIELDS + the combined overall score.
#
#   mise exec -- julia --project=. bin/render-scenic-fields.jl [layer ...]
#
# Stitches the per-region scenic field rasters already in the artifact store into one 4K-wide image
# per layer, tinted with a per-layer palette (viridis for diversity, red→green for quietness,
# pale→deep-red for hilliness, plasma for the overall score). Anywhere no region has been processed
# is drawn as the dark "no data" background — so the image doubles as a "what have we actually built"
# coverage view. Reuses the same mosaic → colorize → save pipeline as the DTM renders.
#
# Layers (positional args; default: all four):
#   diversity  quiet  terrain      the three raw ingredients
#   score                          the combined MTB/hike/photo score (hills count POSITIVELY —
#                                  weights SCORE_WEIGHTS, override via SCENIC_W_DIV/_QUIET/_HILL)
#
# Knobs (env):
#   SCENIC_BBOX   "minlat,minlon,maxlat,maxlon" to render a sub-area (default: all of Poland)
#   SCENIC_WIDTH  output width in pixels (default 3840 = 4K UHD; height follows geographic aspect)
#   SCENIC_W_DIV / SCENIC_W_QUIET / SCENIC_W_HILL   override the overall-score blend weights
#   SCENIC_SCORE_LO / _HI / _GAMMA                  override the score tone-map window + gamma

using CyclingRouter
using Printf
const M = CyclingRouter

parse_bbox(s) = (p = parse.(Float64, split(s, ",")); BBox(p[1], p[2], p[3], p[4]))
opt_w(k, d)   = haskey(ENV, k) ? parse(Float64, ENV[k]) : d

const BBOX  = haskey(ENV, "SCENIC_BBOX") ? parse_bbox(ENV["SCENIC_BBOX"]) : POLAND_BBOX
const WIDTH = parse(Int, get(ENV, "SCENIC_WIDTH", "3840"))
const LAYERS = isempty(ARGS) ? ["diversity", "quiet", "terrain", "score"] : ARGS
const WEIGHTS = (diversity = opt_w("SCENIC_W_DIV", SCORE_WEIGHTS.diversity),
                 quiet     = opt_w("SCENIC_W_QUIET", SCORE_WEIGHTS.quiet),
                 terrain   = opt_w("SCENIC_W_HILL", SCORE_WEIGHTS.terrain))
const SCORE_LO    = opt_w("SCENIC_SCORE_LO", SCORE_DISPLAY_LO)
const SCORE_HI    = opt_w("SCENIC_SCORE_HI", SCORE_DISPLAY_HI)
const SCORE_GAMMA = opt_w("SCENIC_SCORE_GAMMA", SCORE_DISPLAY_GAMMA)

# Render one raw ingredient field (:diversity / :quiet / :terrain) → colorized JPEG.
function render_layer(layer::Symbol)
    spec = SCENIC_LAYERS[layer]
    nx, ny = raster_dims(BBOX, WIDTH)
    output = joinpath(scenic_render_dir(), "scenic-$(layer).jpg")
    println("scenic field — $(spec.title)")
    _render(output, spec.title, r -> colorize_score(r, spec.anchors),
            report -> mosaic_scenic(BBOX, nx, ny, layer; report = report), nx, ny)
end

# Render the combined overall score (all three ingredients, MTB/hike/photo bias) → colorized JPEG.
# Tone-mapped gray→green so only genuinely high scores bloom (see colorize_scenic_score).
function render_score()
    nx, ny = raster_dims(BBOX, WIDTH)
    output = joinpath(scenic_render_dir(), "scenic-score.jpg")
    println("scenic field — overall score (MTB/hike/photo; hills+)")
    @printf("  weights: diversity %.2f · quiet %.2f · hills %.2f\n",
            WEIGHTS.diversity, WEIGHTS.quiet, WEIGHTS.terrain)
    @printf("  tone   : window [%.2f, %.2f]  gamma %.2f  (gray→green)\n", SCORE_LO, SCORE_HI, SCORE_GAMMA)
    _render(output, "overall score",
            r -> colorize_scenic_score(r; lo = SCORE_LO, hi = SCORE_HI, gamma = SCORE_GAMMA),
            report -> mosaic_scenic_score(BBOX, nx, ny; weights = WEIGHTS, report = report), nx, ny)
end

# Shared render tail: print header, run the mosaic builder, colorize, save, report coverage.
function _render(output, title, colorize::Function, build_raster::Function, nx, ny)
    @printf("  extent : %.2f,%.2f → %.2f,%.2f\n", BBOX.min_lat, BBOX.min_lon, BBOX.max_lat, BBOX.max_lon)
    println("  size   : $(nx)×$(ny) px")
    println("  output : $output")
    println(repeat("─", 60))

    t0 = time()
    raster = build_raster(m -> print("\r  ", rpad(m, 56)))
    println()
    save_image(output, colorize(raster))

    pct = 100 * count(!isnan, raster) / length(raster)
    @printf("done in %s — %.1f%% of the frame has %s data, %.1f%% no data\n",
            M.format_duration(time() - t0), pct, title, 100 - pct)
    println("wrote $output ($(M.format_bytes(filesize(output))))\n")
end

for l in LAYERS
    ls = Symbol(l)
    if ls === :score
        render_score()
    elseif haskey(SCENIC_LAYERS, ls)
        render_layer(ls)
    else
        error("unknown layer :$ls — pick from diversity / quiet / terrain / score")
    end
end
