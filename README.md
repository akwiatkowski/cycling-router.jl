# CyclingRouter.jl

Scenic cycling route generator — given two points, produce a *nice* route (nature,
quiet roads, viewpoints) for a chosen bike type (road / gravel / MTB / hike), over
large areas (corridors up to ~240 km, ultimately all of Poland).

This is the Julia rewrite of an earlier Go generator. The goal is to keep routes
high-quality and tunable **without** the on-disk blow-up of the old design (which
baked scenic bias into per-route weighted graphs — 3.1 GB for just 6 corridors).

**Status:** early, backend-focused. Scaffolding stage — the design below is the
target, not yet fully implemented. No frontend yet.

## Design

Three layers, kept separate so preferences stay cheap to change:

1. **Road graph — one compact, non-tiled structure.** Built once for a region
   (eventually all of Poland), contracted (degree-2 shape points collapsed,
   geometry stored as polylines on edges), quantized coordinates. Holds only
   **base cost** (distance, highway class) — profile- and preference-independent.
2. **Scenic field — tiled rasters.** A grid scoring nature proximity (forest /
   water / park distance-decay), viewpoints/peaks, POI density, busy-road penalty,
   terrain interest. Computed offline (GPU-friendly raster math).
3. **Per-edge ingredient vector.** Sampling the rasters along each edge once gives
   `[surface_class, nature, quiet, viewpoint, traffic_penalty]` — a few floats per
   edge, **preference-independent**.

Route cost is assembled **at query time**:

```
edge_weight = base_cost(edge) × f( ingredients(edge) · preference_weights )
```

So scenic preferences **and bike type are request parameters, not cache keys** —
changing them never rebuilds the graph. Store ingredients, bake to order. Routing
is bidirectional A\* over the contracted graph with on-the-fly weighting (CRP is a
later upgrade path if query latency under load ever matters).

## Surfaces

- **CLI tool** — generate a single route from A→B with a profile + preferences
  (this is how the blog will call it, occasionally).
- **HTTP server** — long-lived process holding the graph in memory, serving route
  requests. Low concurrency expected.

## Dependencies

Geographic extraction (clipping OSM, building feature layers, elevation) is handled
by **[GeoExtractor.jl](https://github.com/akwiatkowski/geo-extractor.jl)**, consumed
as a Git dependency (it is not in the General registry):

```julia
using Pkg
Pkg.add(url = "https://github.com/akwiatkowski/geo-extractor.jl")
```

For development against a moving GeoExtractor, track a branch:

```julia
Pkg.add(url = "https://github.com/akwiatkowski/geo-extractor.jl", rev = "main")
```

`Pkg.update()` then pulls the latest GeoExtractor commit. (CyclingRouter loads
GeoExtractor over GitHub, not via a local path, so checkouts of this repo build
without needing the extractor cloned alongside.)

## Requirements

- Julia ≥ 1.10 (managed via `mise`; run as `mise exec -- julia …`).
- [`osmium-tool`](https://osmcode.org/osmium-tool/) on `PATH` (used by GeoExtractor).
- `LLM_OSM` env var pointing at the dir holding `poland-latest.osm.pbf`.
- SRTM1 HGT tiles under `~/projects/llm/input/srtm/` for elevation.

## Develop

```bash
mise exec -- julia --project=. -e 'using Pkg; Pkg.instantiate()'
mise exec -- julia --project=. -e 'using Pkg; Pkg.test()'
```

## License

AGPL-3.0-or-later. CyclingRouter ships an HTTP route server, so network-use copyleft
applies: anyone hosting a modified version as a service must offer its source to remote
users.

[GeoExtractor.jl](https://github.com/akwiatkowski/geo-extractor.jl), the geographic-extraction
library, is LGPL-3.0-or-later — kept weak-copyleft so other tools can reuse it freely.
LGPLv3 relinks cleanly under AGPLv3, so there is no license conflict.
