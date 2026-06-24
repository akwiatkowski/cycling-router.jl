# Scenic raster fields (Phase 7b) — TWO separate ingredients, never composited.
#
#   DiversityField — landscape richness: how many DISTINCT nature categories (forest, water,
#                    wetland, meadow, …) are present within a radius. A mosaic scores high, a
#                    monoculture low. Ported from the Go app's cellRichness (category weights +
#                    "has water" bonus). This is what makes "near green" discriminate.
#   QuietnessField — 1 = quiet, 0 = noisy: penalizes proximity to busy roads (drogi krajowe /
#                    primary / secondary / motorway) and to cities.
#
# Both are stored and sampled separately so the query layer (7d) can weight them independently
# with the rider's preferences. Distance transforms + splats are GPU-able (CPU now; Metal later).

abstract type ScalarField end

"A scalar score raster over a region. `score[i,j]` ∈ [0,1]; cell ~`cell_m` square."
struct DiversityField <: ScalarField
    min_lat::Float64
    min_lon::Float64
    cell_lat::Float64
    cell_lon::Float64
    cell_m::Float64
    nlat::Int
    nlon::Int
    score::Matrix{Float32}
end

struct QuietnessField <: ScalarField
    min_lat::Float64
    min_lon::Float64
    cell_lat::Float64
    cell_lon::Float64
    cell_m::Float64
    nlat::Int
    nlon::Int
    score::Matrix{Float32}
end

# 2-pass chamfer distance transform: distance (cell units) to the nearest `true` cell.
function _chamfer_dt(occ::BitMatrix)
    n, m = size(occ)
    INF = Float64(n + m + 10)
    d = fill(INF, n, m)
    @inbounds for j in 1:m, i in 1:n
        occ[i, j] && (d[i, j] = 0.0)
    end
    o, dg = 1.0, sqrt(2.0)
    @inbounds for i in 1:n, j in 1:m
        v = d[i, j]
        i > 1 && (v = min(v, d[i-1, j] + o))
        j > 1 && (v = min(v, d[i, j-1] + o))
        i > 1 && j > 1 && (v = min(v, d[i-1, j-1] + dg))
        i > 1 && j < m && (v = min(v, d[i-1, j+1] + dg))
        d[i, j] = v
    end
    @inbounds for i in n:-1:1, j in m:-1:1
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

# Grid geometry for a bbox at ~cell_m cells.
function _grid_dims(bbox::BBox, cell_m::Real)
    midlat = (bbox.min_lat + bbox.max_lat) / 2
    cell_lat = cell_m / 111_320
    cell_lon = cell_m / (111_320 * cosd(midlat))
    nlat = max(1, ceil(Int, (bbox.max_lat - bbox.min_lat) / cell_lat) + 1)
    nlon = max(1, ceil(Int, (bbox.max_lon - bbox.min_lon) / cell_lon) + 1)
    return (bbox.min_lat, bbox.min_lon, cell_lat, cell_lon, nlat, nlon)
end

"""
    scenic_score(field, c::Coord) -> Float32

Score in [0,1] at coordinate `c` (nearest-cell lookup). Works for any `ScalarField`.
"""
function scenic_score(field::ScalarField, c::Coord)
    i = _cell_i(field.min_lat, field.cell_lat, field.nlat, c.lat)
    j = _cell_j(field.min_lon, field.cell_lon, field.nlon, c.lon)
    return @inbounds field.score[i, j]
end

"""
    build_diversity_field(bbox, nature; cell_m, decay_m=DIVERSITY_DECAY_M, scale=DIVERSITY_SCALE) -> DiversityField

Richness raster via PROXIMITY DECAY (not a hard radius). For each nature category, distance-
transform its occupancy, then each cell gets `weight × exp(−dist/decay)` — so a category counts
only where it's genuinely close. Sum across categories, add `WATER_BONUS ×` nearest-water
proximity, normalize by `scale`. A cell scores high only where several DISTINCT categories sit
close together — which is what keeps the score from saturating everywhere.
"""
function build_diversity_field(bbox::BBox, nature::Vector{Tuple{NatureCategory,Coord}};
                               cell_m::Real = NATURE_FIELD_CELL_M, decay_m::Real = DIVERSITY_DECAY_M,
                               scale::Real = DIVERSITY_SCALE)
    min_lat, min_lon, cell_lat, cell_lon, nlat, nlon = _grid_dims(bbox, cell_m)
    ci(lat) = _cell_i(min_lat, cell_lat, nlat, lat)
    cj(lon) = _cell_j(min_lon, cell_lon, nlon, lon)

    occ = Dict{NatureCategory,BitMatrix}()
    for (cat, c) in nature
        m = get!(() -> falses(nlat, nlon), occ, cat)
        m[ci(c.lat), cj(c.lon)] = true
    end

    richness = zeros(Float32, nlat, nlon)
    water = zeros(Float32, nlat, nlon)
    for (cat, m) in occ
        any(m) || continue
        d = _chamfer_dt(m)
        w = Float32(NATURE_CATEGORY_WEIGHT[cat])
        iswater = is_water(cat)
        @inbounds for idx in eachindex(richness)
            pres = Float32(exp(-(d[idx] * cell_m) / decay_m))   # ≈1 only when this category is close
            richness[idx] += w * pres
            iswater && water[idx] < pres && (water[idx] = pres)
        end
    end

    score = Matrix{Float32}(undef, nlat, nlon)
    @inbounds for idx in eachindex(score)
        r = richness[idx] + Float32(WATER_BONUS) * water[idx]
        score[idx] = clamp(r / Float32(scale), 0f0, 1f0)
    end
    return DiversityField(min_lat, min_lon, cell_lat, cell_lon, Float64(cell_m), nlat, nlon, score)
end

"""
    build_quietness_field(bbox, busy, cities; cell_m=100, busy_decay_m=700, city_radius_m=40000,
                          busy_w=1.0, city_w=0.3) -> QuietnessField

Quietness raster (1 = quiet). `busy` is `Vector{(penalty, Coord)}` from highway ways
(`busy_road_penalty`): each splats a distance-decayed penalty. `cities` add a penalty that fades
out to `city_radius_m`. Noise = busy + city; quietness = clamp(1 − noise, 0, 1).
"""
function build_quietness_field(bbox::BBox, busy::Vector{Tuple{Float64,Coord}}, cities::Vector{City};
                               cell_m::Real = QUIET_FIELD_CELL_M, busy_decay_m::Real = QUIET_BUSY_DECAY_M,
                               city_radius_m::Real = QUIET_CITY_RADIUS_M, busy_w::Real = QUIET_BUSY_WEIGHT,
                               city_w::Real = QUIET_CITY_WEIGHT)
    min_lat, min_lon, cell_lat, cell_lon, nlat, nlon = _grid_dims(bbox, cell_m)
    ci(lat) = _cell_i(min_lat, cell_lat, nlat, lat)
    cj(lon) = _cell_j(min_lon, cell_lon, nlon, lon)

    noise = zeros(Float32, nlat, nlon)

    # Busy-road noise = the STRONGEST nearby road influence (max, not sum) — otherwise a road's
    # many vertices over-count and saturate the whole region to "noisy".
    rad = ceil(Int, 3 * busy_decay_m / cell_m)
    for (pen, c) in busy
        pen <= 0 && continue
        pi, pj = ci(c.lat), cj(c.lon)
        for di in -rad:rad, dj in -rad:rad
            i, j = pi + di, pj + dj
            (1 <= i <= nlat && 1 <= j <= nlon) || continue
            dm = hypot(di * cell_m, dj * cell_m)
            @inbounds noise[i, j] = max(noise[i, j], Float32(busy_w * pen * exp(-dm / busy_decay_m)))
        end
    end

    if !isempty(cities)
        @inbounds for j in 1:nlon, i in 1:nlat
            lat = min_lat + (i - 0.5) * cell_lat
            lon = min_lon + (j - 0.5) * cell_lon
            best = 0.0
            for ct in cities
                d = haversine(lat, lon, ct.coord.lat, ct.coord.lon)
                d < city_radius_m || continue
                term = ct.penalty * (1 - d / city_radius_m)
                term > best && (best = term)
            end
            noise[i, j] += Float32(city_w * best)
        end
    end

    score = Matrix{Float32}(undef, nlat, nlon)
    @inbounds for idx in eachindex(score)
        score[idx] = clamp(1f0 - noise[idx], 0f0, 1f0)
    end
    return QuietnessField(min_lat, min_lon, cell_lat, cell_lon, Float64(cell_m), nlat, nlon, score)
end
