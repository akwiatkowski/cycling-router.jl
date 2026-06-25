# Riding-style profiles — the query-time half of "store ingredients, bake to order".
#
# The graph stores neutral ingredients (length + HighwayClass + SurfaceClass). A Profile turns
# them into an edge cost: `cost = length_m × hw_mult × surf_mult`. A multiplier of `Inf` means
# FORBIDDEN (the edge is skipped) — a hard constraint, distinct from a soft penalty. This is how
# "road bike: dirt unacceptable" (forbid) differs from "cycling: avoid main roads" (penalize).
#
# INVARIANT: every multiplier is ≥ 1.0 (neutral = 1.0, worse = larger, forbidden = Inf). Never
# below 1.0 — that keeps the straight-line distance an admissible A* heuristic (cost ≥ length).

"""
A bike/riding-style profile. `hw`/`surf` map a class to a cost multiplier (`Inf` = forbidden);
classes absent from the dict use `hw_default` / `surf_default`. All multipliers must be ≥ 1.0.
"""
struct Profile
    name::String
    hw::Dict{HighwayClass,Float64}
    surf::Dict{SurfaceClass,Float64}
    hw_default::Float64
    surf_default::Float64
end

"""
    edge_cost(p, length_m, hwclass, surface) -> Float64

Profile-weighted cost of an edge: `length_m × hw_mult × surf_mult`, or `Inf` if either class is
forbidden. `hwclass`/`surface` are the stored `UInt8` enum ordinals.
"""
function edge_cost(p::Profile, length_m::Real, hwclass::Integer, surface::Integer)
    hm = get(p.hw, HighwayClass(Int(hwclass)), p.hw_default)
    sm = get(p.surf, SurfaceClass(Int(surface)), p.surf_default)
    (isinf(hm) || isinf(sm)) && return Inf
    return length_m * hm * sm
end

# --- default profiles ----------------------------------------------------------------------
# Multipliers are a defensible first cut; the point is the SHAPE (forbid vs penalize), tunable
# later (ideally from a TOML file — see plan backlog). Motorway/trunk never reach the graph.

const _FORBID = Inf

# Road-class preference follows the Polish road hierarchy mapped to OSM highway tags:
#   1st krajowa→primary, 2nd wojewódzka→secondary, 3rd powiatowa→tertiary, 4th gminna→unclassified.
# Road bike prefers the quiet-but-paved middle (3rd, then 4th), tolerates 2nd, avoids 1st.

"""
Road bike: PAVED ONLY (dirt/gravel/singletrack forbidden). Road-class preference 3rd > 4th >
residential > 2nd, with 1st (national roads) heavily penalized. Tracks/paths/steps forbidden.
"""
const PROFILE_ROAD = Profile("road",
    Dict(HW_TERTIARY => 1.0, HW_UNCLASSIFIED => 1.1, HW_RESIDENTIAL => 1.2, HW_LIVING_STREET => 1.3,
         HW_CYCLEWAY => 1.0, HW_SECONDARY => 1.6, HW_SERVICE => 1.5, HW_PRIMARY => 3.0,
         HW_FOOTWAY => 2.5, HW_PEDESTRIAN => 2.5,
         HW_TRACK => _FORBID, HW_PATH => _FORBID, HW_BRIDLEWAY => _FORBID, HW_STEPS => _FORBID),
    Dict(PAVED => 1.0, GRAVEL => _FORBID, SINGLETRACK => _FORBID, HIKE => _FORBID, UNKNOWN => 1.5),
    1.5, 1.5)

"""
Gravel bike: a road bike that also ACCEPTS dirt/ground (small penalty, not forbidden). It still
prefers paved minor roads — road-class focus 4th (unclassified) > 3rd (tertiary), the rest as the
road profile — but gravel/track surfaces are rideable, just mildly penalised; hiking trails are
discouraged.
"""
const PROFILE_GRAVEL = Profile("gravel",
    Dict(HW_UNCLASSIFIED => 1.0, HW_TERTIARY => 1.1, HW_RESIDENTIAL => 1.2, HW_LIVING_STREET => 1.3,
         HW_CYCLEWAY => 1.0, HW_SECONDARY => 1.6, HW_SERVICE => 1.5, HW_PRIMARY => 3.0,
         HW_FOOTWAY => 2.0, HW_PEDESTRIAN => 2.0,
         HW_TRACK => 1.3, HW_PATH => 1.6, HW_BRIDLEWAY => 1.7, HW_STEPS => _FORBID),
    Dict(PAVED => 1.0, GRAVEL => 1.2, SINGLETRACK => 1.8, HIKE => 3.0, UNKNOWN => 1.1),
    1.5, 1.3)

"""
MTB: like gravel, but tarmac is heavily penalised, so routes strongly favour tracks/paths/
singletrack and use roads only to link trails. Nothing off-road is forbidden.
"""
const PROFILE_MTB = Profile("mtb",
    Dict(HW_TRACK => 1.0, HW_PATH => 1.0, HW_BRIDLEWAY => 1.0, HW_FOOTWAY => 1.3, HW_CYCLEWAY => 1.3,
         HW_PEDESTRIAN => 1.5, HW_SERVICE => 1.6, HW_UNCLASSIFIED => 1.6, HW_TERTIARY => 1.7,
         HW_RESIDENTIAL => 1.8, HW_LIVING_STREET => 1.8, HW_SECONDARY => 2.5, HW_PRIMARY => 3.5,
         HW_STEPS => 3.0),
    Dict(PAVED => 1.6, GRAVEL => 1.0, SINGLETRACK => 1.0, HIKE => 1.3, UNKNOWN => 1.0),
    1.0, 1.0)

"""
Hike/foot: like MTB but roads are penalised even harder, and footways/steps/paths are first-class.
For walking routes that hug trails and avoid tarmac wherever possible.
"""
const PROFILE_HIKE = Profile("hike",
    Dict(HW_PATH => 1.0, HW_TRACK => 1.0, HW_BRIDLEWAY => 1.0, HW_FOOTWAY => 1.0, HW_STEPS => 1.0,
         HW_PEDESTRIAN => 1.0, HW_CYCLEWAY => 1.2, HW_SERVICE => 1.8, HW_UNCLASSIFIED => 2.0,
         HW_TERTIARY => 2.1, HW_RESIDENTIAL => 2.2, HW_LIVING_STREET => 2.2, HW_SECONDARY => 3.0,
         HW_PRIMARY => 4.0),
    Dict(PAVED => 2.0, GRAVEL => 1.0, SINGLETRACK => 1.0, HIKE => 1.0, UNKNOWN => 1.0),
    1.0, 1.0)

"Trekking/city: balanced all-rounder; prefers paved, tolerates gravel, avoids the rough stuff."
const PROFILE_TREKKING = Profile("trekking",
    Dict(HW_PRIMARY => 2.0, HW_SECONDARY => 1.3, HW_STEPS => _FORBID),
    Dict(PAVED => 1.0, GRAVEL => 1.3, SINGLETRACK => 2.0, HIKE => 3.0, UNKNOWN => 1.2),
    1.0, 1.3)

const PROFILES = Dict(
    "road" => PROFILE_ROAD, "gravel" => PROFILE_GRAVEL, "mtb" => PROFILE_MTB,
    "hike" => PROFILE_HIKE, "trekking" => PROFILE_TREKKING,
)

"Look up a built-in profile by name (case-insensitive). Throws on unknown name."
function profile(name::AbstractString)
    p = get(PROFILES, lowercase(name), nothing)
    if p === nothing
        known = join(sort(collect(keys(PROFILES))), ", ")
        throw(ArgumentError("unknown profile $(repr(name)); known: $known"))
    end
    return p
end
