# Route materialization + GPX output.
#
# A* returns node/edge indices; this turns that into a usable route: the full polyline (stitched
# from per-edge segment geometry), a length/cost summary, and a surface/highway breakdown
# ("why this route" — how much gravel vs paved, how much main road). Then GPX for the blog/Garmin.

using Printf: @sprintf

"""
A materialized route: the polyline plus summary stats and per-class length breakdowns.
`surface_m` / `highway_m` give meters spent on each `SurfaceClass` / `HighwayClass` — the
explainability surface (e.g. "82% paved, 3.1 km on main roads").
"""
struct Route
    coords::Vector{Coord}
    length_m::Float64
    cost::Float64
    profile::String
    surface_m::Dict{SurfaceClass,Float64}
    highway_m::Dict{HighwayClass,Float64}
    diversity::Float64       # mean per-edge diversity along the route (NaN if no scenic data)
    quiet::Float64           # mean per-edge quietness (NaN if no scenic data)
    terrain::Float64         # mean per-edge hilly-ness (NaN if no scenic data)
end

"""
    route_geometry(g, path) -> Vector{Coord}

Stitch a path's per-edge polylines into one continuous coordinate list. Consecutive edges share
a junction, so the duplicated point is dropped at each seam.
"""
function route_geometry(g::RoadGraph, path::PathResult)
    coords = Coord[]
    for (k, e) in enumerate(path.edges)
        seg = edge_geometry(g, e)
        append!(coords, k == 1 ? seg : @view seg[2:end])   # drop the shared junction point
    end
    isempty(path.edges) && !isempty(path.nodes) && push!(coords, nodecoord(g, path.nodes[1]))
    return coords
end

"""
    materialize_route(g, path, profile_name; scenic=nothing) -> Route

Build the full `Route` (geometry + breakdowns) from an A* `PathResult`. If `scenic` ingredients
are given, also report the route's mean diversity and quietness.
"""
function materialize_route(g::RoadGraph, path::PathResult, profile_name::AbstractString; scenic = nothing)
    surface_m = Dict{SurfaceClass,Float64}()
    highway_m = Dict{HighwayClass,Float64}()
    for e in path.edges
        L = Float64(g.length_m[e])
        sc = SurfaceClass(Int(g.surface[e]))
        hc = HighwayClass(Int(g.hwclass[e]))
        surface_m[sc] = get(surface_m, sc, 0.0) + L
        highway_m[hc] = get(highway_m, hc, 0.0) + L
    end
    diversity = quiet = terrain = NaN
    if scenic !== nothing && !isempty(path.edges)
        sd = sq = st = 0.0
        for e in path.edges
            sd += scenic.diversity[e]
            sq += scenic.quiet[e]
            st += scenic.terrain[e]
        end
        diversity = sd / length(path.edges)
        quiet = sq / length(path.edges)
        terrain = st / length(path.edges)
    end
    return Route(route_geometry(g, path), path.length_m, path.cost, String(profile_name),
                 surface_m, highway_m, diversity, quiet, terrain)
end

"""
    find_route(g, idx, profile, from, to; scenic=nothing, adventurousness=0, …) -> Union{Route,Nothing}

End-to-end: snap → A* (optionally scenic-weighted) → materialize. `nothing` if no route exists.
Scenic keyword args are forwarded to the router; if `scenic` is given the result reports mean
diversity/quietness.
"""
function find_route(g::RoadGraph, idx::GridIndex, p::Profile, from::Coord, to::Coord;
                    scenic = nothing, adventurousness::Real = 0.0,
                    diversity_w::Real = 1.0, quiet_w::Real = 1.0, hilliness::Real = 0.0)
    path = find_path(g, idx, p, from, to; scenic = scenic, adventurousness = adventurousness,
                     diversity_w = diversity_w, quiet_w = quiet_w, hilliness = hilliness)
    path === nothing && return nothing
    return materialize_route(g, path, p.name; scenic = scenic)
end

"""
A suggested route option: a materialized `route`, its `label` (Fast / Balanced / Scenic / Grand
Tour), the extra distance over the fastest route (`detour_pct`), and the internal scenic strength
that produced it (0 for Fast).
"""
struct RouteOption
    label::String
    route::Route
    detour_pct::Float64
    scenic_strength::Float64
end

"""
    suggest_routes(g, idx, profile, from, to; scenic, hilliness=0, diversity_w=1, quiet_w=1) -> Vector{RouteOption}

Generate a SET of route choices: a **Fast** baseline (shortest under the profile) plus scenic
alternatives at increasing detour (**Balanced / Scenic / Grand Tour**). Scenic quality (diversity +
quietness) is always maximised; `hilliness` ∈ [−1,+1] applies to every scenic option. Candidates
come from sweeping `ROUTE_SET_STRENGTHS`, then each `ROUTE_SET_TARGETS` bucket is filled by the
candidate whose actual detour-vs-fast is closest to its target, de-duplicated by edge set. Returns
just `[Fast]` when no `scenic` ingredients are supplied, or `[]` if `from`→`to` is unreachable.
"""
function suggest_routes(g::RoadGraph, idx::GridIndex, p::Profile, from::Coord, to::Coord;
                        scenic = nothing, hilliness::Real = 0.0,
                        diversity_w::Real = 1.0, quiet_w::Real = 1.0)
    src = snap(g, idx, from); dst = snap(g, idx, to)
    fast = astar(g, p, src, dst)
    fast === nothing && return RouteOption[]
    Lfast = max(fast.length_m, 1.0)
    opts = RouteOption[RouteOption("Fast", materialize_route(g, fast, p.name; scenic = scenic), 0.0, 0.0)]
    scenic === nothing && return opts

    cands = NamedTuple{(:s, :path, :detour, :edges),Tuple{Float64,PathResult,Float64,Set{Int}}}[]
    for s in ROUTE_SET_STRENGTHS
        r = astar(g, p, src, dst; scenic = scenic, adventurousness = s, hilliness = hilliness,
                  diversity_w = diversity_w, quiet_w = quiet_w)
        r === nothing && continue
        push!(cands, (s = s, path = r, detour = r.length_m / Lfast - 1.0, edges = Set(r.edges)))
    end

    seen = Set{Set{Int}}([Set(fast.edges)])      # dedupe each option vs the fast route and each other
    for (label, tgt) in ROUTE_SET_TARGETS
        best = nothing; bestd = Inf
        for c in cands
            c.edges in seen && continue
            d = abs(c.detour - tgt)
            d < bestd && (bestd = d; best = c)
        end
        best === nothing && continue
        push!(seen, best.edges)
        push!(opts, RouteOption(label, materialize_route(g, best.path, p.name; scenic = scenic),
                                best.detour * 100, best.s))
    end
    return opts
end

_xml_escape(s) = replace(s, "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", "\"" => "&quot;", "'" => "&apos;")

"""
    to_gpx(route; name=\"route\", creator=\"CyclingRouter.jl\") -> String

GPX 1.1 document with the route as a single track. (Elevation is added once the DEM ingredient
lands.)
"""
function to_gpx(r::Route; name::AbstractString = "route", creator::AbstractString = "CyclingRouter.jl")
    io = IOBuffer()
    nm = _xml_escape(name)
    write(io, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
    write(io, "<gpx version=\"1.1\" creator=\"$(_xml_escape(creator))\" xmlns=\"http://www.topografix.com/GPX/1/1\">\n")
    write(io, "  <metadata><name>$nm</name></metadata>\n")
    write(io, "  <trk><name>$nm</name><trkseg>\n")
    for c in r.coords
        write(io, @sprintf("    <trkpt lat=\"%.7f\" lon=\"%.7f\"></trkpt>\n", c.lat, c.lon))
    end
    write(io, "  </trkseg></trk>\n</gpx>\n")
    return String(take!(io))
end

"Write `route` as a GPX file at `path`; returns `path`."
function write_gpx(path::AbstractString, r::Route; kwargs...)
    open(io -> write(io, to_gpx(r; kwargs...)), path, "w")
    return path
end
