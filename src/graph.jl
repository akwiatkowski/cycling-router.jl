# Contracted base-cost road graph (CSR).
#
# This is the heart of the build tool and the part the Go generator got wrong. Three ideas:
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
#  3. GEOMETRY DEDUP. A two-way street is two directed edges that share one physical polyline.
#     Geometry is therefore stored once per *undirected segment*; each directed edge references
#     a segment id + a `reversed` flag. The hot per-edge scalars (length, classes) stay inline
#     for the A* loop; only the cold, bulky geometry is shared. This is also what keeps the
#     resident topology small (geometry is the bulk and can be mmap'd separately, Phase 4).
#
# Coordinates are quantized to Int32 at 1e-6° (~11 cm). Edge *length* is computed from the
# original Float64 coords (haversine) BEFORE quantizing, so quantization never degrades distances.

using DataStructures: PriorityQueue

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

Node `i` (1-based) has outgoing edges in slots `offsets[i] : offsets[i+1]-1`; edge slot `e`
goes to `targets[e]` with base cost `length_m[e]` and ingredients `hwclass[e]`, `surface[e]`.

Geometry is deduped per undirected segment: edge `e` uses segment `geom_seg[e]`, traversed in
reverse iff `geom_rev[e]`. Segment `s`'s polyline points (both endpoints included) are
`seg_lat/seg_lon[seg_offsets[s] : seg_offsets[s+1]-1]`. All coordinates are quantized Int32.

Hot path (A*) touches only `offsets/targets/length_m`; geometry is cold (final route only).
"""
struct RoadGraph
    n_nodes::Int
    lat::Vector{Int32}
    lon::Vector{Int32}
    # CSR directed edges
    offsets::Vector{Int32}        # n_nodes + 1
    targets::Vector{Int32}        # n_edges
    length_m::Vector{Float32}     # n_edges (base cost)
    hwclass::Vector{UInt8}        # n_edges (HighwayClass ordinal)
    surface::Vector{UInt8}        # n_edges (SurfaceClass ordinal)
    geom_seg::Vector{Int32}       # n_edges → segment id (1-based)
    geom_rev::Vector{Bool}        # n_edges → traverse segment geometry reversed?
    # geometry table — one entry per undirected segment (the bulk, cold data)
    n_segs::Int
    seg_offsets::Vector{Int32}    # n_segs + 1
    seg_lat::Vector{Int32}
    seg_lon::Vector{Int32}
end

n_edges(g::RoadGraph) = length(g.targets)
nodecoord(g::RoadGraph, i::Integer) = Coord(dequantize(g.lat[i]), dequantize(g.lon[i]))

"""
    edge_geometry(g, e) -> Vector{Coord}

The polyline of directed edge `e` in travel order (segment geometry, reversed if `geom_rev[e]`).
Used to materialize a chosen route — not touched during search.
"""
function edge_geometry(g::RoadGraph, e::Integer)
    s = g.geom_seg[e]
    rng = g.seg_offsets[s]:(g.seg_offsets[s+1] - 1)
    pts = [Coord(dequantize(g.seg_lat[i]), dequantize(g.seg_lon[i])) for i in rng]
    return g.geom_rev[e] ? reverse(pts) : pts
end

# --- intermediate build types (before CSR packing) -----------------------------------------
struct BuildSeg
    u::Int64                      # endpoint junction (OSM node id), geometry in u→v order
    v::Int64
    length_m::Float64
    hwclass::UInt8
    surface::UInt8
    glat::Vector{Int32}
    glon::Vector{Int32}
end

struct BuildDirEdge
    src::Int64
    dst::Int64
    seg::Int                      # index into the seg list
    rev::Bool
    length_m::Float64
    hwclass::UInt8
    surface::UInt8
end

"""
    build_graph(nodes, ways) -> RoadGraph

Build the contracted base-cost graph from parsed OSM. Steps: keep rideable ways → find junctions
→ contract degree-2 chains into geometry-carrying segments + directed edges → keep the largest
connected component → pack into CSR with deduped segment geometry.
"""
function build_graph(nodes::Vector{OSMNode}, ways::Vector{OSMWay})
    nodemap = Dict{Int64,OSMNode}(n.id => n for n in nodes)
    rways = OSMWay[w for w in ways if rideable(w.tags) && length(w.refs) >= 2]

    # --- 1. junctions: kept if shared by >1 way, or a way endpoint ------------------------
    usage = Dict{Int64,Int}()
    endpoints = Set{Int64}()
    for w in rways
        for r in w.refs
            usage[r] = get(usage, r, 0) + 1
        end
        push!(endpoints, w.refs[1], w.refs[end])
    end
    isjunction(id) = get(usage, id, 0) >= 2 || id in endpoints

    # --- 2. contract each way into segments (geometry once) + directed edges --------------
    segs = BuildSeg[]
    dedges = BuildDirEdge[]
    for w in rways
        refs = w.refs
        all(haskey(nodemap, r) for r in refs) || continue   # skip ways clipped at the boundary
        hw = UInt8(Int(highway_class(w.tags)))
        surf = UInt8(Int(surface_class(w.tags)))
        fwd, bwd = edge_directions(w.tags)

        seg_start = 1
        for k in 2:length(refs)
            (isjunction(refs[k]) || k == length(refs)) || continue
            glat = Int32[]
            glon = Int32[]
            len = 0.0
            for j in seg_start:k
                nd = nodemap[refs[j]]
                push!(glat, quantize(nd.lat))
                push!(glon, quantize(nd.lon))
                if j > seg_start
                    p = nodemap[refs[j-1]]
                    len += haversine(p.lat, p.lon, nd.lat, nd.lon)
                end
            end
            u, v = refs[seg_start], refs[k]
            if u != v && len > 0
                push!(segs, BuildSeg(u, v, len, hw, surf, glat, glon))
                sid = length(segs)
                fwd && push!(dedges, BuildDirEdge(u, v, sid, false, len, hw, surf))
                bwd && push!(dedges, BuildDirEdge(v, u, sid, true, len, hw, surf))
            end
            seg_start = k
        end
    end

    # --- 3. dense node indexing -----------------------------------------------------------
    idset = Set{Int64}()
    for e in dedges
        push!(idset, e.src, e.dst)
    end
    jids = sort!(collect(idset))
    idx = Dict{Int64,Int}(id => i for (i, id) in enumerate(jids))

    # --- 4. largest connected component (undirected) via union-find -----------------------
    parent = collect(1:length(jids))
    function find(x)
        while parent[x] != x
            parent[x] = parent[parent[x]]
            x = parent[x]
        end
        return x
    end
    function union!(a, b)
        ra, rb = find(a), find(b)
        ra != rb && (parent[ra] = rb)
    end
    for e in dedges
        union!(idx[e.src], idx[e.dst])
    end
    compsize = Dict{Int,Int}()
    for i in 1:length(jids)
        r = find(i)
        compsize[r] = get(compsize, r, 0) + 1
    end
    keep_root = isempty(compsize) ? 0 : argmax(compsize)

    kept_nodes = Int[i for i in 1:length(jids) if find(i) == keep_root]
    newidx = Dict{Int,Int}(old => new for (new, old) in enumerate(kept_nodes))
    n_nodes = length(kept_nodes)

    lat = Vector{Int32}(undef, n_nodes)
    lon = Vector{Int32}(undef, n_nodes)
    for (new, old) in enumerate(kept_nodes)
        nd = nodemap[jids[old]]
        lat[new] = quantize(nd.lat)
        lon[new] = quantize(nd.lon)
    end

    # --- 5. re-index segments referenced by kept edges, build geometry CSR ----------------
    kept_edges = BuildDirEdge[e for e in dedges if find(idx[e.src]) == keep_root]
    segmap = Dict{Int,Int}()                       # old seg id → new (1-based, in first-seen order)
    for e in kept_edges
        haskey(segmap, e.seg) || (segmap[e.seg] = length(segmap) + 1)
    end
    n_segs = length(segmap)
    seg_order = Vector{Int}(undef, n_segs)         # new seg id → old seg id
    for (old, new) in segmap
        seg_order[new] = old
    end
    seg_offsets = Vector{Int32}(undef, n_segs + 1)
    seg_offsets[1] = 1
    seg_lat = Int32[]
    seg_lon = Int32[]
    for s in 1:n_segs
        bs = segs[seg_order[s]]
        append!(seg_lat, bs.glat)
        append!(seg_lon, bs.glon)
        seg_offsets[s+1] = seg_offsets[s] + length(bs.glat)
    end

    # --- 6. pack directed edges into CSR, grouped by source -------------------------------
    by_src = [Int[] for _ in 1:n_nodes]
    for (ei, e) in enumerate(kept_edges)
        push!(by_src[newidx[idx[e.src]]], ei)
    end

    m = length(kept_edges)
    offsets = Vector{Int32}(undef, n_nodes + 1)
    targets = Vector{Int32}(undef, m)
    length_m = Vector{Float32}(undef, m)
    hwclass = Vector{UInt8}(undef, m)
    surface = Vector{UInt8}(undef, m)
    geom_seg = Vector{Int32}(undef, m)
    geom_rev = Vector{Bool}(undef, m)

    offsets[1] = 1
    slot = 1
    for s in 1:n_nodes
        for ei in by_src[s]
            e = kept_edges[ei]
            targets[slot] = newidx[idx[e.dst]]
            length_m[slot] = Float32(e.length_m)
            hwclass[slot] = e.hwclass
            surface[slot] = e.surface
            geom_seg[slot] = segmap[e.seg]
            geom_rev[slot] = e.rev
            slot += 1
        end
        offsets[s+1] = slot
    end

    return RoadGraph(n_nodes, lat, lon, offsets, targets, length_m, hwclass, surface,
                     geom_seg, geom_rev, n_segs, seg_offsets, seg_lat, seg_lon)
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
        u = popfirst!(pq).first        # min-priority key (DataStructures ≥0.19 API)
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
