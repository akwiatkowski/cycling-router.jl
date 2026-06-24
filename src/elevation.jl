# SRTM elevation reader (Phase 10).
#
# Reads 1-arc-second HGT tiles (3601×3601 big-endian Int16, SW-corner named `N52E016.hgt.gz`,
# row 0 = north edge, voids = -32768). Used only to derive the TERRAIN ruggedness field — we
# never store absolute height, just local relief. Tiles are gunzipped on demand and cached.
#
# No GDAL dependency: gunzip via a shell-out, parse the raw Int16 grid ourselves.

"SRTM tile directory: `\$SRTM_DIR`, else `\$LLM_INPUT/srtm`."
srtm_dir() = get(ENV, "SRTM_DIR", joinpath(get(ENV, "LLM_INPUT", homedir()), "srtm"))

const _SRTM_N = 3601                       # samples per side (1-arc-second)
const _SRTM_VOID = Int16(-32768)
const _SRTM_CACHE = Dict{String,Union{Vector{Int16},Nothing}}()

# Tile key for a degree cell, e.g. (52,16) → "N52E016" (Poland is N/E).
_tile_key(latf::Int, lonf::Int) = string("N", lpad(latf, 2, '0'), "E", lpad(lonf, 3, '0'))

# Load (and cache) a tile's Int16 grid (host-endian), or `nothing` if the file is absent.
function _load_tile(latf::Int, lonf::Int)
    key = _tile_key(latf, lonf)
    haskey(_SRTM_CACHE, key) && return _SRTM_CACHE[key]
    path = joinpath(srtm_dir(), key * ".hgt.gz")
    if !isfile(path)
        _SRTM_CACHE[key] = nothing
        return nothing
    end
    raw = read(`gzip -dc $path`)                       # gunzip to bytes
    vals = ntoh.(reinterpret(Int16, raw))              # HGT is big-endian → host order
    grid = Vector{Int16}(vals)
    _SRTM_CACHE[key] = grid
    return grid
end

# Elevation sample (meters) of a tile grid at 0-based (row-from-north, col-from-west).
@inline _at(grid, r::Int, c::Int) = grid[r * _SRTM_N + c + 1]

"""
    elevation_at(lat, lon) -> Float64

Bilinearly-interpolated elevation in meters at a WGS84 point. Returns 0.0 where no tile covers
the point; voids are treated as 0.
"""
function elevation_at(lat::Real, lon::Real)
    latf = floor(Int, lat)
    lonf = floor(Int, lon)
    grid = _load_tile(latf, lonf)
    grid === nothing && return 0.0
    last = _SRTM_N - 1
    fx = clamp((lon - lonf) * last, 0.0, Float64(last))          # col from west
    fy = clamp((latf + 1 - lat) * last, 0.0, Float64(last))      # row from north
    c0 = floor(Int, fx); c1 = min(c0 + 1, last)
    r0 = floor(Int, fy); r1 = min(r0 + 1, last)
    tx = fx - c0; ty = fy - r0
    val(r, c) = (v = _at(grid, r, c); v == _SRTM_VOID ? 0.0 : Float64(v))
    top = val(r0, c0) * (1 - tx) + val(r0, c1) * tx
    bot = val(r1, c0) * (1 - tx) + val(r1, c1) * tx
    return top * (1 - ty) + bot * ty
end
