#!/usr/bin/env julia
#
# Render a hypsometric HEIGHT MAP from the cached bare-earth DTM (4K-wide by default).
#
#   mise exec -- julia --project=. bin/render-dtm-heightmap.jl [output.jpg]
#
# Elevation is tinted lowland-green → tan → brown → rock → snow, stretched over the 1st/99th
# percentiles of the framed data. Only cells we actually have are drawn; everything missing (no
# cached chunk or a void cell) is left as the dark "no data" background — so the image doubles as a
# coverage view. Uses the same `mosaic_dtm` core as the coverage map.
#
# Knobs (env):
#   DTM_BBOX   "minlat,minlon,maxlat,maxlon" to render a sub-area (default: all of Poland)
#   DTM_RES_M  resolution of the cached grids to read (default DTM_DEFAULT_RESOLUTION_M = 10)
#   DTM_WIDTH  output width in pixels (default 3840 = 4K UHD; height follows geographic aspect)
#   DTM_ELEV_LO / DTM_ELEV_HI  fix the tint range in metres (default: 1st/99th percentile stretch)

using CyclingRouter
using Printf
const M = CyclingRouter

parse_bbox(s) = (p = parse.(Float64, split(s, ",")); BBox(p[1], p[2], p[3], p[4]))
opt_float(k)  = haskey(ENV, k) ? parse(Float64, ENV[k]) : nothing

const BBOX   = haskey(ENV, "DTM_BBOX") ? parse_bbox(ENV["DTM_BBOX"]) : POLAND_BBOX
const RES_M  = parse(Float64, get(ENV, "DTM_RES_M", string(DTM_DEFAULT_RESOLUTION_M)))
const WIDTH  = parse(Int, get(ENV, "DTM_WIDTH", "3840"))
const OUTPUT = length(ARGS) >= 1 ? ARGS[1] : joinpath(dtm_render_dir(), "dtm-heightmap.jpg")

function main()
    nx, ny = raster_dims(BBOX, WIDTH)
    println("DTM hypsometric height map")
    @printf("  extent : %.2f,%.2f → %.2f,%.2f  (%d m grids)\n",
            BBOX.min_lat, BBOX.min_lon, BBOX.max_lat, BBOX.max_lon, round(Int, RES_M))
    println("  size   : $(nx)×$(ny) px")
    println("  output : $OUTPUT")
    println(repeat("─", 60))

    t0 = time()
    elev = mosaic_dtm(BBOX, nx, ny; resolution_m = RES_M, report = m -> print("\r  ", rpad(m, 56)))
    println()
    img, lo, hi = colorize_elevation(elev; lo = opt_float("DTM_ELEV_LO"), hi = opt_float("DTM_ELEV_HI"))
    save_image(OUTPUT, img)

    @printf("done in %s — tint range %.0f–%.0f m\n", M.format_duration(time() - t0), lo, hi)
    println("wrote $OUTPUT ($(M.format_bytes(filesize(OUTPUT))))")
end

main()
