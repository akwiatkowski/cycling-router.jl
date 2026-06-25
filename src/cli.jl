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
  scenic   <name> <minlat> <minlon> <maxlat> <maxlon>          build scenic ingredients (needs graph)
  route    <name> <minlat> <minlon> <maxlat> <maxlon> <profile> <fromlat> <fromlon> <tolat> <tolon> [--out f] [-a ADV]
                                                               route A→B on a built graph → GPX
                                                               -a/--adventurousness 0..1 (needs scenic)
                                                               -H/--hilliness -1..1 (flat..hilly, needs scenic)
  preview  [port]                                              launch the interactive map (default :9137)
  data                                                          inventory the store
  help                                                          this message

PROFILES: road, gravel, mtb, hike, trekking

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

function _cmd_scenic(rest)
    region = _parse_region(rest)
    pbf = _pbf_path()
    isfile(pbf) || (println(stderr, "source PBF not found: $pbf (set \$LLM_OSM)"); return 1)
    region_state(default_store_root(), region; source_pbf = pbf).valid ||
        (println(stderr, "graph not built for $(region.name) — run `build` first"); return 1)
    println("Building scenic ingredients for $(region.name)…")
    r = build_region_scenic(default_store_root(), region; source_pbf = pbf)
    println(r.built ? "✓ built → $(r.dir)" : "✓ already built (cache hit) → $(r.dir)")
    return 0
end

function _cmd_route(rest)
    out = nothing
    adv = 0.0
    hilliness = 0.0
    args = String[]
    i = 1
    while i <= length(rest)
        if rest[i] == "--out" && i < length(rest)
            out = rest[i+1]; i += 2
        elseif (rest[i] == "--adventurousness" || rest[i] == "-a") && i < length(rest)
            adv = parse(Float64, rest[i+1]); i += 2
        elseif (rest[i] == "--hilliness" || rest[i] == "-H") && i < length(rest)
            hilliness = clamp(parse(Float64, rest[i+1]), -1.0, 1.0); i += 2
        else
            push!(args, rest[i]); i += 1
        end
    end
    length(args) >= 10 || error("expected: route <name> <minlat> <minlon> <maxlat> <maxlon> <profile> <fromlat> <fromlon> <tolat> <tolon> [--out f] [-a ADV] [-H HILLINESS]")
    region = _parse_region(args[1:5])
    p = profile(args[6])
    f = parse.(Float64, args[7:10])
    from, to = Coord(f[1], f[2]), Coord(f[3], f[4])
    root = default_store_root()
    pbf = _pbf_path()

    region_state(root, region; source_pbf = pbf).valid ||
        (println(stderr, "graph not built for $(region.name) — run `build` first"); return 1)
    g = load_graph(root, graph_spec(region; source_pbf = pbf))
    idx = build_grid_index(g)

    scenic = nothing
    if adv > 0 || hilliness != 0          # both the scenic blend and the hilliness knob need ingredients
        ghash = version_hash(graph_spec(region; source_pbf = pbf))
        status(root, scenic_spec(region; source_pbf = pbf, graph_hash = ghash)).valid ||
            (println(stderr, "no scenic artifact for $(region.name) — run `scenic` first"); return 1)
        scenic = load_region_scenic(root, region; source_pbf = pbf)
    end

    r = find_route(g, idx, p, from, to; scenic = scenic, adventurousness = adv, hilliness = hilliness)
    r === nothing && (println(stderr, "no route found under profile '$(p.name)'"); return 1)

    suffix = string(adv > 0 ? "-adv$(adv)" : "", hilliness != 0 ? "-hill$(hilliness)" : "")
    outfile = out === nothing ? "$(slug(region))-$(p.name)$suffix.gpx" : out
    write_gpx(outfile, r; name = "$(region.name) ($(p.name), adv=$adv, hilliness=$hilliness)")
    km = round(r.length_m / 1000, digits = 2)
    println("route [$(p.name), adv=$adv]: $km km, $(length(r.coords)) points → $outfile")
    isnan(r.diversity) || println("  diversity=$(round(r.diversity, digits=2))  quietness=$(round(r.quiet, digits=2))")
    for (sc, m) in sort(collect(r.surface_m), by = x -> -x[2])
        pct = round(Int, 100 * m / r.length_m)
        println("  $(rpad(string(sc), 12)) $(round(m/1000, digits=2)) km  ($pct%)")
    end
    return 0
end

function _cmd_preview(rest)
    port = isempty(rest) ? 9137 : parse(Int, rest[1])    # fixed 9xxx default; override with an arg
    pbf = _pbf_path()
    isfile(pbf) || (println(stderr, "source PBF not found: $pbf (set \$LLM_OSM)"); return 1)
    mgr = preview_manager(default_store_root(), pbf)
    println("CyclingRouter preview → http://127.0.0.1:$port   (Ctrl-C to stop)")
    serve_api(mgr; port = port, async = false)   # blocking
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
        cmd == "scenic" && return _cmd_scenic(rest)
        cmd == "route" && return _cmd_route(rest)
        cmd == "preview" && return _cmd_preview(rest)
        cmd in ("data", "list") && return _cmd_data(rest)
        println(stderr, "unknown command: $cmd\n")
        print(_USAGE)
        return 1
    catch err
        println(stderr, "error: $(sprint(showerror, err))")
        return 1
    end
end
