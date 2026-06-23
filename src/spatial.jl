# Uniform-grid spatial index for nearest-node snapping.
#
# The router must snap a query coordinate (A / B) to the closest graph node. Brute-force
# `nearest_node` is O(V) — fine for a smoke test, hopeless at region scale. A uniform grid
# buckets nodes by cell; a query searches its own cell, then expanding rings, stopping once no
# unsearched ring could hold anything closer than the best found so far.
#
# Cells are sized in meters (converted to degree spans at the index's mid-latitude), so a cell
# is ~`cell_m` on each side and the ring-termination bound is simply `ring × cell_m`.

"Uniform grid over a graph's node coordinates. `cells[(i,j)]` lists node indices in cell (i,j)."
struct GridIndex
    min_lat::Float64
    min_lon::Float64
    cell_lat::Float64        # cell height in degrees
    cell_lon::Float64        # cell width in degrees
    cell_m::Float64          # nominal cell size in meters (both dims)
    nlat::Int
    nlon::Int
    cells::Dict{Tuple{Int,Int},Vector{Int}}
end

# Cell (i,j) containing a coordinate, clamped to the grid.
function _cell_of(idx::GridIndex, lat::Float64, lon::Float64)
    i = clamp(floor(Int, (lat - idx.min_lat) / idx.cell_lat) + 1, 1, idx.nlat)
    j = clamp(floor(Int, (lon - idx.min_lon) / idx.cell_lon) + 1, 1, idx.nlon)
    return (i, j)
end

# Cells at Chebyshev distance exactly `r` from (ci,cj).
function _ring_cells(ci::Int, cj::Int, r::Int)
    r == 0 && return [(ci, cj)]
    out = Tuple{Int,Int}[]
    for j in (cj-r):(cj+r)
        push!(out, (ci - r, j), (ci + r, j))
    end
    for i in (ci-r+1):(ci+r-1)
        push!(out, (i, cj - r), (i, cj + r))
    end
    return out
end

"""
    build_grid_index(g; cell_m=300.0) -> GridIndex

Bucket the graph's nodes into a uniform grid with ~`cell_m`-metre cells.
"""
function build_grid_index(g::RoadGraph; cell_m::Real = 300.0)
    g.n_nodes > 0 || throw(ArgumentError("cannot index an empty graph"))
    lats = (dequantize(q) for q in g.lat)
    lons = (dequantize(q) for q in g.lon)
    min_lat, max_lat = extrema(lats)
    min_lon, max_lon = extrema(lons)
    midlat = (min_lat + max_lat) / 2
    cell_lat = cell_m / 111_320                      # ~m per degree latitude
    cell_lon = cell_m / (111_320 * cosd(midlat))     # longitude shrinks with latitude
    nlat = max(1, ceil(Int, (max_lat - min_lat) / cell_lat) + 1)
    nlon = max(1, ceil(Int, (max_lon - min_lon) / cell_lon) + 1)

    idx = GridIndex(min_lat, min_lon, cell_lat, cell_lon, Float64(cell_m), nlat, nlon,
                    Dict{Tuple{Int,Int},Vector{Int}}())
    for v in 1:g.n_nodes
        key = _cell_of(idx, dequantize(g.lat[v]), dequantize(g.lon[v]))
        push!(get!(idx.cells, key, Int[]), v)
    end
    return idx
end

"""
    snap(g, idx, c::Coord) -> Int

Index of the graph node nearest to `c`. Searches expanding rings of cells; once a candidate is
found, stops as soon as the next ring's minimum possible distance (`ring × cell_m`) exceeds the
best distance so far. Equivalent result to brute-force `nearest_node`, but near-O(1) in practice.
"""
function snap(g::RoadGraph, idx::GridIndex, c::Coord)
    ci, cj = _cell_of(idx, c.lat, c.lon)
    best, bestd = 0, Inf
    rmax = max(idx.nlat, idx.nlon)
    r = 0
    while r <= rmax
        for (i, j) in _ring_cells(ci, cj, r)
            (1 <= i <= idx.nlat && 1 <= j <= idx.nlon) || continue
            bucket = get(idx.cells, (i, j), nothing)
            bucket === nothing && continue
            for v in bucket
                d = haversine(c.lat, c.lon, dequantize(g.lat[v]), dequantize(g.lon[v]))
                if d < bestd
                    best, bestd = v, d
                end
            end
        end
        # ring r+1 (and beyond) can't be closer than r*cell_m → safe to stop.
        best != 0 && r * idx.cell_m >= bestd && return best
        r += 1
    end
    return best
end
