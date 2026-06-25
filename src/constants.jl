# Tuning constants — the knobs, in one place, each documented with what it does and the effect
# of changing it. (Enum-keyed maps that depend on a type — NATURE_CATEGORY_WEIGHT,
# HIGHWAY_CLASS_MAP, the surface/highway sets — live next to their enum definitions.)

# ── Geometry & coordinate quantization ─────────────────────────────────────────────────────

"Mean Earth radius (IUGG), in meters. Used for haversine edge lengths."
const EARTH_RADIUS_M = 6_371_008.8

"Approximate km per degree of latitude (and of longitude at the equator). Used for areas."
const KM_PER_DEGREE = 111.32

"""
Fixed-point scale for stored node/edge coordinates. `1e-6°` ≈ **11 cm** — far finer than
cycling needs, and half the bytes of `Float64`. Edge *lengths* are computed from the original
`Float64` coordinates BEFORE quantizing, so this only affects stored geometry precision, never
distances. Increase (e.g. 1e7) for ~1 cm; decrease for coarser/smaller artifacts.
"""
const QUANT_SCALE = 1_000_000

# ── Scenic field resolution — TILE PRECISION ───────────────────────────────────────────────

"""
NATURE / diversity field cell size, in meters — **precise** (25 m). A scenic *mosaic*
(forest beside water beside meadow) changes over short distances, and the per-edge diversity
ingredient is sampled from this field. Cost scales with `(1/cell)²`, so 25 m suits framing a
city/region in the preview; framing a very large area becomes heavy (the cost estimate reflects
time but not this blow-up).
"""
const NATURE_FIELD_CELL_M = 25.0

"""
QUIETNESS field cell size, in meters — deliberately **coarse** (250 m, 10× nature's cell).
Quietness varies *slowly* in space: distance to a national road or a city changes over hundreds
of meters, not tens, so it needs none of nature's precision. The coarse grid is also far cheaper
— the busy-road splat cost scales with `(1/cell)²`. Go finer only if quiet/loud edges look wrong.
"""
const QUIET_FIELD_CELL_M = 250.0

# ── Scenic field DISPLAY (preview heatmap) ─────────────────────────────────────────────────

"""
Target displayed heatmap cell size, meters. The GeoJSON downsamples each field to roughly this
(stride = round(display / field cell)), so the map stays legible and light regardless of the
underlying field precision (nature 25 m and quietness 250 m both render at ~150 m cells). Larger
→ fewer polygons / blockier; smaller → finer / heavier.
"""
const FIELD_DISPLAY_CELL_M = 150.0

"Heatmap cells scoring below this are omitted from the GeoJSON, keeping near-zero areas clear."
const FIELD_DISPLAY_MIN_SCORE = 0.05

# ── Nature score: mosaic + landmark / park bonuses ─────────────────────────────────────────
# The nature ("diversity") score = how many DISTINCT land/water types are on/near a spot (a
# mosaic), plus bonuses for landmarks and protected land. Each type's presence decays with
# distance (on-spot = 1); `n = Σ presences`; the mosaic score is interpolated from anchors tuned
# so "a few types very close" reaches a full score; bonuses add on top, clamped to 1.

"""
Distance decay, meters, of a land/water type's presence: `exp(−dist/decay)` ≈ 1 on-spot, ~0.5 at
~310 m, ~0.37 at one decay (450 m), faint past ~900 m. Larger → "near nature" counts from farther
(more generous); smaller → only on-spot mosaics score.
"""
const NATURE_DECAY_M = 450.0

"Distance decay, meters, of a viewpoint/peak bonus — reaches a bit farther than land types, since a viewpoint is enjoyable from some distance."
const LANDMARK_DECAY_M = 550.0

"""
Mosaic score anchors `(n_distinct_close_types, score)`, linearly interpolated. `n` is the sum of
per-type proximities (so partial closeness gives in-between `n`). Tuned: 1 type → 0.22, 2 → 0.43,
3 → 0.80, 5 → 1.0 — a few types very close ≈ full. Bonuses add on top.
"""
const MOSAIC_SCORE_ANCHORS = [(0.0, 0.0), (1.0, 0.22), (2.0, 0.43), (3.0, 0.80), (5.0, 1.0)]

"Additive nature bonus for a viewpoint or peak on/near the spot (× its distance-decayed presence)."
const VIEWPOINT_PEAK_BONUS = 0.31
"Additive nature bonus for a park (`leisure=park`/`garden`)."
const PARK_BONUS = 0.15
"Additive nature bonus for protected land (`national_park` / `nature_reserve` / `protected_area`)."
const NATIONAL_PARK_BONUS = 0.18

# ── Terrain (relief) field ─────────────────────────────────────────────────────────────────
# A third scenic layer: how HILLY the ground is (varied terrain is interesting). It's relative
# height change — local slope from SRTM — NOT absolute elevation. Hillier → higher, capped.

"""
Terrain field cell size, meters. Local slope is the central difference over 2 cells, i.e. over a
~`2×cell` baseline. Kept LARGE (300 m → ~600 m baseline) on purpose: SRTM is a *surface* model
(it includes buildings and tree canopy), so a short baseline reads city blocks and forest edges
as spurious "ruggedness". A ~600 m baseline averages those out and leaves true landform relief.
"""
const TERRAIN_FIELD_CELL_M = 300.0

"""
Slope (rise/run) at which the terrain score saturates to 1.0. `0.10` = a 10% local slope ⇒ full
score; flatter ⇒ proportionally lower; steeper is still 1.0 (capped). Lower = flatter ground
already reads as 'hilly'; higher = only steep ground scores.
"""
const TERRAIN_SLOPE_CAP = 0.10

"""
Strength of the `hilliness` routing knob. Terrain is NOT in the scenic "adventurousness" blend
(that's diversity + quietness only); instead hilliness is its own riding preference, a query param
in `[−1, +1]`: `+1` seeks hilly ground (penalizes flat edges), `−1` seeks flat (penalizes hilly),
`0` is neutral. Per-edge multiplier is `1 + HILLINESS_STRENGTH·|hilliness|·undesirability`, where
undesirability is `1 − terrain` when seeking hills and `terrain` when avoiding them (terrain ∈
[0,1] is the per-edge relief ingredient). Higher → the knob bends routes more sharply toward the
preferred relief. Stays ≥ 1 so the A* haversine heuristic remains admissible.
"""
const HILLINESS_STRENGTH = 1.5

# ── Route suggestions (the detour set) ───────────────────────────────────────────────────────
# Instead of one opaque "adventurousness" number, a query returns a SET of routes: a Fast baseline
# (shortest under the profile) plus scenic alternatives that spend extra kilometres chasing
# diversity/quietness. The user picks how far to detour. Candidates come from a scenic-strength
# sweep, then each named bucket is filled by the candidate whose ACTUAL detour is closest to its
# target (approximate budgets — labels describe, they don't hard-guarantee).

"""
Named detour buckets `(label, target_detour_fraction)` over the fast route's length. The swept
candidate with detour closest to each target fills that bucket (deduped). E.g. `0.20` ≈ +20% km.
Tune the targets to taste; add/remove buckets to change how many options appear.
"""
const ROUTE_SET_TARGETS = [("Balanced", 0.20), ("Scenic", 0.50), ("Grand Tour", 1.10)]

"""
Scenic-penalty strengths swept to generate route candidates (higher → more willing to detour
through scenic/quiet areas). Spread wide enough to reach Grand-Tour detours on most geographies;
results are bucketed by their measured detour and de-duplicated, so extra strengths are harmless.
"""
const ROUTE_SET_STRENGTHS = [0.3, 0.6, 1.0, 1.6, 2.4, 3.5, 5.0]

"""
Default hilliness preference for new queries, on the UI's 0–100 scale (50 = flat-neutral). 65 =
a gentle lean toward some hills, per the product default. Mapped to the internal `[−1,+1]` knob as
`(value − 50)/50` (so 65 → +0.30). See `HILLINESS_STRENGTH`.
"""
const HILLINESS_DEFAULT_0_100 = 65.0

# ── Quietness scoring ──────────────────────────────────────────────────────────────────────

"""
Distance decay, meters, of a busy road's noise (the nearest/strongest road dominates, not the
sum). Higher → traffic 'reaches' farther and routes avoid wider corridors; lower → only the
roadside itself is penalized.
"""
const QUIET_BUSY_DECAY_M = 700.0

"Radius, meters, a city's quietness penalty extends (≈ the Go app's 40 km). Beyond it, no penalty."
const QUIET_CITY_RADIUS_M = 40_000.0

"Weight of the busy-road term in the noise sum (`quietness = clamp(1 − noise, 0, 1)`)."
const QUIET_BUSY_WEIGHT = 1.0

"""
Weight of the city term in the noise sum — lower than roads, since being near a town hurts
quietness less than hugging a `droga krajowa`/national road.
"""
const QUIET_CITY_WEIGHT = 0.3

# ── Viewport → reusable build region (snap + containment) ────────────────────────────────────
# The map viewport is never byte-identical across reloads/pan/zoom, so keying artifacts to the raw
# bounds means they're never reused. We instead snap the viewport to a stable grid (+pad) so the
# same area maps to one cached region, and reuse ANY existing artifact that already CONTAINS it.

"""
Grid (degrees) the viewport is snapped to before building, so reloads/pans of the same area resolve
to one stable region (and thus one cached artifact). 0.05° ≈ 5.5 km. Larger = coarser reuse units.
"""
const VIEW_SNAP_DEG = 0.05

"""
Extra margin (degrees) added around the snapped viewport when building. Gives the router room to
leave the visible box (a scenic route may briefly detour off-screen) and widens cache reuse. ~5 km.
"""
const VIEW_PAD_DEG = 0.05

# ── Build cost model (time/disk estimates) ─────────────────────────────────────────────────

# Build TIME is FIXED-cost dominated: osmium scans the whole Poland PBF on every clip regardless
# of bbox, so time ≈ fixed + small·area. Disk grows with area. Measured on the Poznań box.
"Fixed seconds for a graph build (osmium clip + parse, ~bbox-independent)."
const GRAPH_FIXED_S = 9.0
"Per-km² seconds added to a graph build."
const GRAPH_RATE_S_PER_KM2 = 0.004
"Fixed seconds for a scenic build (its own osmium pass + feature extraction)."
const SCENIC_FIXED_S = 17.0
"Per-km² seconds added to a scenic build."
const SCENIC_RATE_S_PER_KM2 = 0.015

# ── DTM sanity check (cross-validate GUGiK against SRTM) ─────────────────────────────────────
# After fetching, a chunk can still be CORRUPT (a valid-looking but wrong/zero TIFF, or mostly
# void from skipped tiles). SRTM is an independent baseline: GUGiK is bare-earth so it's normally
# a bit LOWER than SRTM (a surface model with canopy/buildings), but it should never diverge wildly.

"""
Max mean |GUGiK − SRTM| (meters) for a chunk to pass the SRTM cross-check (prefetch only). Kept
GENEROUS — GUGiK is bare-earth, SRTM a surface model, so over a city the difference is the building
height (tens of metres) and that's NORMAL, not corruption. 75 m tolerates dense urban offsets while
still catching gross garbage. The robust corruption catch is the relief guard below, not this.
"""
const DTM_SANITY_MAX_DIFF_M = 75.0

"Max fraction of a chunk that may be void (no-data) before it's flagged as bad."
const DTM_SANITY_MAX_VOID_FRAC = 0.4

"""
Minimum elevation RANGE (max−min, meters) a fetched DTM must show, else it's degenerate/corrupt.
The classic failure is an all-zero raster (the broken server scaler) — its range is 0. Even the
flattest Polish terrain varies by more than this over a fetched region, so 1 m cleanly catches
constant/zero garbage WITHOUT needing SRTM (so it never false-positives on cities). Save is refused
below this.
"""
const DTM_MIN_RELIEF_M = 1.0

"Seed graph artifact size per km² (used until real builds calibrate it)."
const SEED_BYTES_PER_KM2 = 15.2e6 / 486
"Seed scenic artifact size per km²."
const SEED_SCENIC_BYTES_PER_KM2 = 3.8e6 / 486
