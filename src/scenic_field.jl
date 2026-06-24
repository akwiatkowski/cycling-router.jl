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

struct TerrainField <: ScalarField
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

# Even-odd scanline fill of a polygon (all rings) into an occupancy grid → interiors marked, not
# just boundaries. `poly` is [outer, holes…] in lon/lat; holes fall out of even-odd parity.
function _fill_polygon!(occ::BitMatrix, poly::Poly, grid)
    min_lat, min_lon, cell_lat, cell_lon, nlat, nlon = grid
    latmin, latmax = Inf, -Inf
    for ring in poly, p in ring
        p[2] < latmin && (latmin = p[2])
        p[2] > latmax && (latmax = p[2])
    end
    i0 = clamp(floor(Int, (latmin - min_lat) / cell_lat) + 1, 1, nlat)
    i1 = clamp(floor(Int, (latmax - min_lat) / cell_lat) + 1, 1, nlat)
    xs = Float64[]
    for i in i0:i1
        lat = min_lat + (i - 0.5) * cell_lat
        empty!(xs)
        for ring in poly
            n = length(ring)
            for k in 1:n
                x1, y1 = ring[k]
                x2, y2 = ring[k == n ? 1 : k + 1]
                ((y1 <= lat) != (y2 <= lat)) && push!(xs, x1 + (lat - y1) / (y2 - y1) * (x2 - x1))
            end
        end
        isempty(xs) && continue
        sort!(xs)
        @inbounds for p in 1:2:(length(xs) - 1)
            ja = clamp(floor(Int, (xs[p] - min_lon) / cell_lon) + 1, 1, nlon)
            jb = clamp(floor(Int, (xs[p+1] - min_lon) / cell_lon) + 1, 1, nlon)
            for j in ja:jb
                occ[i, j] = true
            end
        end
    end
    return occ
end

# Mark grid cells along a polyline (rivers), stepping at ~cell resolution.
function _stamp_line!(occ::BitMatrix, line::Ring, grid)
    min_lat, min_lon, cell_lat, cell_lon, nlat, nlon = grid
    step = min(cell_lat, cell_lon)
    for k in 2:length(line)
        x1, y1 = line[k-1]
        x2, y2 = line[k]
        n = max(1, ceil(Int, hypot(x2 - x1, y2 - y1) / step))
        for s in 0:n
            lat = y1 + (y2 - y1) * s / n
            lon = x1 + (x2 - x1) * s / n
            occ[_cell_i(min_lat, cell_lat, nlat, lat), _cell_j(min_lon, cell_lon, nlon, lon)] = true
        end
    end
    return occ
end

# Distance-transform an occupancy grid → per-cell decayed presence ∈ (0,1].
_presence(occ::BitMatrix, cell_m::Real, decay_m::Real) =
    Float32.(exp.(.-(_chamfer_dt(occ) .* cell_m) ./ decay_m))

# Linear interpolation of the mosaic score from MOSAIC_SCORE_ANCHORS at effective type-count n.
function _mosaic_score(n::Real)
    a = MOSAIC_SCORE_ANCHORS
    n <= a[1][1] && return Float32(a[1][2])
    @inbounds for k in 2:length(a)
        if n <= a[k][1]
            x0, y0 = a[k-1]
            x1, y1 = a[k]
            return Float32(y0 + (y1 - y0) * (n - x0) / (x1 - x0))
        end
    end
    return Float32(a[end][2])
end

"""
    build_nature_field(bbox, nf; cell_m=NATURE_FIELD_CELL_M) -> DiversityField

The nature score raster. Areas are FILLED (interiors count), rivers stamped as lines, landmarks
marked. For each land/water type, presence = `exp(−dist/NATURE_DECAY_M)`; `n = Σ presences`; the
mosaic score is interpolated from `MOSAIC_SCORE_ANCHORS` (a few close types ≈ full). Then add the
viewpoint/peak, park, and national-park bonuses (each × its decayed presence), clamped to [0,1].
"""
function build_nature_field(bbox::BBox, nf::NatureFeatures; cell_m::Real = NATURE_FIELD_CELL_M)
    min_lat, min_lon, cell_lat, cell_lon, nlat, nlon = _grid_dims(bbox, cell_m)
    grid = (min_lat, min_lon, cell_lat, cell_lon, nlat, nlon)

    occ = Dict{NatureCategory,BitMatrix}()
    getocc(cat) = get!(() -> falses(nlat, nlon), occ, cat)
    for (cat, poly) in nf.areas
        _fill_polygon!(getocc(cat), poly, grid)
    end
    for line in nf.water_lines
        _stamp_line!(getocc(NAT_WATER_LINE), line, grid)
    end
    n_eff = zeros(Float32, nlat, nlon)
    for (_, m) in occ
        any(m) || continue
        pres = _presence(m, cell_m, NATURE_DECAY_M)
        @inbounds for idx in eachindex(n_eff)
            n_eff[idx] += pres[idx]
        end
    end

    parkocc = falses(nlat, nlon)
    for poly in nf.parks
        _fill_polygon!(parkocc, poly, grid)
    end
    npocc = falses(nlat, nlon)
    for poly in nf.national_parks
        _fill_polygon!(npocc, poly, grid)
    end
    lmocc = falses(nlat, nlon)
    for c in nf.landmarks
        lmocc[_cell_i(min_lat, cell_lat, nlat, c.lat), _cell_j(min_lon, cell_lon, nlon, c.lon)] = true
    end
    park = any(parkocc) ? _presence(parkocc, cell_m, NATURE_DECAY_M) : nothing
    np = any(npocc) ? _presence(npocc, cell_m, NATURE_DECAY_M) : nothing
    lm = any(lmocc) ? _presence(lmocc, cell_m, LANDMARK_DECAY_M) : nothing

    score = Matrix{Float32}(undef, nlat, nlon)
    @inbounds for idx in eachindex(score)
        s = _mosaic_score(n_eff[idx])
        lm === nothing || (s += Float32(VIEWPOINT_PEAK_BONUS) * lm[idx])
        park === nothing || (s += Float32(PARK_BONUS) * park[idx])
        np === nothing || (s += Float32(NATIONAL_PARK_BONUS) * np[idx])
        score[idx] = clamp(s, 0f0, 1f0)
    end
    return DiversityField(min_lat, min_lon, cell_lat, cell_lon, Float64(cell_m), nlat, nlon, score)
end

"""
    build_terrain_field(bbox; cell_m=TERRAIN_FIELD_CELL_M, slope_cap=TERRAIN_SLOPE_CAP) -> TerrainField

Ruggedness raster: sample SRTM elevation on the grid, take the local slope (central-difference
gradient magnitude, meters per meter), and map `clamp(slope/slope_cap, 0, 1)`. Hillier ground →
higher; flat plains → ~0. This is *relative* height change, never absolute elevation.
"""
function build_terrain_field(bbox::BBox; cell_m::Real = TERRAIN_FIELD_CELL_M, slope_cap::Real = TERRAIN_SLOPE_CAP,
                             elev::Function = elevation_at, smooth::Bool = true)
    min_lat, min_lon, cell_lat, cell_lon, nlat, nlon = _grid_dims(bbox, cell_m)
    E = Matrix{Float64}(undef, nlat, nlon)
    @inbounds for j in 1:nlon, i in 1:nlat
        E[i, j] = elev(min_lat + (i - 0.5) * cell_lat, min_lon + (j - 0.5) * cell_lon)
    end
    # 3×3 box blur to suppress surface noise (SRTM buildings/canopy). Skip for bare-earth (GUGiK).
    Es = E
    if smooth
        Es = Matrix{Float64}(undef, nlat, nlon)
        @inbounds for j in 1:nlon, i in 1:nlat
            im = max(1, i - 1); ip = min(nlat, i + 1)
            jm = max(1, j - 1); jp = min(nlon, j + 1)
            Es[i, j] = (E[im,jm]+E[im,j]+E[im,jp]+E[i,jm]+E[i,j]+E[i,jp]+E[ip,jm]+E[ip,j]+E[ip,jp]) / 9
        end
    end
    score = zeros(Float32, nlat, nlon)
    @inbounds for j in 1:nlon, i in 1:nlat
        im = max(1, i - 1); ip = min(nlat, i + 1)
        jm = max(1, j - 1); jp = min(nlon, j + 1)
        dz_dy = (Es[ip, j] - Es[im, j]) / ((ip - im) * cell_m)   # rise/run (lat axis)
        dz_dx = (Es[i, jp] - Es[i, jm]) / ((jp - jm) * cell_m)   # rise/run (lon axis)
        slope = sqrt(dz_dx^2 + dz_dy^2)
        score[i, j] = clamp(Float32(slope / slope_cap), 0f0, 1f0)
    end
    return TerrainField(min_lat, min_lon, cell_lat, cell_lon, Float64(cell_m), nlat, nlon, score)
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
