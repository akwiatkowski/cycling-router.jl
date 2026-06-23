# Per-edge scenic ingredients (Phase 7c).
#
# Sample the diversity and quietness fields along each graph edge → two Float32 values per edge.
# These are the "ingredients" the router bakes to order: stored SEPARATELY (diversity, quietness),
# aligned with the graph's edge slots, in their own artifact keyed to the graph version + scenic
# params. The graph never changes; preferences are applied at query time.

import Mmap

"Version of the scenic field algorithm/params. Bump to invalidate scenic artifacts on change."
const SCENIC_PARAMS_VERSION = "fields-v1"

"Per-edge scenic ingredients, aligned 1:1 with a `RoadGraph`'s directed edge slots."
struct ScenicIngredients
    diversity::Vector{Float32}
    quiet::Vector{Float32}
end

"""
    build_scenic_ingredients(g, div, qf) -> ScenicIngredients

For each edge, average the diversity and quietness fields over the edge's polyline geometry.
"""
function build_scenic_ingredients(g::RoadGraph, div::DiversityField, qf::QuietnessField)
    m = n_edges(g)
    diversity = Vector{Float32}(undef, m)
    quiet = Vector{Float32}(undef, m)
    for e in 1:m
        pts = edge_geometry(g, e)
        sd = 0f0
        sq = 0f0
        for c in pts
            sd += scenic_score(div, c)
            sq += scenic_score(qf, c)
        end
        n = max(1, length(pts))
        diversity[e] = sd / n
        quiet[e] = sq / n
    end
    return ScenicIngredients(diversity, quiet)
end

"""
    scenic_spec(region; source_pbf, graph_hash) -> ArtifactSpec

Artifact spec for a region's scenic ingredients. Keyed to the graph's `version_hash` (the
ingredients are aligned to that exact graph) plus the scenic filter + field-params versions.
"""
function scenic_spec(region::Region; source_pbf::AbstractString, graph_hash::AbstractString)
    return ArtifactSpec(region, :scenic; source_pbf = source_pbf,
                        osmium_filter = SCENIC_FILTER_VERSION,
                        build_params = Dict("graph" => graph_hash, "fields" => SCENIC_PARAMS_VERSION))
end

"Write the scenic ingredient arrays to flat binary files in `dir`. Returns a dims dict."
function write_scenic_files(dir::AbstractString, ing::ScenicIngredients)
    mkpath(dir)
    open(io -> write(io, ing.diversity), joinpath(dir, "diversity.f32"), "w")
    open(io -> write(io, ing.quiet), joinpath(dir, "quiet.f32"), "w")
    return Dict{String,Any}("n_edges" => length(ing.diversity),
                            "bytes" => sizeof(ing.diversity) + sizeof(ing.quiet))
end

"mmap the scenic ingredient arrays back from `dir`."
function load_scenic_files(dir::AbstractString)
    d = joinpath(dir, "diversity.f32")
    q = joinpath(dir, "quiet.f32")
    nd = filesize(d) ÷ sizeof(Float32)
    nq = filesize(q) ÷ sizeof(Float32)
    diversity = open(io -> Mmap.mmap(io, Vector{Float32}, nd), d, "r")
    quiet = open(io -> Mmap.mmap(io, Vector{Float32}, nq), q, "r")
    return ScenicIngredients(diversity, quiet)
end

"""
    build_region_scenic(root, region; source_pbf, force=false) -> (; spec, dir, built)

Build (or reuse) a region's scenic ingredients: load its graph, extract scenic features + busy
roads, build the diversity/quietness fields, sample them per edge, and store the artifact.
Requires the graph to already be built.
"""
function build_region_scenic(root::AbstractString, region::Region;
                             source_pbf::AbstractString, force::Bool = false,
                             workdir::AbstractString = mktempdir())
    gspec = graph_spec(region; source_pbf = source_pbf)
    status(root, gspec).valid || error("graph not built for $(region.name) — build it first")
    g = load_graph(root, gspec)
    sspec = scenic_spec(region; source_pbf = source_pbf, graph_hash = version_hash(gspec))

    r = ensure_artifact(root, sspec; force = force) do dir, _spec
        ing = ingest(region; source_pbf = source_pbf, workdir = workdir)
        nmap = Dict{Int64,OSMNode}(n.id => n for n in ing.nodes)
        busy = Tuple{Float64,Coord}[]
        for w in ing.ways
            p = busy_road_penalty(w.tags)
            p > 0 || continue
            for rf in w.refs
                nd = get(nmap, rf, nothing)
                nd === nothing || push!(busy, (p, Coord(nd.lat, nd.lon)))
            end
        end
        feat = scenic_features(region; source_pbf = source_pbf, workdir = workdir)
        divf = build_diversity_field(region.bbox, feat.nature)
        qf = build_quietness_field(region.bbox, busy, feat.cities)
        write_scenic_files(dir, build_scenic_ingredients(g, divf, qf))
    end
    return (spec = sspec, dir = r.dir, built = r.built)
end

"""
    load_region_scenic(root, region; source_pbf) -> ScenicIngredients

mmap-load a region's scenic ingredients. Errors if not built.
"""
function load_region_scenic(root::AbstractString, region::Region; source_pbf::AbstractString)
    gspec = graph_spec(region; source_pbf = source_pbf)
    sspec = scenic_spec(region; source_pbf = source_pbf, graph_hash = version_hash(gspec))
    st = status(root, sspec)
    st.valid || error("no scenic artifact for $(region.name) — build it first")
    return load_scenic_files(st.dir)
end
