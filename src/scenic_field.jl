# Scenic raster field (Phase 7b).
#
# Turn the raw scenic features into a per-cell "niceness" score in [0,1] over the region:
#   1. Rasterize nature points → an occupancy grid (which cells touch forest/water/park).
#   2. Distance-transform it (2-pass chamfer) → distance to the nearest nature cell.
#   3. Decay that distance → a nature-proximity score (near greenery/water ≈ 1, far ≈ 0).
#   4. Splat weighted scenic POIs (viewpoints/peaks) as Gaussian-ish bonuses.
# The distance transform + splats are exactly GPU-friendly raster algebra — done on CPU here,
# structured so they can move to KernelAbstractions/Metal later (see finding 13163).

"A scenic score raster over a region. `score[i,j]` ∈ [0,1]; cell (i,j) covers a ~`cell_m` square."
struct ScenicField
    min_lat::Float64
    min_lon::Float64
    cell_lat::Float64
    cell_lon::Float64
    cell_m::Float64
    nlat::Int
    nlon::Int
    score::Matrix{Float32}
end

# 2-pass chamfer distance transform: distance (in cell units) from each cell to the nearest
# `true` cell in `occ`. Approximates Euclidean (orthogonal step 1, diagonal √2).
function _chamfer_dt(occ::BitMatrix)
    n, m = size(occ)
    INF = Float64(n + m + 10)
    d = fill(INF, n, m)
    @inbounds for j in 1:m, i in 1:n
        occ[i, j] && (d[i, j] = 0.0)
    end
    o, dg = 1.0, sqrt(2.0)
    @inbounds for i in 1:n, j in 1:m       # forward pass
        v = d[i, j]
        i > 1 && (v = min(v, d[i-1, j] + o))
        j > 1 && (v = min(v, d[i, j-1] + o))
        i > 1 && j > 1 && (v = min(v, d[i-1, j-1] + dg))
        i > 1 && j < m && (v = min(v, d[i-1, j+1] + dg))
        d[i, j] = v
    end
    @inbounds for i in n:-1:1, j in m:-1:1 # backward pass
        v = d[i, j]
        i < n && (v = min(v, d[i+1, j] + o))
        j < m && (v = min(v, d[i, j+1] + o))
        i < n && j < m && (v = min(v, d[i+1, j+1] + dg))
        i < n && j > 1 && (v = min(v, d[i+1, j-1] + dg))
        d[i, j] = v
    end
    return d
end

_cell_i(min_lat, cell_lat, nlat, lat) = clamp(floor(Int, (lat - min_lat) / cell_lat) + 1, 1, nlat)
_cell_j(min_lon, cell_lon, nlon, lon) = clamp(floor(Int, (lon - min_lon) / cell_lon) + 1, 1, nlon)

"""
    build_scenic_field(bbox, nature, scenic; cell_m=100, nature_decay_m=200, poi_decay_m=800,
                       nature_w=0.8, poi_w=0.6) -> ScenicField

Build the scenic score raster. `nature_decay_m` controls how fast the nature-proximity score
falls off with distance from greenery/water; `poi_decay_m` the reach of scenic-POI bonuses.
Scores are clamped to [0,1].
"""
function build_scenic_field(bbox::BBox, nature::Vector{Coord}, scenic::Vector{ScenicPoint};
                            cell_m::Real = 100.0, nature_decay_m::Real = 200.0,
                            poi_decay_m::Real = 800.0, nature_w::Real = 0.8, poi_w::Real = 0.6)
    midlat = (bbox.min_lat + bbox.max_lat) / 2
    cell_lat = cell_m / 111_320
    cell_lon = cell_m / (111_320 * cosd(midlat))
    nlat = max(1, ceil(Int, (bbox.max_lat - bbox.min_lat) / cell_lat) + 1)
    nlon = max(1, ceil(Int, (bbox.max_lon - bbox.min_lon) / cell_lon) + 1)
    ci(lat) = _cell_i(bbox.min_lat, cell_lat, nlat, lat)
    cj(lon) = _cell_j(bbox.min_lon, cell_lon, nlon, lon)

    occ = falses(nlat, nlon)
    for c in nature
        occ[ci(c.lat), cj(c.lon)] = true
    end
    dist = _chamfer_dt(occ)

    score = Matrix{Float32}(undef, nlat, nlon)
    @inbounds for j in 1:nlon, i in 1:nlat
        score[i, j] = nature_w * exp(-(dist[i, j] * cell_m) / nature_decay_m)
    end

    if !isempty(scenic)
        rad = ceil(Int, 3 * poi_decay_m / cell_m)        # splat out to ~3 decay lengths
        for p in scenic
            pi, pj = ci(p.coord.lat), cj(p.coord.lon)
            for di in -rad:rad, dj in -rad:rad
                i, j = pi + di, pj + dj
                (1 <= i <= nlat && 1 <= j <= nlon) || continue
                dm = hypot(di * cell_m, dj * cell_m)
                @inbounds score[i, j] += poi_w * p.weight * exp(-dm / poi_decay_m)
            end
        end
    end

    clamp!(score, 0f0, 1f0)
    return ScenicField(bbox.min_lat, bbox.min_lon, cell_lat, cell_lon, Float64(cell_m), nlat, nlon, score)
end

"""
    scenic_score(field, c::Coord) -> Float32

Nature/scenic score in [0,1] at coordinate `c` (nearest-cell lookup).
"""
function scenic_score(field::ScenicField, c::Coord)
    i = _cell_i(field.min_lat, field.cell_lat, field.nlat, c.lat)
    j = _cell_j(field.min_lon, field.cell_lon, field.nlon, c.lon)
    return @inbounds field.score[i, j]
end
