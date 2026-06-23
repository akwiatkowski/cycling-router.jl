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

"Road bike: paved only. Dirt/singletrack/steps forbidden; main roads penalized."
const PROFILE_ROAD = Profile("road",
    Dict(HW_PRIMARY => 2.5, HW_SECONDARY => 1.5, HW_FOOTWAY => 2.0, HW_STEPS => _FORBID,
         HW_TRACK => 2.5, HW_PATH => _FORBID, HW_BRIDLEWAY => _FORBID),
    Dict(PAVED => 1.0, GRAVEL => 3.0, SINGLETRACK => _FORBID, HIKE => _FORBID, UNKNOWN => 1.5),
    1.0, 1.5)

"Gravel bike: paved + gravel ideal; singletrack ok-ish; rough terrain penalized."
const PROFILE_GRAVEL = Profile("gravel",
    Dict(HW_PRIMARY => 2.0, HW_SECONDARY => 1.3, HW_STEPS => _FORBID),
    Dict(PAVED => 1.0, GRAVEL => 1.0, SINGLETRACK => 2.0, HIKE => 4.0, UNKNOWN => 1.2),
    1.0, 1.2)

"MTB: singletrack/gravel ideal; avoids busy roads; tolerates rough."
const PROFILE_MTB = Profile("mtb",
    Dict(HW_PRIMARY => 2.5, HW_SECONDARY => 1.5),
    Dict(PAVED => 1.1, GRAVEL => 1.0, SINGLETRACK => 1.0, HIKE => 1.5, UNKNOWN => 1.1),
    1.0, 1.1)

"Hike: anything goes; steps and dirt are fine; mild preference for trails over fast roads."
const PROFILE_HIKE = Profile("hike",
    Dict(HW_PRIMARY => 2.0, HW_SECONDARY => 1.3),
    Dict(PAVED => 1.2, GRAVEL => 1.0, SINGLETRACK => 1.0, HIKE => 1.0, UNKNOWN => 1.0),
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
