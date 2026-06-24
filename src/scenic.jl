# Scenic feature extraction (Phase 9) — via `osmium export` GeoJSON.
#
# Using osmium export (not OPL) buys two things essential to the nature score:
#   • multipolygon RELATIONS are assembled — big lakes and national parks (which are relations
#     we'd otherwise skip) come through as real polygons;
#   • areas arrive as filled polygons, so "inside the forest" reads as forest (not "far from a
#     boundary vertex" — the old vertex-sampling distortion).
#
# We classify each feature into: nature land/water types (the mosaic), rivers (water lines),
# landmark points (viewpoint/peak), parks, national parks (protected land), and cities.

"osmium tag-filter set for scenic features (nature/green/water + protected land + POIs + places)."
const SCENIC_FILTER = ["nwr/natural", "nwr/landuse", "nwr/leisure", "nwr/waterway", "nwr/water",
                       "nwr/boundary", "nwr/tourism", "n/place"]
const SCENIC_FILTER_VERSION = "scenic-v3"

"Distinct nature land/water categories — the 'types' whose mosaic drives the nature score."
@enum NatureCategory NAT_WATER_LINE NAT_WATER_AREA NAT_WETLAND NAT_FOREST NAT_MEADOW NAT_SCRUB NAT_ORCHARD

is_water(c::NatureCategory) = c == NAT_WATER_LINE || c == NAT_WATER_AREA

"Classify a tag dict into one nature category (or `nothing`). Water first so it wins overlaps."
function nature_category(t::AbstractDict)
    haskey(t, "waterway") && return NAT_WATER_LINE
    (haskey(t, "water") || get(t, "natural", "") == "water" ||
     get(t, "landuse", "") in ("reservoir", "basin")) && return NAT_WATER_AREA
    get(t, "natural", "") == "wetland" && return NAT_WETLAND
    (get(t, "natural", "") == "wood" || get(t, "landuse", "") == "forest") && return NAT_FOREST
    get(t, "natural", "") in ("scrub", "heath") && return NAT_SCRUB
    get(t, "landuse", "") in ("orchard", "vineyard") && return NAT_ORCHARD
    (get(t, "landuse", "") in ("meadow", "grass", "village_green", "recreation_ground", "greenfield") ||
     get(t, "natural", "") == "grassland") && return NAT_MEADOW
    return nothing
end

"A park (`leisure=park`/`garden`) — a +bonus, not a mosaic type."
is_park(t::AbstractDict) = get(t, "leisure", "") in ("park", "garden")
"Protected land (national park / nature reserve / protected_area) — a stronger +bonus."
is_national_park(t::AbstractDict) =
    get(t, "boundary", "") in ("national_park", "protected_area") || get(t, "leisure", "") == "nature_reserve"
"A landmark point (viewpoint or peak)."
is_landmark(t::AbstractDict) = get(t, "tourism", "") == "viewpoint" || get(t, "natural", "") == "peak"

"A city/town with a quietness penalty (bigger place = larger penalty)."
struct City
    coord::Coord
    penalty::Float64
end
function _city_penalty(t::AbstractDict)
    pl = get(t, "place", "")
    pl == "city" && return 2.0
    pl == "town" && return 1.0
    return 0.0
end

"""
    busy_road_penalty(tags) -> Float64

Quietness penalty weight for a highway by class (used on the highway ingest's ways): motorway/
trunk 2.0, primary (≈ droga krajowa) 1.5, secondary (≈ wojewódzka) 1.2, else 0.
"""
function busy_road_penalty(t::AbstractDict)
    hw = get(t, "highway", "")
    (hw == "motorway" || hw == "motorway_link" || hw == "trunk" || hw == "trunk_link") && return 2.0
    (hw == "primary" || hw == "primary_link") && return 1.5
    (hw == "secondary" || hw == "secondary_link") && return 1.2
    return 0.0
end

# Geometry aliases (WGS84 lon/lat tuples).
const Ring = Vector{Tuple{Float64,Float64}}    # a polygon ring or a polyline
const Poly = Vector{Ring}                       # [outer ring, hole rings…]

"""
Geometry collected for the nature score: categorized area polygons + water lines (rivers),
landmark points (viewpoint/peak), park & national-park polygons, and cities (for quietness).
"""
struct NatureFeatures
    areas::Vector{Tuple{NatureCategory,Poly}}
    water_lines::Vector{Ring}
    landmarks::Vector{Coord}
    parks::Vector{Poly}
    national_parks::Vector{Poly}
    cities::Vector{City}
end

# --- GeoJSON geometry extractors ([lon, lat]) ----------------------------------------------
_ring(coords) = Tuple{Float64,Float64}[(Float64(p[1]), Float64(p[2])) for p in coords]
function _polys(geom)
    geom.type == "Polygon" && return Poly[Ring[_ring(r) for r in geom.coordinates]]
    geom.type == "MultiPolygon" && return Poly[Ring[_ring(r) for r in poly] for poly in geom.coordinates]
    return Poly[]
end
function _lines(geom)
    geom.type == "LineString" && return Ring[_ring(geom.coordinates)]
    geom.type == "MultiLineString" && return Ring[_ring(l) for l in geom.coordinates]
    return Ring[]
end

"""
    scenic_features(region; source_pbf, workdir=mktempdir()) -> NatureFeatures

Extract scenic geometry for a region via osmium export (relations assembled).
"""
function scenic_features(region::Region; source_pbf::AbstractString, workdir::AbstractString = mktempdir())
    gj = region_to_geojson(region, source_pbf; workdir = workdir, filter = SCENIC_FILTER, tag = "scenic")
    areas = Tuple{NatureCategory,Poly}[]
    water_lines = Ring[]
    landmarks = Coord[]
    parks = Poly[]
    nps = Poly[]
    cities = City[]

    for line in eachline(gj)
        s = strip(line, '\x1e')                       # geojsonseq records are RS-prefixed
        isempty(s) && continue
        f = JSON3.read(s)
        (haskey(f, :geometry) && f.geometry !== nothing && haskey(f, :properties)) || continue
        g = f.geometry
        t = Dict{String,String}(string(k) => string(v) for (k, v) in pairs(f.properties))

        if g.type == "Point"
            c = g.coordinates
            is_landmark(t) && push!(landmarks, Coord(Float64(c[2]), Float64(c[1])))
            cp = _city_penalty(t)
            cp > 0 && push!(cities, City(Coord(Float64(c[2]), Float64(c[1])), cp))
            continue
        end

        ps = _polys(g)
        if !isempty(ps)
            is_national_park(t) && append!(nps, ps)
            is_park(t) && append!(parks, ps)
            cat = nature_category(t)
            if cat !== nothing
                cat == NAT_WATER_LINE && (cat = NAT_WATER_AREA)   # a water polygon is an area, not a line
                for p in ps
                    push!(areas, (cat, p))
                end
            end
            continue
        end

        if nature_category(t) == NAT_WATER_LINE      # rivers/streams as lines
            append!(water_lines, _lines(g))
        end
    end
    return NatureFeatures(areas, water_lines, landmarks, parks, nps, cities)
end
