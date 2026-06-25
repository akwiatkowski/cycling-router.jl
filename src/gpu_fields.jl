# GPU-able scenic-field kernels (spike) — KernelAbstractions, backend-agnostic.
#
# The scenic raster math is embarrassingly parallel grid work, the one layer where a GPU pays off
# (finding: gpu.md). The obstacle is the distance transform: the CPU path uses a 2-pass chamfer
# sweep that is inherently SEQUENTIAL (each cell depends on its already-scanned neighbours). The
# GPU-friendly replacement is the JUMP-FLOODING algorithm (JFA): O(log N) fully-parallel passes,
# each cell pulling the nearest known seed from neighbours at an exponentially shrinking offset.
#
# Kernels are written once with KernelAbstractions and run on ANY backend: CPU() everywhere (the
# portable fallback, also CI-testable) and Metal on Apple Silicon (provided by the package
# extension). Float32 throughout — Apple GPUs are FP32-first and scenic scores don't need doubles.

using KernelAbstractions
using KernelAbstractions: @kernel, @index, @Const, synchronize, get_backend

# Backend selection: CPU by default; the Metal extension flips this Ref to MetalBackend() on load.
const _GPU_BACKEND = Ref{Any}(CPU())
"The active GPU backend (`CPU()` unless Metal.jl is loaded on Apple Silicon)."
gpu_backend() = _GPU_BACKEND[]
"True when the Metal GPU backend is active."
metal_available() = !(_GPU_BACKEND[] isa CPU)

# Seed grid sentinel: a cell with nearest-seed index 0 has no seed yet (valid indices are ≥ 1).
const JFA_NONE = Int32(0)

# Each seed cell points to itself; everything else starts seedless.
@kernel function _jfa_init!(si, sj, @Const(occ))
    gi, gj = @index(Global, NTuple)
    if occ[gi, gj] != 0x00
        si[gi, gj] = Int32(gi); sj[gi, gj] = Int32(gj)
    else
        si[gi, gj] = JFA_NONE; sj[gi, gj] = JFA_NONE
    end
end

# One jump-flooding pass: pull the closest seed among the 3×3 neighbours offset by ±step.
# Squared distances fit Int32 (max ~2·11000² ≈ 2.4e8 < 2.1e9 even at Poland 125M-cell scale).
@kernel function _jfa_step!(so_i, so_j, @Const(si), @Const(sj), step, n, m)
    gi, gj = @index(Global, NTuple)
    i = Int32(gi); j = Int32(gj)
    besti = si[gi, gj]; bestj = sj[gi, gj]
    bestd = besti == JFA_NONE ? typemax(Int32) : (i - besti)^2 + (j - bestj)^2
    @inbounds for di in (-step, zero(step), step)
        ni = gi + di
        (1 <= ni <= n) || continue
        for dj in (-step, zero(step), step)
            nj = gj + dj
            (1 <= nj <= m) || continue
            ci = si[ni, nj]; cj = sj[ni, nj]
            ci == JFA_NONE && continue
            dd = (i - ci)^2 + (j - cj)^2
            if dd < bestd
                bestd = dd; besti = ci; bestj = cj
            end
        end
    end
    so_i[gi, gj] = besti; so_j[gi, gj] = bestj
end

# Euclidean distance (in cell units) from each cell's resolved nearest seed.
@kernel function _jfa_dist!(d, @Const(si), @Const(sj))
    gi, gj = @index(Global, NTuple)
    s = si[gi, gj]
    if s == JFA_NONE
        d[gi, gj] = Inf32
    else
        d[gi, gj] = sqrt(Float32((Int32(gi) - s)^2 + (Int32(gj) - sj[gi, gj])^2))
    end
end

# Proximity decay: presence ∈ (0,1], exp(−distance·cell_m / decay_m). Elementwise.
@kernel function _presence_kernel!(out, @Const(d), cellm, decaym)
    gi, gj = @index(Global, NTuple)
    out[gi, gj] = exp(-d[gi, gj] * cellm / decaym)
end

_alloc(backend, T, dims) = KernelAbstractions.allocate(backend, T, dims)

"""
    gpu_distance_transform(occ; backend=gpu_backend()) -> device Matrix{Float32}

Jump-flooding Euclidean distance transform of a boolean occupancy grid: distance (in cell units)
to the nearest `true` cell. Returns a device array on `backend`.
"""
function gpu_distance_transform(occ::AbstractMatrix{Bool}; backend = gpu_backend())
    n, m = size(occ)
    occd = _alloc(backend, UInt8, (n, m)); copyto!(occd, UInt8.(occ))
    si = _alloc(backend, Int32, (n, m)); sj = _alloc(backend, Int32, (n, m))
    ti = _alloc(backend, Int32, (n, m)); tj = _alloc(backend, Int32, (n, m))
    _jfa_init!(backend)(si, sj, occd; ndrange = (n, m))
    synchronize(backend)
    step = Int32(1)
    while step < max(n, m); step <<= 1; end
    step >>= 1                                   # largest power of two < max dimension
    while step >= 1
        _jfa_step!(backend)(ti, tj, si, sj, step, Int32(n), Int32(m); ndrange = (n, m))
        synchronize(backend)
        si, ti = ti, si; sj, tj = tj, sj         # ping-pong: result now in (si, sj)
        step >>= 1
    end
    d = _alloc(backend, Float32, (n, m))
    _jfa_dist!(backend)(d, si, sj; ndrange = (n, m))
    synchronize(backend)
    return d
end

"""
    gpu_presence_field(occ, cell_m, decay_m; backend=gpu_backend()) -> host Matrix{Float32}

Full presence pipeline on the GPU: distance transform → `exp(−dist·cell_m/decay_m)`. Mirrors the
CPU `_presence(occ, cell_m, decay_m)` but via JFA + an elementwise kernel. Returns a host array.
"""
function gpu_presence_field(occ::AbstractMatrix{Bool}, cell_m::Real, decay_m::Real; backend = gpu_backend())
    d = gpu_distance_transform(occ; backend = backend)
    out = _alloc(backend, Float32, size(occ))
    _presence_kernel!(backend)(out, d, Float32(cell_m), Float32(decay_m); ndrange = size(occ))
    synchronize(backend)
    return Array(out)
end
