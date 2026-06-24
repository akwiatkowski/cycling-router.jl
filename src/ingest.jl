# Ingest pipeline: source PBF → (osmium) region clip → highway tags-filter → OPL → parsed.
#
# Reuses the extractor's osmium-shell-out recipe but is written for routing scale: a broad
# clip + a single coarse tag-filter, then a fast line parser. No XML round-trip (the extractor's
# `osmium cat → XML` path is what we deliberately avoid).

using Printf: @sprintf

"""
osmium tag-filter expression selecting candidate routable ways. Broad on purpose — keep every
way carrying a `highway` tag — so no unusual-but-rideable way is dropped at this coarse stage.
Cycling rideability (`rideable`) and surface classification (`surface_class`) are applied in
Julia afterwards. The version string feeds `ArtifactSpec.osmium_filter`, so changing the filter
changes every artifact's `version_hash`.
"""
const ROUTABLE_FILTER = ["w/highway"]
const ROUTABLE_FILTER_VERSION = "highway-all-v1"

"""
    region_to_opl(region, source_pbf; workdir, filter=ROUTABLE_FILTER, tag="filtered", keep_intermediate=false) -> String

Run the osmium pipeline and return the path to the produced `.opl`. Steps:
1. `osmium extract -b <minlon,minlat,maxlon,maxlat>` — clip the region (osmium uses lon/lat order).
2. `osmium tags-filter <filter…>` — keep matching objects (+ referenced nodes). `filter` is a
   vector of osmium expressions (e.g. `["w/highway"]`, or the scenic set), splatted into the call.
3. `osmium cat -f opl` — serialize to OPL.

`tag` names the intermediate/OPL files so different passes (highway vs scenic) don't collide in a
shared workdir. Intermediate PBFs are removed unless `keep_intermediate=true`.
"""
function region_to_opl(region::Region, source_pbf::AbstractString;
                       workdir::AbstractString, filter::Vector{String} = ROUTABLE_FILTER,
                       tag::AbstractString = "filtered", keep_intermediate::Bool = false)
    isfile(source_pbf) || throw(ArgumentError("source PBF not found: $source_pbf"))
    mkpath(workdir)
    b = region.bbox
    bbox = @sprintf("%.7f,%.7f,%.7f,%.7f", b.min_lon, b.min_lat, b.max_lon, b.max_lat)
    clip = joinpath(workdir, "region.osm.pbf")
    filt = joinpath(workdir, "region.$tag.osm.pbf")
    opl  = joinpath(workdir, "region.$tag.opl")

    run(`osmium extract -b $bbox $source_pbf -o $clip --overwrite`)
    run(`osmium tags-filter $clip $filter -o $filt --overwrite`)
    run(`osmium cat -f opl $filt -o $opl --overwrite`)

    if !keep_intermediate
        rm(clip; force = true)
        rm(filt; force = true)
    end
    return opl
end

"""
    region_to_geojson(region, source_pbf; workdir, filter, tag="features", keep_intermediate=false) -> String

Like `region_to_opl` but the final step is `osmium export -f geojsonseq`, which **assembles
multipolygon relations** (big lakes, national parks) into real Polygon/MultiPolygon geometries
and emits points/lines/areas with their tags as line-delimited GeoJSON. Returns the file path.
"""
function region_to_geojson(region::Region, source_pbf::AbstractString;
                           workdir::AbstractString, filter::Vector{String},
                           tag::AbstractString = "features", keep_intermediate::Bool = false)
    isfile(source_pbf) || throw(ArgumentError("source PBF not found: $source_pbf"))
    mkpath(workdir)
    b = region.bbox
    bbox = @sprintf("%.7f,%.7f,%.7f,%.7f", b.min_lon, b.min_lat, b.max_lon, b.max_lat)
    clip = joinpath(workdir, "region.osm.pbf")
    filt = joinpath(workdir, "region.$tag.osm.pbf")
    gj   = joinpath(workdir, "region.$tag.geojsonseq")
    run(`osmium extract -b $bbox $source_pbf -o $clip --overwrite`)
    run(`osmium tags-filter $clip $filter -o $filt --overwrite`)
    run(`osmium export $filt -f geojsonseq -o $gj --overwrite`)
    if !keep_intermediate
        rm(clip; force = true)
        rm(filt; force = true)
    end
    return gj
end

"""
    ingest(region; source_pbf, workdir=mktempdir()) -> NamedTuple

Full ingest for a region. Returns:
- `nodes`    — all parsed `OSMNode`s (every node referenced by a highway way).
- `ways`     — all parsed highway `OSMWay`s.
- `rideable` — the cyclable subset (`rideable(tags)` true).
- `opl`      — path to the OPL produced (kept under `workdir`).

The graph is *not* built here — that's the next phase. This step's contract is "OSM in,
clean parsed + classified ways out".
"""
function ingest(region::Region; source_pbf::AbstractString, workdir::AbstractString = mktempdir())
    opl = region_to_opl(region, source_pbf; workdir = workdir, tag = "highway", keep_intermediate = false)
    parsed = open(parse_opl, opl)
    rideable_ways = filter(w -> rideable(w.tags), parsed.ways)
    return (nodes = parsed.nodes, ways = parsed.ways, rideable = rideable_ways, opl = opl)
end
