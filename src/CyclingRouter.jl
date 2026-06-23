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

# Phase 0 scaffold: no public surface yet.
# The region model and versioned artifact store arrive in Phase 1.

"""
    greet() -> String

Smoke-test marker proving the package loads. Replaced by the real API in Phase 1.
"""
greet() = "CyclingRouter.jl — Phase 0 scaffold (artifact-build tool)"

end # module CyclingRouter
