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
NATURE / diversity field cell size, in meters — kept **precise** (50 m). A scenic *mosaic*
(forest beside water beside meadow) changes over short distances, and the per-edge diversity
ingredient is sampled from this field, so it needs fine cells. Halving the cell quadruples the
cell count (build time + memory); coarser cells blur category boundaries and weaken the routing
signal.
"""
const NATURE_FIELD_CELL_M = 50.0

"""
QUIETNESS field cell size, in meters — deliberately **coarser** than nature (100 m). Quietness
varies *slowly* in space: distance to a national road or a city changes over hundreds of meters,
not tens, so it does not need nature's precision. The coarser grid is also much cheaper — the
busy-road splat cost scales with `(1/cell)²`. Only go finer if quiet/loud edges look mislabelled.
"""
const QUIET_FIELD_CELL_M = 100.0

# ── Scenic field DISPLAY (preview heatmap) ─────────────────────────────────────────────────

"""
Downsampling stride for the heatmap GeoJSON. The displayed cell = `stride × field cell`
(e.g. `3 × 50 m = 150 m` for nature, `3 × 100 m = 300 m` for quietness). Larger → fewer polygons
(faster map) but a blockier heatmap; 1 shows the field at full resolution.
"""
const FIELD_DISPLAY_STRIDE = 3

"Heatmap cells scoring below this are omitted from the GeoJSON, keeping near-zero areas clear."
const FIELD_DISPLAY_MIN_SCORE = 0.05

# ── Diversity scoring (ported from the Go `cellRichness`) ──────────────────────────────────

"""
Radius, meters, within which distinct nature categories count toward a cell's diversity.
Larger → a cell scores for variety found farther away (broad mosaics); smaller → only a very
local mix counts.
"""
const DIVERSITY_RADIUS_M = 800.0

"""
Richness normaliser: the cell's summed category weight is divided by this and clamped to [0,1].
Larger → the field reads lower (more distinct categories needed to saturate toward 1).
"""
const DIVERSITY_SCALE = 8.0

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
