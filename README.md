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

## Usage (CLI)

Everything runs from the command line — either directly through the CLI driver
(`bin/cycling-router.jl`) or through the `make` targets that wrap the bulk/batch
scripts. Julia is always invoked via `mise` (`mise exec -- julia --project=. …`);
the `make` targets already do this for you.

The data pipeline has three stages, run in order:

```
1. elevation (DTM)  →  2. graph + scenic cache  →  3. routing / renders
```

### 0. First-time setup

```bash
make instantiate        # resolve + install dependencies
export LLM_OSM=/path/to/dir     # dir holding poland-latest.osm.pbf
export LLM_INPUT=/path/to/input # DTM cache lives under $LLM_INPUT/geo/dtm
export LLM_OUTPUT=/path/to/out  # artifact store under $LLM_OUTPUT/cycling/router
```

### 1. Elevation — fetch the bare-earth DTM

The **hilliness** ingredient wants Poland's GUGiK LiDAR bare-earth DTM (far better
than SRTM, which includes buildings/canopy). It's fetched once into a per-chunk
cache and reused. Everything here is **resume-safe** — re-run any time, cached
chunks are skipped instantly, `Ctrl-C` is fine.

```bash
# One voivodeship (16 codes — see `make help`), 5 m only:
make fetch-dtm-wm                 # e.g. warmińsko-mazurskie

# A custom box, 5 m preferred with 1 m fallback (default), or 5 m only:
make fetch-dtm BBOX="49.0,19.0,50.5,21.5"
make fetch-dtm BBOX="49.0,19.0,50.5,21.5" SOURCES=gugik5m

# THE WHOLE COUNTRY, 5 m only (reliable static sheets, ~25× smaller than 1 m):
make fetch-dtm-country

# Then FILL the remaining gaps at 1 m (areas 5 m couldn't cover). This prints,
# UP FRONT, how many chunks are still missing and how much 1 m data that will
# download — before transferring anything:
make fetch-dtm-country-1m
```

`fetch-dtm-country-1m` is the deliberate second pass: 5 m covers almost everything
cheaply, and only the leftover gaps pay the (much larger) 1 m WCS cost. Because
the run reports the missing-chunk count and estimated transfer first, you decide
whether to let it proceed. Both country targets accept `SCENIC`-style overrides via
env (`DTM_RES_M`, `DTM_BBOX`, …) — see `bin/fetch-poland-dtm.jl`.

### 2. Build the graph + scenic cache

A **region** is one build unit (`<name> <minlat> <minlon> <maxlat> <maxlon>`). The
graph is the routable road network; the scenic artifact holds all **three**
ingredients at once — nature **diversity**, **quietness**, and **hilliness**.

```bash
CR="mise exec -- julia --project=. bin/cycling-router.jl"

$CR estimate "Poznań" 52.30 16.78 52.50 17.10   # preview time + disk cost
$CR build    "Poznań" 52.30 16.78 52.50 17.10   # build (or reuse) the graph
$CR scenic   "Poznań" 52.30 16.78 52.50 17.10   # build scenic ingredients (needs the graph)
$CR state    "Poznań" 52.30 16.78 52.50 17.10   # is it built / valid / how big
$CR data                                         # inventory the whole store
```

To warm the scenic cache for the **whole country** in one resume-safe batch — it
tiles Poland, builds the graph + scenic for each tile, and skips tiles already
done:

```bash
make check-scenic-country     # DRY RUN: report coverage + rough time, build nothing
make build-scenic-country     # check & fill every missing tile
```

Hilliness uses the GUGiK DTM wherever chunks are cached (else SRTM), so run the
DTM fetch (step 1) **first** for precise relief. Tile size is `SCENIC_TILE_DEG`
(default `0.5°`); a sub-area can be filled with `SCENIC_BBOX`.

### 3. Route A→B

```bash
$CR route "Poznań" 52.30 16.78 52.50 17.10 gravel 52.35 16.85 52.45 17.02 \
    --out ride.gpx -a 0.6 -H 0.4
```

- profile: `road` · `gravel` · `mtb` · `hike` · `trekking`
- `-a/--adventurousness 0..1` — how far to detour for scenery (needs the scenic cache)
- `-H/--hilliness -1..1` — `−1` seek flat … `+1` seek hills (needs the scenic cache)

Output is a GPX file plus a per-surface breakdown and diversity/quietness scores.

### 4. Render maps of the cached data (4K)

Turn the cache into images. Anywhere no data has been built shows a dark
"no data" background, so each render doubles as a coverage view.

```bash
make render-dtm                 # DTM coverage map + hypsometric height map
make render-scenic              # diversity, quietness, hilliness + overall score
make render-scenic-score        # just the combined MTB/hike/photo score

# Sub-area / resolution overrides:
make render-scenic-diversity SCENIC_BBOX="49.0,19.0,50.5,21.5" SCENIC_WIDTH=2000
```

The **overall score** (`render-scenic-score`) blends the three ingredients for an
MTB / hike / photography persona — nature diversity + quietness + hilliness, where
**more hills scores higher** (climbs to ride, viewpoints to shoot). The blend
weights default to `SCORE_WEIGHTS` and can be overridden with `SCENIC_W_DIV`,
`SCENIC_W_QUIET`, `SCENIC_W_HILL`. It's tone-mapped gray→green (calibrated to the
all-Poland score distribution) so only genuinely high scores bloom while ordinary
ground stays a recessive muted green and urban cores read as sad dark-gray. Tune
the look with `SCENIC_SCORE_LO` / `SCENIC_SCORE_HI` (the display window) and
`SCENIC_SCORE_GAMMA` (>1 darkens the mid-band). Images land under
`$LLM_OUTPUT/scenic/renders/` (and `.../dtm/renders/` for the DTM maps).

### Resolution — where to change it

Resolution is set at each stage independently:

| Stage | Knob | Default | Effect |
| --- | --- | --- | --- |
| DTM download | `DTM_RES_M` | `10` (m) | Output grid spacing of the cached DTM. Lower = finer relief, larger cache. |
| DTM chunking | `DTM_CHUNK_DEG` | `0.10` (°) | Fetch chunk size for the bulk prefetch (resume granularity). |
| Scenic build tile | `SCENIC_TILE_DEG` | `0.5` (°) | `build-scenic-country` tile size. Smaller = lighter per-tile RAM, more tiles. |
| Scenic field cells | `NATURE_FIELD_CELL_M` (25 m), `QUIET_FIELD_CELL_M` (250 m), `TERRAIN_FIELD_CELL_M` (300 m) | — | The scenic raster precision. Compile-time constants in `src/constants.jl` (bump `SCENIC_PARAMS_VERSION` to rebuild). |
| Render output | `SCENIC_WIDTH` / `DTM_WIDTH` | `3840` (px, 4K) | Image width; height follows geographic aspect. |

```bash
# Finer DTM (5 m grid) for a box, then rebuild that area's scenic to pick it up:
make fetch-dtm BBOX="49.5,19.5,49.9,20.1" DTM_RES_M=5 SOURCES=gugik5m
SCENIC_BBOX="49.5,19.5,49.9,20.1" SCENIC_TILE_DEG=0.2 make build-scenic-country

# Smaller/bigger renders:
make render-scenic SCENIC_WIDTH=1920         # HD
make render-scenic-score SCENIC_WIDTH=7680   # 8K
```

Run `make help` for the full target list.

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
