# Graph serialization — flat per-array binary files, mmap on load.
#
# The router always cold-starts from disk, so the format is dumb and fast: each CSR array is
# written as its own raw little-endian* binary file, and loaded back with `Mmap.mmap`. mmap
# gives the topology/geometry split for free — the OS pages in only what's touched. A* walks
# the topology arrays (so they page in); segment geometry stays on disk until a route is
# materialized via `edge_geometry`.
#
# *Native-endian, actually: these artifacts are a machine-local, regenerable cache (the version
# hash invalidates them), so we don't pay for endian-normalization. Note it and move on.
#
# Lengths are recovered from file sizes (filesize ÷ sizeof(T)), so the layout is self-describing;
# dimensions are also recorded in meta.json for human inspection.

import Mmap

"On-disk graph layout version. Bump when the file set / array layout changes."
const GRAPH_FORMAT_VERSION = 1

# (filename, RoadGraph field symbol) for the per-array files.
const _GRAPH_FILES = [
    ("nodes_lat.i32", :lat), ("nodes_lon.i32", :lon),
    ("offsets.i32", :offsets), ("targets.i32", :targets),
    ("length_m.f32", :length_m), ("hwclass.u8", :hwclass), ("surface.u8", :surface),
    ("geom_seg.i32", :geom_seg), ("geom_rev.b", :geom_rev),
    ("seg_offsets.i32", :seg_offsets), ("seg_lat.i32", :seg_lat), ("seg_lon.i32", :seg_lon),
]

"""
    write_graph_files(dir, g) -> Dict

Write each `RoadGraph` array to its own binary file in `dir`. Returns a dimensions/size dict
(used as artifact meta), including the topology-vs-geometry byte split.
"""
function write_graph_files(dir::AbstractString, g::RoadGraph)
    mkpath(dir)
    for (name, field) in _GRAPH_FILES
        open(io -> write(io, getfield(g, field)), joinpath(dir, name), "w")
    end
    topology_bytes = sizeof(g.lat) + sizeof(g.lon) + sizeof(g.offsets) + sizeof(g.targets) +
                     sizeof(g.length_m) + sizeof(g.hwclass) + sizeof(g.surface) +
                     sizeof(g.geom_seg) + sizeof(g.geom_rev)
    geometry_bytes = sizeof(g.seg_offsets) + sizeof(g.seg_lat) + sizeof(g.seg_lon)
    return Dict{String,Any}(
        "graph_format"   => GRAPH_FORMAT_VERSION,
        "n_nodes"        => g.n_nodes,
        "n_edges"        => n_edges(g),
        "n_segs"         => g.n_segs,
        "n_seg_points"   => length(g.seg_lat),
        "topology_bytes" => topology_bytes,
        "geometry_bytes" => geometry_bytes,
    )
end

# mmap one file as a Vector{T}; length inferred from file size. Read-only.
function _mmap_vec(path::AbstractString, ::Type{T}) where {T}
    n = filesize(path) ÷ sizeof(T)
    open(path, "r") do io
        return Mmap.mmap(io, Vector{T}, n)   # mapping survives the closed fd on POSIX
    end
end

"""
    load_graph_files(dir) -> RoadGraph

mmap the per-array files in `dir` back into a `RoadGraph`. The arrays are memory-mapped views;
geometry is not faulted into RAM until `edge_geometry` reads it.
"""
function load_graph_files(dir::AbstractString)
    lat = _mmap_vec(joinpath(dir, "nodes_lat.i32"), Int32)
    lon = _mmap_vec(joinpath(dir, "nodes_lon.i32"), Int32)
    offsets = _mmap_vec(joinpath(dir, "offsets.i32"), Int32)
    targets = _mmap_vec(joinpath(dir, "targets.i32"), Int32)
    length_m = _mmap_vec(joinpath(dir, "length_m.f32"), Float32)
    hwclass = _mmap_vec(joinpath(dir, "hwclass.u8"), UInt8)
    surface = _mmap_vec(joinpath(dir, "surface.u8"), UInt8)
    geom_seg = _mmap_vec(joinpath(dir, "geom_seg.i32"), Int32)
    geom_rev = _mmap_vec(joinpath(dir, "geom_rev.b"), Bool)
    seg_offsets = _mmap_vec(joinpath(dir, "seg_offsets.i32"), Int32)
    seg_lat = _mmap_vec(joinpath(dir, "seg_lat.i32"), Int32)
    seg_lon = _mmap_vec(joinpath(dir, "seg_lon.i32"), Int32)
    return RoadGraph(length(lat), lat, lon, offsets, targets, length_m, hwclass, surface,
                     geom_seg, geom_rev, length(seg_offsets) - 1, seg_offsets, seg_lat, seg_lon)
end

"""
    save_graph(root, spec, g; force=false) -> (; dir, built)

Store `g` as the artifact for `spec` (build-or-reuse via `ensure_artifact`): writes the graph
files then commits `meta.json`. A second call with the same spec is a cache hit (`built=false`)
and does not re-render.
"""
function save_graph(root::AbstractString, spec::ArtifactSpec, g::RoadGraph; force::Bool=false)
    return ensure_artifact(root, spec; force=force) do dir, _spec
        write_graph_files(dir, g)
    end
end

"""
    load_graph(root, spec) -> RoadGraph

mmap-load the graph artifact for `spec`. Errors if no valid artifact exists (caller should
`status`/`ensure_artifact` first in the real pipeline).
"""
function load_graph(root::AbstractString, spec::ArtifactSpec)
    st = status(root, spec)
    st.valid || error("no valid graph artifact for spec at $(st.dir) — build it first")
    return load_graph_files(st.dir)
end
