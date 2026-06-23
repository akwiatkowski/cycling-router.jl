# Contracted base-cost road graph (CSR).
#
# This is the heart of the build tool and the part the Go generator got wrong. Two ideas:
#
#  1. CONTRACTION. The Go graph stored every OSM shape point as a node (10–20× bloat). Here a
#     node survives only if it is a *junction* — shared by >1 way, or a way endpoint, or a
#     self-intersection. The degree-2 chains between junctions collapse into a single edge that
#     carries the full polyline as geometry. Topology shrinks; shape is preserved on the edge.
#
#  2. INGREDIENTS, NOT BAKED COST. An edge stores `length_m` (the profile-independent base
#     cost) plus two enum "ingredients": `HighwayClass` and `SurfaceClass`. Riding-style cost
#     (road bike hates gravel; cyclists avoid main roads; hikers don't care) is applied at
#     query time from these enums — never baked into the stored graph.
#
# Coordinates are quantized to Int32 at 1e-6° (~11 cm), plenty for cycling. Edge *length* is
# computed from the original Float64 coords (haversine) BEFORE quantizing, so quantization
# never degrades distances.

using DataStructures: PriorityQueue, dequeue!, peek

# Mean Earth radius (IUGG), meters — used for haversine edge lengths.
const EARTH_RADIUS_M = 6_371_008.8
# Fixed-point scale for stored coordinates: 1e-6° ≈ 11 cm at the equator.
const QUANT_SCALE = 1_000_000

quantize(deg::Real)::Int32 = round(Int32, deg * QUANT_SCALE)
dequantize(q::Integer)::Float64 = q / QUANT_SCALE

"Great-circle distance between two WGS84 points, in meters."
function haversine(lat1::Real, lon1::Real, lat2::Real, lon2::Real)
    φ1, φ2 = deg2rad(lat1), deg2rad(lat2)
    dφ, dλ = deg2rad(lat2 - lat1), deg2rad(lon2 - lon1)
    a = sin(dφ / 2)^2 + cos(φ1) * cos(φ2) * sin(dλ / 2)^2
    return 2 * EARTH_RADIUS_M * asin(min(1.0, sqrt(a)))
end

"""
Road class of an edge — an *ingredient*, not a cost. `PRIMARY` ≈ Polish droga krajowa / main
road (cyclists usually avoid), `SECONDARY` ≈ droga wojewódzka, down to quiet tracks and paths.
Motorways/trunks never reach the graph (excluded by `rideable`).
"""
@enum HighwayClass begin
    HW_PRIMARY
    HW_SECONDARY
    HW_TERTIARY
    HW_UNCLASSIFIED
    HW_RESIDENTIAL
    HW_LIVING_STREET
    HW_SERVICE
    HW_TRACK
    HW_PATH
    HW_CYCLEWAY
    HW_FOOTWAY
    HW_PEDESTRIAN
    HW_BRIDLEWAY
    HW_STEPS
    HW_OTHER
end

const HIGHWAY_CLASS_MAP = Dict(
    "primary" => HW_PRIMARY, "primary_link" => HW_PRIMARY,
    "secondary" => HW_SECONDARY, "secondary_link" => HW_SECONDARY,
    "tertiary" => HW_TERTIARY, "tertiary_link" => HW_TERTIARY,
    "unclassified" => HW_UNCLASSIFIED, "road" => HW_UNCLASSIFIED,
    "residential" => HW_RESIDENTIAL,
    "living_street" => HW_LIVING_STREET,
    "service" => HW_SERVICE,
    "track" => HW_TRACK,
    "path" => HW_PATH,
    "cycleway" => HW_CYCLEWAY,
    "footway" => HW_FOOTWAY,
    "pedestrian" => HW_PEDESTRIAN,
    "bridleway" => HW_BRIDLEWAY,
    "steps" => HW_STEPS,
)

"Map a way's `highway` tag to a `HighwayClass` (`HW_OTHER` if unrecognized)."
highway_class(tags::AbstractDict)::HighwayClass =
    get(HIGHWAY_CLASS_MAP, lowercase(get(tags, "highway", "")), HW_OTHER)

"""
    edge_directions(tags) -> (forward::Bool, backward::Bool)

Which directions a bicycle may travel a way. `oneway:bicycle` overrides `oneway`; `oneway=-1`
is a reversed one-way. Default is bidirectional.
"""
function edge_directions(tags::AbstractDict)
    ob = lowercase(get(tags, "oneway:bicycle", ""))
    ob == "no" && return (true, true)
    ob == "yes" && return (true, false)
    ow = lowercase(get(tags, "oneway", ""))
    ow in ("yes", "true", "1") && return (true, false)
    (ow == "-1" || ow == "reverse") && return (false, true)
    return (true, true)
end

"""
Contracted road graph in CSR (compressed sparse row) form — flat arrays, directed edges.

For node `i` (1-based), its outgoing edges are the slots `offsets[i] : offsets[i+1]-1`; slot
`e` goes to `targets[e]` with base cost `length_m[e]` and ingredients `hwclass[e]`,`surface[e]`.
Each edge's polyline geometry (including both endpoints) is `geom_*[geom_offsets[e]:geom_offsets[e+1]-1]`.
All coordinates are quantized Int32 at `QUANT_SCALE`.
"""
struct RoadGraph
    n_nodes::Int
    lat::Vector{Int32}
    lon::Vector{Int32}
    offsets::Vector{Int32}        # n_nodes + 1
    targets::Vector{Int32}        # n_edges
    length_m::Vector{Float32}     # n_edges (base cost)
    hwclass::Vector{UInt8}        # n_edges (HighwayClass ordinal)
    surface::Vector{UInt8}        # n_edges (SurfaceClass ordinal)
    geom_offsets::Vector{Int32}   # n_edges + 1
    geom_lat::Vector{Int32}
    geom_lon::Vector{Int32}
end

n_edges(g::RoadGraph) = length(g.targets)
nodecoord(g::RoadGraph, i::Integer) = Coord(dequantize(g.lat[i]), dequantize(g.lon[i]))

# Intermediate directed edge produced during the build, before CSR packing.
struct BuildEdge
    u::Int64                      # source junction (OSM node id)
    v::Int64                      # target junction (OSM node id)
    length_m::Float64
    hwclass::UInt8
    surface::UInt8
    geom::Vector{Tuple{Int32,Int32}}  # quantized (lat, lon), u → v order
end

"""
    build_graph(nodes, ways; quant_scale=QUANT_SCALE) -> RoadGraph

Build the contracted base-cost graph from parsed OSM. Steps: keep rideable ways → find junctions
→ contract degree-2 chains into geometry-carrying edges → keep the largest connected component →
pack into CSR. Only `length_m` is a cost; highway/surface classes ride along as ingredients.
"""
function build_graph(nodes::Vector{OSMNode}, ways::Vector{OSMWay})
    nodemap = Dict{Int64,OSMNode}(n.id => n for n in nodes)
    rways = OSMWay[w for w in ways if rideable(w.tags) && length(w.refs) >= 2]

    # --- 1. junctions: a node is kept if shared by >1 way, or a way endpoint --------------
    usage = Dict{Int64,Int}()
    endpoints = Set{Int64}()
    for w in rways
        for r in w.refs
            usage[r] = get(usage, r, 0) + 1
        end
        push!(endpoints, w.refs[1])
        push!(endpoints, w.refs[end])
    end
    isjunction(id) = get(usage, id, 0) >= 2 || id in endpoints

    # --- 2. contract each way into junction-to-junction edges -----------------------------
    edges = BuildEdge[]
    for w in rways
        refs = w.refs
        # Skip ways with any node clipped away at the region boundary (incomplete geometry).
        all(haskey(nodemap, r) for r in refs) || continue
        hw = UInt8(Int(highway_class(w.tags)))
        surf = UInt8(Int(surface_class(w.tags)))
        fwd, bwd = edge_directions(w.tags)

        seg_start = 1
        for k in 2:length(refs)
            (isjunction(refs[k]) || k == length(refs)) || continue
            len = 0.0
            geom = Tuple{Int32,Int32}[]
            for j in seg_start:k
                nd = nodemap[refs[j]]
                push!(geom, (quantize(nd.lat), quantize(nd.lon)))
                if j > seg_start
                    p = nodemap[refs[j-1]]
                    len += haversine(p.lat, p.lon, nd.lat, nd.lon)
                end
            end
            u, v = refs[seg_start], refs[k]
            if u != v && len > 0          # drop degenerate zero-length / self segments
                fwd && push!(edges, BuildEdge(u, v, len, hw, surf, geom))
                bwd && push!(edges, BuildEdge(v, u, len, hw, surf, reverse(geom)))
            end
            seg_start = k
        end
    end

    # --- 3. dense node indexing -----------------------------------------------------------
    idset = Set{Int64}()
    for e in edges
        push!(idset, e.u, e.v)
    end
    jids = sort!(collect(idset))
    idx = Dict{Int64,Int}(id => i for (i, id) in enumerate(jids))

    # --- 4. largest connected component (undirected) via union-find -----------------------
    parent = collect(1:length(jids))
    function find(x)
        while parent[x] != x
            parent[x] = parent[parent[x]]   # path halving
            x = parent[x]
        end
        return x
    end
    function union!(a, b)
        ra, rb = find(a), find(b)
        ra != rb && (parent[ra] = rb)
    end
    for e in edges
        union!(idx[e.u], idx[e.v])
    end
    compsize = Dict{Int,Int}()
    for i in 1:length(jids)
        r = find(i)
        compsize[r] = get(compsize, r, 0) + 1
    end
    keep_root = isempty(compsize) ? 0 : argmax(compsize)   # root of the largest component

    # Re-index kept nodes into a compact 1..V range.
    kept = Int[]
    for i in 1:length(jids)
        find(i) == keep_root && push!(kept, i)
    end
    newidx = Dict{Int,Int}(old => new for (new, old) in enumerate(kept))
    n_nodes = length(kept)

    lat = Vector{Int32}(undef, n_nodes)
    lon = Vector{Int32}(undef, n_nodes)
    for (new, old) in enumerate(kept)
        nd = nodemap[jids[old]]
        lat[new] = quantize(nd.lat)
        lon[new] = quantize(nd.lon)
    end

    # --- 5. pack directed edges into CSR, grouped by source -------------------------------
    kept_edges = [e for e in edges if find(idx[e.u]) == keep_root]
    # bucket edges by new source index to build the offsets array
    by_src = [Int[] for _ in 1:n_nodes]
    for (ei, e) in enumerate(kept_edges)
        push!(by_src[newidx[idx[e.u]]], ei)
    end

    m = length(kept_edges)
    offsets = Vector{Int32}(undef, n_nodes + 1)
    targets = Vector{Int32}(undef, m)
    length_m = Vector{Float32}(undef, m)
    hwclass = Vector{UInt8}(undef, m)
    surface = Vector{UInt8}(undef, m)
    geom_offsets = Vector{Int32}(undef, m + 1)
    geom_lat = Int32[]
    geom_lon = Int32[]

    offsets[1] = 1
    geom_offsets[1] = 1
    slot = 1
    for s in 1:n_nodes
        for ei in by_src[s]
            e = kept_edges[ei]
            targets[slot] = newidx[idx[e.v]]
            length_m[slot] = Float32(e.length_m)
            hwclass[slot] = e.hwclass
            surface[slot] = e.surface
            for (qlat, qlon) in e.geom
                push!(geom_lat, qlat)
                push!(geom_lon, qlon)
            end
            geom_offsets[slot+1] = geom_offsets[slot] + length(e.geom)
            slot += 1
        end
        offsets[s+1] = slot
    end

    return RoadGraph(n_nodes, lat, lon, offsets, targets, length_m, hwclass, surface,
                     geom_offsets, geom_lat, geom_lon)
end

"""
    nearest_node(g, coord) -> Int

Index of the graph node closest to `coord` (brute-force haversine). Fine for snapping a
handful of endpoints; a spatial index comes with the real router.
"""
function nearest_node(g::RoadGraph, c::Coord)
    best, bestd = 0, Inf
    for i in 1:g.n_nodes
        d = haversine(c.lat, c.lon, dequantize(g.lat[i]), dequantize(g.lon[i]))
        if d < bestd
            best, bestd = i, d
        end
    end
    return best
end

"""
    shortest_path_length(g, src, dst) -> Float32

Dijkstra over `length_m` from node `src` to `dst`; `Inf32` if unreachable. This is a SMOKE
TEST proving the CSR format is routable — not the real router (bidirectional A* with profile
weighting lands in the routing phase).
"""
function shortest_path_length(g::RoadGraph, src::Integer, dst::Integer)
    dist = fill(Inf32, g.n_nodes)
    dist[src] = 0f0
    pq = PriorityQueue{Int,Float32}()
    pq[src] = 0f0
    while !isempty(pq)
        u = dequeue!(pq)
        u == dst && return dist[u]
        for e in g.offsets[u]:(g.offsets[u+1]-1)
            v = g.targets[e]
            nd = dist[u] + g.length_m[e]
            if nd < dist[v]
                dist[v] = nd
                pq[v] = nd
            end
        end
    end
    return dist[dst]
end
