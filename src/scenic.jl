# Scenic feature extraction (Phase 7a) — categorized.
#
# Two SEPARATE scenic ingredients are produced downstream, never composited:
#   • DIVERSITY  — richness of *distinct* nature categories nearby (a mosaic of forest + water +
#                  meadow scores high; a uniform field scores low). Ported from the Go app's
#                  cellRichness / category weights.
#   • QUIETNESS  — distance from busy roads (drogi krajowe / primary / secondary / motorway) and
#                  from cities. Computed from the highway ways (busy_road_penalty) + place nodes.
#
# This module extracts the raw material: categorized nature vertices, scenic POIs, and cities.
# (Busy roads come from the highway ingest's parsed ways, reused — no separate road extraction.)

"osmium tag-filter set for scenic features: nature/green/water areas, POIs, and places (cities)."
const SCENIC_FILTER = ["nwr/natural", "nwr/landuse", "nwr/leisure", "nwr/waterway", "nwr/water",
                       "nwr/tourism", "nwr/historic", "n/place"]
const SCENIC_FILTER_VERSION = "scenic-v2"

"""
Distinct nature categories (after the Go app). DIVERSITY counts how many of these are present
near a point — a mix is scenic, a monoculture is not. Weights reflect scenic value.
"""
@enum NatureCategory NAT_WATER_LINE NAT_WATER_AREA NAT_WETLAND NAT_FOREST NAT_MEADOW NAT_SCRUB NAT_ORCHARD

const NATURE_CATEGORY_WEIGHT = Dict(
    NAT_WATER_LINE => 2.0, NAT_WATER_AREA => 2.0, NAT_WETLAND => 1.8,
    NAT_FOREST => 1.0, NAT_MEADOW => 0.8, NAT_SCRUB => 0.5, NAT_ORCHARD => 0.6,
)

"True for water categories (used for the diversity 'has water' bonus)."
is_water(cat::NatureCategory) = cat == NAT_WATER_LINE || cat == NAT_WATER_AREA

"""
    nature_category(tags) -> Union{NatureCategory,Nothing}

Classify a way's tags into one nature category (or `nothing` if not a scenic natural feature).
Water is checked first so rivers/lakes win over any landuse overlap.
"""
function nature_category(tags::AbstractDict)
    haskey(tags, "waterway") && return NAT_WATER_LINE
    (haskey(tags, "water") || get(tags, "natural", "") == "water" ||
     get(tags, "landuse", "") in ("reservoir", "basin")) && return NAT_WATER_AREA
    get(tags, "natural", "") == "wetland" && return NAT_WETLAND
    (get(tags, "natural", "") == "wood" || get(tags, "landuse", "") == "forest") && return NAT_FOREST
    get(tags, "natural", "") in ("scrub", "heath") && return NAT_SCRUB
    get(tags, "landuse", "") in ("orchard", "vineyard") && return NAT_ORCHARD
    (get(tags, "landuse", "") in ("meadow", "grass", "village_green", "recreation_ground", "greenfield") ||
     get(tags, "natural", "") == "grassland" ||
     get(tags, "leisure", "") in ("park", "garden", "common", "nature_reserve")) && return NAT_MEADOW
    return nothing
end

"A weighted scenic point of interest (viewpoint/peak/etc) — a routing bonus."
struct ScenicPoint
    coord::Coord
    weight::Float64
    kind::String
end

function _scenic_weight(tags::AbstractDict)
    tour = get(tags, "tourism", "")
    nat = get(tags, "natural", "")
    tour == "viewpoint" && return (1.0, "viewpoint")
    nat == "peak" && return (1.0, "peak")
    tour == "attraction" && return (0.7, "attraction")
    haskey(tags, "historic") && return (0.5, "historic")
    tour == "picnic_site" && return (0.4, "picnic_site")
    return (0.0, "")
end

"A city/town with a quietness penalty (bigger place = larger penalty, reaching farther)."
struct City
    coord::Coord
    penalty::Float64
end

# City penalty by place type (after Go: base town 1.0, large city 2.0). Villages ignored (too dense).
function _city_penalty(tags::AbstractDict)
    pl = get(tags, "place", "")
    pl == "city" && return 2.0
    pl == "town" && return 1.0
    return 0.0
end

"""
    busy_road_penalty(tags) -> Float64

Quietness penalty weight for a highway way by class: motorway/trunk 2.0, primary (≈ droga
krajowa) 1.5, secondary (≈ wojewódzka) 1.2, else 0. Applied to the highway ways from ingest.
"""
function busy_road_penalty(tags::AbstractDict)
    hw = get(tags, "highway", "")
    (hw == "motorway" || hw == "motorway_link" || hw == "trunk" || hw == "trunk_link") && return 2.0
    (hw == "primary" || hw == "primary_link") && return 1.5
    (hw == "secondary" || hw == "secondary_link") && return 1.2
    return 0.0
end

# A tagged node — like OSMNode but keeping tags (scenic POIs / places live in node tags).
struct TaggedNode
    id::Int64
    lon::Float64
    lat::Float64
    tags::Dict{String,String}
end

"""
    parse_features(io) -> (nodes, ways)

Parse an OPL stream keeping NODE tags (unlike `parse_opl`). Reuses the shared OPL helpers.
"""
function parse_features(io::IO)
    nodes = TaggedNode[]
    ways = OSMWay[]
    for line in eachline(io)
        isempty(line) && continue
        kind = line[1]
        cols = split(line, ' ')
        if kind == 'n'
            id = parse(Int64, rest(cols[1]))
            lon = lat = 0.0
            tags = Dict{String,String}()
            for j in 2:length(cols)
                col = cols[j]
                isempty(col) && continue
                d = col[1]
                if d == 'x'
                    lon = parse(Float64, rest(col))
                elseif d == 'y'
                    lat = parse(Float64, rest(col))
                elseif d == 'T'
                    tags = parse_tags(rest(col))
                end
            end
            push!(nodes, TaggedNode(id, lon, lat, tags))
        elseif kind == 'w'
            id = parse(Int64, rest(cols[1]))
            refs = Int64[]
            tags = Dict{String,String}()
            for j in 2:length(cols)
                col = cols[j]
                isempty(col) && continue
                d = col[1]
                if d == 'T'
                    tags = parse_tags(rest(col))
                elseif d == 'N'
                    refs = parse_noderefs(rest(col))
                end
            end
            push!(ways, OSMWay(id, refs, tags))
        end
    end
    return (nodes = nodes, ways = ways)
end

"""
    scenic_features(region; source_pbf, workdir=mktempdir()) -> NamedTuple

Extract scenic raw material:
- `nature`  — `Vector{Tuple{NatureCategory,Coord}}` (categorized nature-area vertices).
- `scenic`  — `Vector{ScenicPoint}` (weighted POIs).
- `cities`  — `Vector{City}` (place=city/town with quietness penalty).
- `opl`     — path to the scenic OPL.
"""
function scenic_features(region::Region; source_pbf::AbstractString, workdir::AbstractString = mktempdir())
    opl = region_to_opl(region, source_pbf; workdir = workdir, filter = SCENIC_FILTER, tag = "scenic")
    parsed = open(parse_features, opl)
    nodemap = Dict{Int64,TaggedNode}(n.id => n for n in parsed.nodes)

    nature = Tuple{NatureCategory,Coord}[]
    for w in parsed.ways
        cat = nature_category(w.tags)
        cat === nothing && continue
        for r in w.refs
            nd = get(nodemap, r, nothing)
            nd === nothing || push!(nature, (cat, Coord(nd.lat, nd.lon)))
        end
    end

    scenic = ScenicPoint[]
    cities = City[]
    for n in parsed.nodes
        w, kind = _scenic_weight(n.tags)
        w > 0 && push!(scenic, ScenicPoint(Coord(n.lat, n.lon), w, kind))
        cp = _city_penalty(n.tags)
        cp > 0 && push!(cities, City(Coord(n.lat, n.lon), cp))
    end

    return (nature = nature, scenic = scenic, cities = cities, opl = opl)
end
