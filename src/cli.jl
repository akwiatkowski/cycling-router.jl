# Synchronous CLI driver over the task runtime.
#
# One thin dispatch layer — all the work lives in runtime.jl. Subcommands:
#   estimate <name> <minlat> <minlon> <maxlat> <maxlon>   preview time + disk cost
#   build    <name> <minlat> <minlon> <maxlat> <maxlon> [--force]   build (or reuse) the graph
#   state    <name> <minlat> <minlon> <maxlat> <maxlon>   is it built / valid / how big
#   data                                                  inventory the whole store
#
# Source PBF: $LLM_OSM/poland-latest.osm.pbf. Store: $CYCLING_ROUTER_STORE or $LLM_OUTPUT/cycling/router.

const _USAGE = """
CyclingRouter — scenic cycling route artifact builder

USAGE:
  cycling-router <command> [args]

COMMANDS:
  estimate <name> <minlat> <minlon> <maxlat> <maxlon>          preview time + disk cost
  build    <name> <minlat> <minlon> <maxlat> <maxlon> [--force]  build (or reuse) the graph
  state    <name> <minlat> <minlon> <maxlat> <maxlon>          show artifact state
  data                                                          inventory the store
  help                                                          this message

ENV:
  LLM_OSM               dir holding poland-latest.osm.pbf (required for build/estimate)
  CYCLING_ROUTER_STORE  artifact store root (default: \$LLM_OUTPUT/cycling/router)
"""

_pbf_path() = joinpath(get(ENV, "LLM_OSM", ""), "poland-latest.osm.pbf")

function _parse_region(a::AbstractVector{<:AbstractString})
    length(a) >= 5 || error("expected: <name> <minlat> <minlon> <maxlat> <maxlon>")
    f = parse.(Float64, a[2:5])
    return Region(a[1], BBox(f[1], f[2], f[3], f[4]))
end

function _cmd_estimate(rest)
    region = _parse_region(rest)
    e = estimate_build(default_store_root(), region)
    tag = e.calibrated ? "calibrated from prior builds" : "seed estimate (no prior builds)"
    println("$(region.name): $(round(Int, e.area_km2)) km²")
    println("  est. time: $(format_duration(e.seconds))")
    println("  est. disk: $(format_bytes(e.bytes))")
    println("  ($tag)")
    return 0
end

function _cmd_state(rest)
    region = _parse_region(rest)
    st = region_state(default_store_root(), region; source_pbf = _pbf_path())
    if st.valid
        println("$(region.name): BUILT — $(format_bytes(st.bytes))  [$(st.hash)]")
    elseif st.exists
        println("$(region.name): PARTIAL/INVALID (will rebuild)  [$(st.hash)]")
    else
        println("$(region.name): not built  [$(st.hash)]")
    end
    return 0
end

function _cmd_build(rest)
    force = "--force" in rest
    region = _parse_region(filter(!=("--force"), rest))
    pbf = _pbf_path()
    isfile(pbf) || (println(stderr, "source PBF not found: $pbf (set \$LLM_OSM)"); return 1)

    e = estimate_build(default_store_root(), region)
    println("Building $(region.name) ($(round(Int, e.area_km2)) km²) — est. $(format_duration(e.seconds)), $(format_bytes(e.bytes))")
    r = build_region_graph(default_store_root(), region; source_pbf = pbf, force = force)
    if r.built
        println("✓ built in $(format_duration(r.seconds)) → $(r.dir)")
    else
        println("✓ already built (cache hit) → $(r.dir)")
    end
    return 0
end

function _cmd_data(_rest)
    d = data_on_disk(default_store_root())
    println("Store: $(default_store_root())")
    println("$(d.count) artifact(s), $(format_bytes(d.bytes)) total")
    for a in d.artifacts
        m = a.meta
        name = haskey(m, :region) ? m.region.name : "?"
        kind = get(m, :kind, "?")
        println("  • $name [$kind] — $(format_bytes(a.bytes))")
    end
    return 0
end

"""
    cli_main(args=ARGS) -> Int

Dispatch a CLI subcommand. Returns a process exit code (0 ok, 1 error).
"""
function cli_main(args = ARGS)
    isempty(args) && (print(_USAGE); return 0)
    cmd, rest = args[1], args[2:end]
    try
        cmd in ("help", "-h", "--help") && (print(_USAGE); return 0)
        cmd == "estimate" && return _cmd_estimate(rest)
        cmd == "state" && return _cmd_state(rest)
        cmd == "build" && return _cmd_build(rest)
        cmd in ("data", "list") && return _cmd_data(rest)
        println(stderr, "unknown command: $cmd\n")
        print(_USAGE)
        return 1
    catch err
        println(stderr, "error: $(sprint(showerror, err))")
        return 1
    end
end
