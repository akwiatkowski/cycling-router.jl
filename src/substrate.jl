# Substrate classification — intrinsic, profile-independent properties derived from OSM tags.
#
# Two questions, both answered from the raw tag dict:
#   1. `rideable(tags)`      — can a bicycle legally/physically use this way at all?
#   2. `surface_class(tags)` — what kind of ground is it (paved / gravel / singletrack / hike)?
#
# This is the "substrate" half of the per-edge ingredient vector (see README). It is combined
# with the requested *bike type* at query time — e.g. a road bike pays a large penalty on
# SINGLETRACK, a gravel bike a small one. Here we only decide the intrinsic class; the
# bike-type weighting lives in the (later) routing layer.
#
# Sources: OSM Wiki — Key:highway, Key:surface, Key:tracktype, Key:bicycle, Key:access
# (https://wiki.openstreetmap.org/wiki/Key:surface etc.). Mappings are a defensible first cut
# for Polish data and will be refined when the weighting layer lands.

"""
Ground type of a way, independent of bike type or rider preference.

- `PAVED`       — asphalt/concrete/paving; fast on any bike.
- `GRAVEL`      — compacted/gravel/unpaved tracks; comfortable on gravel/MTB, slow on road.
- `SINGLETRACK` — narrow paths/bridleways; MTB terrain.
- `HIKE`        — steps, very rough tracks (grade4/5), sand/mud/rock; often push-only.
- `UNKNOWN`     — highway present but neither surface nor class could be inferred.
"""
@enum SurfaceClass PAVED GRAVEL SINGLETRACK HIKE UNKNOWN

# --- surface tag value sets (OSM Key:surface) ----------------------------------------------
const PAVED_SURFACES = Set([
    "asphalt", "paved", "concrete", "concrete:plates", "concrete:lanes",
    "paving_stones", "sett", "cobblestone", "chipseal", "metal", "wood", "bricks", "brick",
])
const GRAVEL_SURFACES = Set([
    "gravel", "fine_gravel", "compacted", "pebblestone", "unpaved",
    "ground", "dirt", "earth", "grass_paver", "grass", "wood_chips",
])
const ROUGH_SURFACES = Set(["sand", "mud", "rock", "stepping_stones", "snow", "ice"])

# --- highway classes assumed paved in Poland when no surface tag is present ----------------
const PAVED_HIGHWAYS = Set([
    "primary", "primary_link", "secondary", "secondary_link", "tertiary", "tertiary_link",
    "unclassified", "residential", "living_street", "service", "road", "pedestrian",
])

# Highway values a bicycle must never be routed onto (motorways/trunk + non-roads).
const NON_CYCLABLE_HIGHWAYS = Set([
    "motorway", "motorway_link", "trunk", "trunk_link",
    "construction", "proposed", "raceway", "bus_guideway", "escape", "corridor",
])

"""
    rideable(tags) -> Bool

Whether a bicycle may use the way. Excludes motorways/trunks and non-road highway values,
explicit `bicycle=no`, and `access=private|no` (unless bicycle access is explicitly granted).
Coarse on purpose — the osmium filter keeps every `highway`, and this is where cycling rules
are actually applied. Refined access handling can come later.
"""
function rideable(tags::AbstractDict)::Bool
    hw = lowercase(get(tags, "highway", ""))
    isempty(hw) && return false
    hw in NON_CYCLABLE_HIGHWAYS && return false

    bike = lowercase(get(tags, "bicycle", ""))
    bike == "no" && return false

    acc = lowercase(get(tags, "access", ""))
    if acc in ("private", "no") && !(bike in ("yes", "designated", "permissive", "official"))
        return false
    end
    return true
end

"""
    surface_class(tags) -> SurfaceClass

Classify the ground type. Precedence: an explicit `surface` value wins; otherwise infer from
`highway` (+ `tracktype` for tracks). An unrecognized `surface` value falls through to the
highway inference rather than guessing.
"""
function surface_class(tags::AbstractDict)::SurfaceClass
    surf = lowercase(get(tags, "surface", ""))
    if !isempty(surf)
        surf in PAVED_SURFACES && return PAVED
        surf in GRAVEL_SURFACES && return GRAVEL
        surf in ROUGH_SURFACES && return HIKE
        # unknown surface value → fall through to highway-based inference
    end

    hw = lowercase(get(tags, "highway", ""))

    if hw == "track"
        # tracktype grades coarseness: grade1 (solid/compacted) … grade5 (barely distinguishable).
        tt = lowercase(get(tags, "tracktype", ""))
        tt in ("grade1", "grade2", "grade3") && return GRAVEL
        tt in ("grade4", "grade5") && return HIKE
        return GRAVEL                              # untyped track → assume gravel-rideable
    end

    hw == "steps" && return HIKE
    hw in ("path", "bridleway") && return SINGLETRACK
    hw == "footway" && return SINGLETRACK          # paved footways are caught by the surface branch above
    hw == "cycleway" && return PAVED               # cycleways are paved unless tagged otherwise
    hw in PAVED_HIGHWAYS && return PAVED

    return UNKNOWN
end
