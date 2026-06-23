# A* routing over the contracted graph with a riding-style profile.
#
# Edge cost comes from the profile (`edge_cost`): neutral roads cost their length, bad ones are
# penalized, forbidden ones (Inf) are skipped entirely. The heuristic is the straight-line
# (haversine) distance to the target — admissible because every multiplier is ≥ 1.0, so a
# stored edge never costs less than its geometric length, and the straight line never
# over-estimates the remaining cost. (Unidirectional for now; bidirectional needs a reverse CSR
# and is a later optimization.)

using DataStructures: PriorityQueue

"""
Result of a route query.
- `nodes`    — node indices from source to target.
- `edges`    — edge slots traversed (`length(nodes) - 1`).
- `cost`     — total profile-weighted cost.
- `length_m` — total geometric length in meters.
"""
struct PathResult
    nodes::Vector{Int}
    edges::Vector{Int}
    cost::Float64
    length_m::Float64
end

function _reconstruct(g::RoadGraph, came_from, came_edge, src::Int, dst::Int, cost::Float64)
    nodes = Int[dst]
    edges = Int[]
    v = dst
    while v != src
        push!(edges, came_edge[v])
        v = came_from[v]
        push!(nodes, v)
    end
    reverse!(nodes)
    reverse!(edges)
    len = sum(g.length_m[e] for e in edges; init = 0.0)
    return PathResult(nodes, edges, cost, len)
end

"""
    astar(g, profile, src, dst) -> Union{PathResult,Nothing}

Least-profile-cost path between node indices `src` and `dst`, or `nothing` if unreachable (e.g.
the profile forbids every connecting edge). `src == dst` yields a trivial zero-length result.
"""
function astar(g::RoadGraph, profile::Profile, src::Integer, dst::Integer)
    (1 <= src <= g.n_nodes && 1 <= dst <= g.n_nodes) || throw(BoundsError(g, (src, dst)))
    src == dst && return PathResult([Int(src)], Int[], 0.0, 0.0)

    tlat, tlon = dequantize(g.lat[dst]), dequantize(g.lon[dst])
    h(v) = haversine(dequantize(g.lat[v]), dequantize(g.lon[v]), tlat, tlon)

    gscore = fill(Inf, g.n_nodes)
    gscore[src] = 0.0
    came_from = zeros(Int, g.n_nodes)
    came_edge = zeros(Int, g.n_nodes)
    closed = falses(g.n_nodes)
    open = PriorityQueue{Int,Float64}()
    open[Int(src)] = h(src)

    while !isempty(open)
        u = popfirst!(open).first
        u == dst && return _reconstruct(g, came_from, came_edge, Int(src), Int(dst), gscore[dst])
        closed[u] && continue                       # stale queue entry
        closed[u] = true
        for e in g.offsets[u]:(g.offsets[u+1]-1)
            v = g.targets[e]
            closed[v] && continue
            c = edge_cost(profile, g.length_m[e], g.hwclass[e], g.surface[e])
            isinf(c) && continue                    # forbidden by profile
            tentative = gscore[u] + c
            if tentative < gscore[v]
                gscore[v] = tentative
                came_from[v] = u
                came_edge[v] = e
                open[v] = tentative + h(v)
            end
        end
    end
    return nothing                                  # unreachable under this profile
end

"""
    find_path(g, idx, profile, from::Coord, to::Coord) -> Union{PathResult,Nothing}

Snap `from`/`to` to the nearest graph nodes (via the spatial index) and route between them.
"""
function find_path(g::RoadGraph, idx::GridIndex, profile::Profile, from::Coord, to::Coord)
    return astar(g, profile, snap(g, idx, from), snap(g, idx, to))
end
