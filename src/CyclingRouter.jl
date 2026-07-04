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

# Tuning constants (documented knobs) — included first so every module can reference them.
include("constants.jl")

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

# Phase 7/10 — scenic layers (three independent values: nature diversity, quietness, hilly-ness).
#   scenic.jl       : extract nature areas + POIs + protected land + cities
#   elevation.jl    : SRTM HGT reader (for the terrain/relief field)
#   scenic_field.jl : rasterize → per-cell diversity / quietness / terrain scores
include("scenic.jl")
include("elevation.jl")
include("dtm.jl")
include("dtm_render.jl")    # mosaic cached DTM → elevation raster → coverage / hypsometric images
include("scenic_render.jl") # mosaic cached scenic fields → diversity / quietness / hilliness images
include("scenic_field.jl")
include("gpu_fields.jl")    # KernelAbstractions kernels (CPU + Metal-via-extension) — GPU spike

# Phase 3 — contracted base-cost CSR road graph.
#   graph.jl     : RoadGraph + build_graph + HighwayClass + smoke-test routing
include("graph.jl")

# Phase 6 — routing.
#   spatial.jl   : uniform-grid nearest-node index for snapping
#   profiles.jl  : riding-style profiles → query-time edge cost (forbid + penalize)
#   router.jl    : A* over the graph with a profile (the actual routing)
#   route_output.jl : materialize a path into geometry + breakdowns + GPX
include("spatial.jl")
include("profiles.jl")
include("router.jl")
include("route_output.jl")

# Phase 4 — serialization.
#   serialize.jl : flat binary graph files + mmap load-back, integrated with the store
include("serialize.jl")

# Phase 5 — task runtime.
#   runtime.jl   : state / estimate(time,cache) / data-on-disk + build orchestration
#   cli.jl       : synchronous command-line driver (bin/cycling-router.jl)
#   jobs.jl      : async job manager (queue + worker) for multiple/background tasks
#   server.jl    : Oxygen HTTP API over the runtime + job manager
include("runtime.jl")

# Phase 7c — per-edge scenic ingredients (needs the graph + store, defined above).
#   scenic_ingredients.jl : sample diversity/quietness per edge → separate scenic artifact
include("scenic_ingredients.jl")

include("cli.jl")
include("jobs.jl")
include("server.jl")

export Coord, BBox, Region, slug
export ArtifactSpec, ArtifactStatus, version_hash, artifact_dir,
       write_meta, read_meta, status, scan, ensure_artifact, default_store_root, SCHEMA_VERSION
export OSMNode, OSMWay, parse_opl, opl_decode
export SurfaceClass, PAVED, GRAVEL, SINGLETRACK, HIKE, UNKNOWN, surface_class, rideable
export ingest, region_to_opl, ROUTABLE_FILTER, ROUTABLE_FILTER_VERSION
export scenic_features, NatureFeatures, City, busy_road_penalty, region_to_geojson,
       SCENIC_FILTER, SCENIC_FILTER_VERSION
export NatureCategory, NAT_WATER_LINE, NAT_WATER_AREA, NAT_WETLAND, NAT_FOREST, NAT_MEADOW,
       NAT_SCRUB, NAT_ORCHARD, nature_category, is_water, is_park, is_national_park, is_landmark
export ScalarField, DiversityField, QuietnessField, TerrainField,
       build_nature_field, build_quietness_field, build_terrain_field, scenic_score, elevation_at
export gpu_backend, metal_available, gpu_distance_transform, gpu_presence_field
export fetch_region_dtm, dtm_cache_dir, dtm_cached, DTM_DEFAULT_RESOLUTION_M, DTM_SOURCES, DTMGrid,
       load_dtm_grid, sample_dtm, sanity_check_dtm
export POLAND_BBOX, CachedDTM, cached_dtm_tiles, cached_dtm_extent, raster_dims, mosaic_dtm,
       hypsometric_color, colorize_elevation, colorize_coverage, save_image, dtm_render_dir,
       COVERAGE_PRESENT, COVERAGE_MISSING, NODATA_COLOR, cached_dtm_sampler
export CachedField, cached_scenic_fields, mosaic_scenic, colorize_score, scenic_render_dir,
       SCENIC_LAYERS, VIRIDIS_ANCHORS, RDYLGN_ANCHORS, YLORRD_ANCHORS,
       mosaic_scenic_score, SCORE_WEIGHTS, colorize_scenic_score, GRAY_GREEN_ANCHORS,
       SCORE_DISPLAY_LO, SCORE_DISPLAY_HI, SCORE_DISPLAY_GAMMA
export ScenicIngredients, build_scenic_ingredients, scenic_spec, build_region_scenic,
       load_region_scenic, write_scenic_files, load_scenic_files, SCENIC_PARAMS_VERSION,
       build_region_full, load_scenic_field
export RoadGraph, build_graph, n_edges, nodecoord, edge_geometry, nearest_node, shortest_path_length
export HighwayClass, HW_PRIMARY, HW_SECONDARY, HW_TERTIARY, HW_UNCLASSIFIED, HW_RESIDENTIAL,
       HW_LIVING_STREET, HW_SERVICE, HW_TRACK, HW_PATH, HW_CYCLEWAY, HW_FOOTWAY, HW_PEDESTRIAN,
       HW_BRIDLEWAY, HW_STEPS, HW_OTHER, highway_class, edge_directions
export haversine, quantize, dequantize, QUANT_SCALE
export GridIndex, build_grid_index, snap
export Profile, edge_cost, profile, PROFILES,
       PROFILE_ROAD, PROFILE_GRAVEL, PROFILE_MTB, PROFILE_HIKE, PROFILE_TREKKING
export PathResult, astar, find_path
export Route, route_geometry, materialize_route, find_route, to_gpx, write_gpx
export RouteOption, suggest_routes, RouteRequest, run_route_job, route_option_detail,
       elevation_profile, route_segments
export save_graph, load_graph, write_graph_files, load_graph_files, GRAPH_FORMAT_VERSION
export area_km2, graph_spec, region_state, estimate_build, estimate_full, data_on_disk,
       build_region_graph, format_bytes, format_duration, cli_main,
       canonical_region, find_covering_region, resolve_region
export JobManager, Job, JobStatus, JOB_QUEUED, JOB_RUNNING, JOB_DONE, JOB_FAILED,
       submit!, start!, job_status, all_jobs, await_idle, job_dict
export route, serve_api, stop_api, register_routes!, preview_manager, PREVIEW_HTML

end # module CyclingRouter
