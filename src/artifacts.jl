# Versioned artifact store.
#
# Routing always runs from artifacts (ground-up, every run), so the build tool's job is to
# produce *final*, self-sufficient data on disk. The store is content-addressed by a VERSION
# HASH: every input that could change the output (region, source PBF date, osmium filter,
# build params, and a schema version) feeds the hash. Change any of them → new hash → new
# directory → the old artifact simply stops matching and gets regenerated. Nothing is mutated
# in place; regeneration is cheap to reason about.
#
# Layout:  <root>/<region-slug>/<kind>/<hash>/
#            ├── meta.json     provenance (the source of truth for `scan`)
#            └── …             the artifact payload (graph CSR etc., added in later phases)

using SHA: sha256
using Printf: @sprintf
import Dates
import JSON3

"""
Artifact-format schema version. Bump on ANY breaking change to what we write on disk.
Because it feeds `version_hash`, a bump changes every hash at once — so old artifacts cleanly
stop matching and are rebuilt, with no stale-format reads.
"""
const SCHEMA_VERSION = 1

"""
    default_store_root() -> String

Root directory of the artifact store. Uses `\$CYCLING_ROUTER_STORE` if set, otherwise
`\$LLM_OUTPUT/cycling/router`. Throws if neither is available rather than guessing a path.
"""
function default_store_root()
    haskey(ENV, "CYCLING_ROUTER_STORE") && return ENV["CYCLING_ROUTER_STORE"]
    out = get(ENV, "LLM_OUTPUT", nothing)
    out === nothing &&
        throw(ErrorException("set \$LLM_OUTPUT or \$CYCLING_ROUTER_STORE to locate the artifact store"))
    return joinpath(out, "cycling", "router")
end

"""
    ArtifactSpec(region, kind; source_pbf, osmium_filter, build_params=Dict())

Describes a build artifact and everything its identity depends on. `kind` is `:graph` today
(`:scenic_tiles` etc. later). `source_pbf_date` is captured from the PBF's modification time,
so a refreshed map extract yields a new `version_hash` automatically.
"""
struct ArtifactSpec
    region::Region
    kind::Symbol
    source_pbf::String                 # path to the source OSM PBF
    source_pbf_date::String            # source PBF modification date, yyyy-mm-dd
    osmium_filter::String              # identifier of the tag-filter set used at ingest
    build_params::Dict{String,String}  # contraction/quantization knobs (sorted when hashed)
    schema_version::Int
end

function ArtifactSpec(region::Region, kind::Symbol;
                      source_pbf::AbstractString,
                      osmium_filter::AbstractString,
                      build_params::AbstractDict=Dict{String,String}())
    isfile(source_pbf) || throw(ArgumentError("source PBF not found: $source_pbf"))
    date = Dates.format(Dates.unix2datetime(mtime(source_pbf)), "yyyy-mm-dd")
    return ArtifactSpec(region, kind, String(source_pbf), date, String(osmium_filter),
                        Dict{String,String}(build_params), SCHEMA_VERSION)
end

"""
    version_hash(s::ArtifactSpec) -> String

Deterministic 16-hex digest over a canonical serialization of the identity fields. Floats are
formatted at fixed precision and `build_params` keys are sorted, so the same logical spec
always hashes identically regardless of float printing or dict ordering.
"""
function version_hash(s::ArtifactSpec)
    b = s.region.bbox
    params = join(("$k=$(s.build_params[k])" for k in sort!(collect(keys(s.build_params)))), ",")
    canonical = join((
        "schema=$(s.schema_version)",
        "kind=$(s.kind)",
        "region=$(slug(s.region))",
        @sprintf("bbox=%.7f,%.7f,%.7f,%.7f", b.min_lat, b.min_lon, b.max_lat, b.max_lon),
        "pbf=$(basename(s.source_pbf))",
        "pbf_date=$(s.source_pbf_date)",
        "filter=$(s.osmium_filter)",
        "params=$params",
    ), "\n")
    return bytes2hex(sha256(canonical))[1:16]
end

"Directory that holds `s`'s artifact under `root`: `<root>/<slug>/<kind>/<hash>/`."
artifact_dir(root::AbstractString, s::ArtifactSpec) =
    joinpath(root, slug(s.region), String(s.kind), version_hash(s))

"Total bytes on disk under `dir` (recursively). 0 if `dir` does not exist."
function dir_bytes(dir::AbstractString)
    isdir(dir) || return 0
    total = 0
    for (root, _, files) in walkdir(dir), f in files
        total += filesize(joinpath(root, f))
    end
    return total
end

"""
    write_meta(root, s; extra=Dict()) -> String

Create `s`'s artifact directory and write its `meta.json` provenance file. `extra` merges in
artifact-specific fields (sizes, counts) once the payload exists. Returns the directory path.
"""
function write_meta(root::AbstractString, s::ArtifactSpec; extra::AbstractDict=Dict{String,Any}())
    dir = artifact_dir(root, s)
    mkpath(dir)
    b = s.region.bbox
    meta = Dict{String,Any}(
        "schema_version" => s.schema_version,
        "version_hash"   => version_hash(s),
        "kind"           => String(s.kind),
        "region"         => Dict{String,Any}(
            "name" => s.region.name,
            "slug" => slug(s.region),
            "bbox" => Dict{String,Any}("min_lat" => b.min_lat, "min_lon" => b.min_lon,
                                       "max_lat" => b.max_lat, "max_lon" => b.max_lon),
        ),
        "source_pbf"      => basename(s.source_pbf),
        "source_pbf_date" => s.source_pbf_date,
        "osmium_filter"   => s.osmium_filter,
        "build_params"    => s.build_params,
    )
    merge!(meta, Dict{String,Any}(extra))
    open(joinpath(dir, "meta.json"), "w") do io
        JSON3.pretty(io, meta)
    end
    return dir
end

"Parse a `meta.json` file into a JSON3 object (key access via `meta.field` / `meta[:field]`)."
read_meta(path::AbstractString) = JSON3.read(read(path, String))

"""
State of an artifact on disk.

- `exists`: the directory and its `meta.json` are present.
- `valid`:  `exists` AND the on-disk `schema_version` matches the current code's expectation.
  A present-but-invalid artifact is a stale-format leftover that should be rebuilt.
- `bytes`:  total size on disk.
"""
struct ArtifactStatus
    hash::String
    dir::String
    exists::Bool
    valid::Bool
    bytes::Int
end

"""
    status(root, s::ArtifactSpec) -> ArtifactStatus

Inspect whether `s`'s artifact is present and current. This is the per-task half of the
"get state" surface; the runtime layer (later phase) builds estimates and scheduling on top.
"""
function status(root::AbstractString, s::ArtifactSpec)
    dir = artifact_dir(root, s)
    h = version_hash(s)
    mp = joinpath(dir, "meta.json")
    (isdir(dir) && isfile(mp)) || return ArtifactStatus(h, dir, false, false, 0)
    meta = read_meta(mp)
    valid = get(meta, :schema_version, -1) == s.schema_version
    return ArtifactStatus(h, dir, true, valid, dir_bytes(dir))
end

"""
    ensure_artifact(build!, root, spec; force=false, extra=Dict()) -> (; dir, built)

Build-or-reuse: the cache-hit contract in one place. If `spec`'s artifact is already present
and valid, return its directory WITHOUT calling `build!` (`built=false`) — the existing data is
reused. Otherwise run `build!(dir, spec)` (which writes the payload into `dir`), then commit the
artifact by writing `meta.json` last (`built=true`).

`meta.json` is the *commit marker*: it is written only after `build!` returns successfully, so a
crashed/partial build (payload present, no meta) is seen as invalid and rebuilt next time rather
than mistaken for a complete artifact. `build!` may return a `Dict` of extra meta fields (sizes,
counts) to merge into the provenance. `force=true` rebuilds even on a hit.

Designed for do-block use:

```julia
ensure_artifact(root, spec) do dir, spec
    write(joinpath(dir, "graph.bin"), serialize(graph))
    Dict("node_count" => graph.n_nodes)
end
```
"""
function ensure_artifact(build!, root::AbstractString, spec::ArtifactSpec;
                         force::Bool = false, extra::AbstractDict = Dict{String,Any}())
    st = status(root, spec)
    if st.valid && !force
        return (dir = st.dir, built = false)   # cache hit — reuse, do not render again
    end
    dir = artifact_dir(root, spec)
    mkpath(dir)
    built_extra = build!(dir, spec)            # write payload; meta is NOT yet present
    meta_extra = Dict{String,Any}(extra)
    built_extra isa AbstractDict && merge!(meta_extra, Dict{String,Any}(built_extra))
    write_meta(root, spec; extra = meta_extra) # commit: meta written last
    return (dir = dir, built = true)
end

"""
    scan(root=default_store_root()) -> Vector{<:NamedTuple}

Inventory every artifact under `root` (one entry per `meta.json` found), with its directory,
size, and parsed metadata. This is the "how much data do we already have" surface. Returns an
empty vector if the store does not exist yet.
"""
function scan(root::AbstractString=default_store_root())
    out = NamedTuple[]
    isdir(root) || return out
    for (dir, _, files) in walkdir(root)
        "meta.json" in files || continue
        push!(out, (dir = dir, bytes = dir_bytes(dir), meta = read_meta(joinpath(dir, "meta.json"))))
    end
    return out
end
