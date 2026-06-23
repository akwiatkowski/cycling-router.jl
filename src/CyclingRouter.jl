"""
    CyclingRouter

Scenic cycling route generator for Poland — an **artifact-build tool** plus (later) a
router. Given two points it will produce a *nice* route (nature, quiet roads, viewpoints)
for a chosen bike type, over large areas (corridors up to ~240 km, ultimately all of Poland).

Julia rewrite of an earlier Go generator. The design is a three-layer split — a compact
base-cost road graph, a tiled scenic field, and a per-edge ingredient vector — with scenic
preferences and bike type as *query parameters, never cache keys*. See `README.md`.

v1 scope (current): the build tool that turns OSM into versioned, mmap-friendly graph
artifacts under `\$LLM_OUTPUT`. Routing always runs from those artifacts (ground-up, every
run), so artifacts must be self-sufficient and cheap to load. The router lands next.

License: AGPL-3.0-or-later.
"""
module CyclingRouter

# Phase 1 — the spine.
#   geo.jl       : Coord / BBox / Region geographic primitives
#   artifacts.jl : versioned, content-addressed artifact store + state surface
include("geo.jl")
include("artifacts.jl")

# Phase 2 — ingest.
#   osm.jl       : OSM data model + OPL parser
#   substrate.jl : rideability + surface classification from raw tags
#   ingest.jl    : osmium pipeline (clip → filter → OPL → parse)
include("osm.jl")
include("substrate.jl")
include("ingest.jl")

export Coord, BBox, Region, slug
export ArtifactSpec, ArtifactStatus, version_hash, artifact_dir,
       write_meta, read_meta, status, scan, default_store_root, SCHEMA_VERSION
export OSMNode, OSMWay, parse_opl, opl_decode
export SurfaceClass, PAVED, GRAVEL, SINGLETRACK, HIKE, UNKNOWN, surface_class, rideable
export ingest, region_to_opl, ROUTABLE_FILTER, ROUTABLE_FILTER_VERSION

end # module CyclingRouter
