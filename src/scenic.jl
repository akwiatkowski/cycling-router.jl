# Scenic feature extraction (Phase 7a).
#
# A second osmium pass over the region for nature/scenic tags. Produces the raw material for the
# scenic raster (7b): "nature points" (vertices of forests/water/parks/meadows — what we want to
# be NEAR) and weighted "scenic points" (viewpoints, peaks, attractions — bonuses).
#
# Routing nodes carry no tags (the OPL routing parser drops them), but scenic POINTS are tagged
# nodes — so this module has its own tagged parser. Kept separate on purpose: the routing hot
# path never pays for tag dicts on nodes.

"osmium tag-filter set for scenic features (node/way/relation with any of these keys)."
const SCENIC_FILTER = ["nwr/natural", "nwr/landuse", "nwr/leisure", "nwr/waterway", "nwr/water",
                       "nwr/tourism", "nwr/historic"]
const SCENIC_FILTER_VERSION = "scenic-v1"

# "Green/blue" area tags whose geometry vertices count as nature proximity points.
const NATURE_LANDUSE = Set(["forest", "meadow", "grass", "orchard", "vineyard", "village_green",
                            "recreation_ground", "greenfield"])
const NATURE_NATURAL = Set(["wood", "scrub", "heath", "grassland", "wetland", "water", "beach", "tree_row"])
const NATURE_LEISURE = Set(["park", "nature_reserve", "garden", "common"])

"True if a way's tags mark it as a scenic natural/green/water area or watercourse."
function is_nature_area(tags::AbstractDict)
    haskey(tags, "waterway") && return true
    haskey(tags, "water") && return true
    get(tags, "natural", "") in NATURE_NATURAL && return true
    get(tags, "landuse", "") in NATURE_LANDUSE && return true
    get(tags, "leisure", "") in NATURE_LEISURE && return true
    return false
end

"A weighted scenic point of interest (viewpoint/peak/etc) used as a routing bonus."
struct ScenicPoint
    coord::Coord
    weight::Float64
    kind::String
end

# A scenic point's weight by tag, or 0.0 if the node isn't a scenic POI.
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

# A tagged node — like OSMNode but keeping tags (scenic points live in node tags).
struct TaggedNode
    id::Int64
    lon::Float64
    lat::Float64
    tags::Dict{String,String}
end

"""
    parse_features(io) -> (nodes, ways)

Parse an OPL stream keeping NODE tags (unlike `parse_opl`). `nodes` are `TaggedNode`s, `ways`
are `OSMWay`s. Reuses the shared OPL helpers (`parse_tags`, `parse_noderefs`, `rest`).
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

Extract scenic raw material for a region:
- `nature`  — `Vector{Coord}` of nature-area geometry vertices (forests/water/parks/meadows…).
- `scenic`  — `Vector{ScenicPoint}` of weighted POIs (viewpoints, peaks, attractions, …).
- `opl`     — path to the scenic OPL produced.
"""
function scenic_features(region::Region; source_pbf::AbstractString, workdir::AbstractString = mktempdir())
    opl = region_to_opl(region, source_pbf; workdir = workdir, filter = SCENIC_FILTER, tag = "scenic")
    parsed = open(parse_features, opl)
    nodemap = Dict{Int64,TaggedNode}(n.id => n for n in parsed.nodes)

    nature = Coord[]
    for w in parsed.ways
        is_nature_area(w.tags) || continue
        for r in w.refs
            nd = get(nodemap, r, nothing)
            nd === nothing || push!(nature, Coord(nd.lat, nd.lon))
        end
    end

    scenic = ScenicPoint[]
    for n in parsed.nodes
        w, kind = _scenic_weight(n.tags)
        w > 0 && push!(scenic, ScenicPoint(Coord(n.lat, n.lon), w, kind))
    end

    return (nature = nature, scenic = scenic, opl = opl)
end
