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

# ── Diversity scoring ──────────────────────────────────────────────────────────────────────
# Diversity = a weighted blend of how CLOSE several DISTINCT nature categories are. Per category
# the contribution is `weight × exp(−distance/decay)`, so a category only counts when genuinely
# nearby — a single distant patch barely registers. This is what stops the score saturating to ~1
# everywhere (the old hard "any feature within 800 m" flag did, because green Poland always has
# several categories within 800 m). A cell scores high only where a real mosaic sits close.

"""
Proximity decay, meters, for a nature category's contribution: `exp(−dist/decay)` ≈ 1 at the
feature, ~0.37 at one decay, ~0.14 at two. Smaller → only a very local mosaic scores (sharper,
less saturated); larger → broader mosaics count (more saturated).
"""
const DIVERSITY_DECAY_M = 150.0

"Extra weight added (× nearest-water proximity) when water is close — water is the standout feature."
const WATER_BONUS = 1.0

"""
Richness normaliser: `(Σ weighted proximities + water bonus) / scale`, clamped to [0,1]. Tuned so
a genuine multi-category mosaic approaches 1 while ordinary single-category areas stay low. Raise
if the field still reads too high; lower if good areas never reach the top of the ramp.
"""
const DIVERSITY_SCALE = 5.0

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
"Seed graph artifact size per km² (used until real builds calibrate it)."
const SEED_BYTES_PER_KM2 = 15.2e6 / 486
"Seed scenic artifact size per km²."
const SEED_SCENIC_BYTES_PER_KM2 = 3.8e6 / 486
