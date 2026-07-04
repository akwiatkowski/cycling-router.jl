#!/usr/bin/env julia
#
# Render a DTM COVERAGE map — where we have bare-earth elevation data and where it's missing.
#
#   mise exec -- julia --project=. bin/render-dtm-coverage.jl [output.jpg]
#
# Green = a valid (non-void) DTM cell exists; red = missing (no cached chunk, OR a void cell inside
# a partially-covered chunk — the common gap now that we prefer 5 m sheets and skip the 1 m WCS).
# Coverage is computed from the ACTUAL mosaicked data, so partially-covered 0.1° chunks show their
# real interior gaps rather than reading as fully covered.
#
# Knobs (env):
#   DTM_BBOX   "minlat,minlon,maxlat,maxlon" to map a sub-area (default: all of Poland)
#   DTM_RES_M  resolution of the cached grids to read (default DTM_DEFAULT_RESOLUTION_M = 10)
#   DTM_WIDTH  output width in pixels (default 2000; height follows geographic aspect)

using CyclingRouter
using Printf
const M = CyclingRouter

parse_bbox(s) = (p = parse.(Float64, split(s, ",")); BBox(p[1], p[2], p[3], p[4]))

const BBOX   = haskey(ENV, "DTM_BBOX") ? parse_bbox(ENV["DTM_BBOX"]) : POLAND_BBOX
const RES_M  = parse(Float64, get(ENV, "DTM_RES_M", string(DTM_DEFAULT_RESOLUTION_M)))
const WIDTH  = parse(Int, get(ENV, "DTM_WIDTH", "2000"))
const OUTPUT = length(ARGS) >= 1 ? ARGS[1] : joinpath(dtm_render_dir(), "dtm-coverage.jpg")

function main()
    nx, ny = raster_dims(BBOX, WIDTH)
    println("DTM coverage map")
    @printf("  extent : %.2f,%.2f → %.2f,%.2f  (%d m grids)\n",
            BBOX.min_lat, BBOX.min_lon, BBOX.max_lat, BBOX.max_lon, round(Int, RES_M))
    println("  size   : $(nx)×$(ny) px")
    println("  output : $OUTPUT")
    println(repeat("─", 60))

    t0 = time()
    elev = mosaic_dtm(BBOX, nx, ny; resolution_m = RES_M, report = m -> print("\r  ", rpad(m, 56)))
    println()
    img, present, total = colorize_coverage(elev)
    save_image(OUTPUT, img)

    pct = 100 * present / total
    @printf("done in %s — %.1f%% of the framed area has data (green), %.1f%% missing (red)\n",
            M.format_duration(time() - t0), pct, 100 - pct)
    println("wrote $OUTPUT ($(M.format_bytes(filesize(OUTPUT))))")
end

main()
