# Per-edge scenic ingredients (Phase 7c).
#
# Sample the diversity and quietness fields along each graph edge → two Float32 values per edge.
# These are the "ingredients" the router bakes to order: stored SEPARATELY (diversity, quietness),
# aligned with the graph's edge slots, in their own artifact keyed to the graph version + scenic
# params. The graph never changes; preferences are applied at query time.

import Mmap
import JpegTurbo
using ColorTypes: Gray
using FixedPointNumbers: N0f8

"Version of the scenic field algorithm/params. Bump to invalidate scenic artifacts on change."
const SCENIC_PARAMS_VERSION = "fields-v9"   # v9: field rasters stored as lossy JPEG (was raw f32)

"""
JPEG quality for the persisted field rasters. They are preview-only (the heatmap overlay), so
lossy storage is fine: scores are ∈[0,1] and the preview strides, thresholds, then rounds to 3
digits — ~1-level quantization noise is invisible. q=80 shrinks the 25 m diversity raster ~54×
(≈379 MB → ≈7 MB per region). The per-edge routing ingredients stay raw Float32 (lossless).
"""
const FIELD_JPEG_QUALITY = 80

"""
Per-edge scenic ingredients, aligned 1:1 with a `RoadGraph`'s directed edge slots. THREE
independent values, never composited: nature `diversity`, `quiet`, and `terrain` (hilly-ness).
"""
struct ScenicIngredients
    diversity::Vector{Float32}
    quiet::Vector{Float32}
    terrain::Vector{Float32}
end

"""
    build_scenic_ingredients(g, div, qf, tf) -> ScenicIngredients

For each edge, average the diversity, quietness, and terrain fields over its polyline geometry.
"""
function build_scenic_ingredients(g::RoadGraph, div::DiversityField, qf::QuietnessField, tf::TerrainField)
    m = n_edges(g)
    diversity = Vector{Float32}(undef, m)
    quiet = Vector{Float32}(undef, m)
    terrain = Vector{Float32}(undef, m)
    for e in 1:m
        pts = edge_geometry(g, e)
        sd = sq = st = 0f0
        for c in pts
            sd += scenic_score(div, c)
            sq += scenic_score(qf, c)
            st += scenic_score(tf, c)
        end
        n = max(1, length(pts))
        diversity[e] = sd / n
        quiet[e] = sq / n
        terrain[e] = st / n
    end
    return ScenicIngredients(diversity, quiet, terrain)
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
    open(io -> write(io, ing.terrain), joinpath(dir, "terrain.f32"), "w")
    return Dict{String,Any}("n_edges" => length(ing.diversity),
                            "bytes" => sizeof(ing.diversity) + sizeof(ing.quiet) + sizeof(ing.terrain))
end

# Persist a field's score raster + its grid geometry (for the preview heatmap). Stored as a
# grayscale JPEG (q=`FIELD_JPEG_QUALITY`): scores ∈[0,1] map to the 8-bit grayscale range, and
# the nlat×nlon matrix orientation round-trips so the decoded image reuses the same column-major
# linear indexing as the old raw layout. Lossy by design — see `FIELD_JPEG_QUALITY`.
function _write_field(dir::AbstractString, fname::AbstractString, field::ScalarField)
    img = Gray{N0f8}.(clamp.(field.score, 0f0, 1f0))   # nlat rows × nlon cols, [0,1] → [0,255]
    JpegTurbo.jpeg_encode(joinpath(dir, fname), img; quality = FIELD_JPEG_QUALITY)
    return Dict{String,Any}("nlat" => field.nlat, "nlon" => field.nlon,
                            "min_lat" => field.min_lat, "min_lon" => field.min_lon,
                            "cell_lat" => field.cell_lat, "cell_lon" => field.cell_lon,
                            "cell_m" => field.cell_m)
end

"""
    load_scenic_field(root, region; source_pbf, layer) -> NamedTuple

Load a persisted scenic field raster (`layer = :diversity | :quiet | :terrain`) for the preview:
grid geometry + the (JPEG-decoded, column-major) score vector. Errors if the artifact is missing.
"""
function load_scenic_field(root::AbstractString, region::Region; source_pbf::AbstractString, layer::Symbol)
    gspec = graph_spec(region; source_pbf = source_pbf)
    sspec = scenic_spec(region; source_pbf = source_pbf, graph_hash = version_hash(gspec))
    st = status(root, sspec)
    st.valid || error("no scenic artifact for $(region.name) — build it first")
    meta = read_meta(joinpath(st.dir, "meta.json"))
    key = layer === :quiet ? :field_quiet : layer === :terrain ? :field_terrain : :field_diversity
    fname = layer === :quiet ? "field_quiet.jpg" : layer === :terrain ? "field_terrain.jpg" : "field_diversity.jpg"
    d = meta[key]
    # Decode the grayscale JPEG raster back to [0,1] floats. The nlat×nlon orientation round-trips,
    # so `vec` reproduces the original column-major linear layout the preview indexes by.
    img = JpegTurbo.jpeg_decode(Gray{N0f8}, joinpath(st.dir, fname))
    scores = vec(Float32.(reinterpret(N0f8, img)))
    return (nlat = Int(d.nlat), nlon = Int(d.nlon), min_lat = Float64(d.min_lat),
            min_lon = Float64(d.min_lon), cell_lat = Float64(d.cell_lat),
            cell_lon = Float64(d.cell_lon), scores = scores)
end

"mmap the scenic ingredient arrays back from `dir`."
function load_scenic_files(dir::AbstractString)
    mv(name) = (p = joinpath(dir, name); open(io -> Mmap.mmap(io, Vector{Float32}, filesize(p) ÷ sizeof(Float32)), p, "r"))
    return ScenicIngredients(mv("diversity.f32"), mv("quiet.f32"), mv("terrain.f32"))
end

"""
    build_region_scenic(root, region; source_pbf, force=false) -> (; spec, dir, built)

Build (or reuse) a region's scenic ingredients: load its graph, extract scenic features + busy
roads, build the diversity/quietness fields, sample them per edge, and store the artifact.
Requires the graph to already be built.
"""
function build_region_scenic(root::AbstractString, region::Region;
                             source_pbf::AbstractString, force::Bool = false,
                             workdir::AbstractString = mktempdir(),
                             report::Function = (_) -> nothing)
    gspec = graph_spec(region; source_pbf = source_pbf)
    status(root, gspec).valid || error("graph not built for $(region.name) — build it first")
    g = load_graph(root, gspec)
    sspec = scenic_spec(region; source_pbf = source_pbf, graph_hash = version_hash(gspec))
    a = area_km2(region.bbox)
    t0 = time()

    r = ensure_artifact(root, sspec; force = force) do dir, _spec
        report("extract scenic features (nature/cities/roads)")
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
        report("build nature & quietness fields")
        divf = build_nature_field(region.bbox, feat)
        qf = build_quietness_field(region.bbox, busy, feat.cities)
        # Use whatever elevation data is available: the precise GUGiK bare-earth DTM if it's ALREADY
        # cached (instant), otherwise fall back to SRTM IMMEDIATELY rather than blocking the build on
        # a multi-minute download. Prefetch the GUGiK DTM out-of-band with bin/fetch-poland-dtm.jl.
        # (Kicking off that download in the background on a cache miss is a planned enhancement.)
        tf = if dtm_cached(region.bbox)
            try
                report("elevation — using cached GUGiK DTM")
                dtm = load_dtm_grid(fetch_region_dtm(region.bbox; report = report))
                build_terrain_field(region.bbox; smooth = false,
                    elev = (lat, lon) -> (v = sample_dtm(dtm, lat, lon); isnan(v) ? elevation_at(lat, lon) : v))
            catch err
                @warn "cached GUGiK DTM unreadable; terrain from SRTM" exception = err
                build_terrain_field(region.bbox)
            end
        else
            report("elevation — GUGiK not cached, using SRTM (prefetch for precise terrain)")
            build_terrain_field(region.bbox)
        end
        report("sample per-edge scenic ingredients")
        dims = write_scenic_files(dir, build_scenic_ingredients(g, divf, qf, tf))
        dims["field_diversity"] = _write_field(dir, "field_diversity.jpg", divf)
        dims["field_quiet"] = _write_field(dir, "field_quiet.jpg", qf)
        dims["field_terrain"] = _write_field(dir, "field_terrain.jpg", tf)
        dims["area_km2"] = round(a, digits = 2)
        dims["build_seconds"] = round(time() - t0, digits = 2)
        dims
    end
    return (spec = sspec, dir = r.dir, built = r.built)
end

"""
    build_region_full(root, region; source_pbf, force=false) -> NamedTuple

Build everything for an area: the graph, then the scenic ingredients (+ field rasters). The
preview's "process area" action runs this. Returns both build results.
"""
function build_region_full(root::AbstractString, region::Region;
                           source_pbf::AbstractString, force::Bool = false,
                           report::Function = (_) -> nothing)
    g = build_region_graph(root, region; source_pbf = source_pbf, force = force,
                           report = s -> report("graph — $s"))
    s = build_region_scenic(root, region; source_pbf = source_pbf, force = force,
                            report = st -> report("scenic — $st"))
    return (graph = g, scenic = s, built = g.built || s.built)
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
