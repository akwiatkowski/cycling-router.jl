#!/usr/bin/env julia
#
# GPU spike: is Metal worth it for the scenic-field distance-transform + presence pipeline?
#
#   mise exec -- julia --project=. bin/gpu-spike.jl              # default size sweep
#   mise exec -- julia --project=. bin/gpu-spike.jl 700 2200     # custom square sizes (side cells)
#
# Compares three implementations of presence = exp(−dist·cell/decay) over a boolean occupancy grid:
#   • CPU chamfer  — the current production path (sequential 2-pass approx-Euclidean DT)
#   • CPU JFA      — jump-flooding DT via KernelAbstractions on CPU() (portable fallback)
#   • Metal JFA    — the same KA kernels on the Apple GPU
# Reports wall time, throughput (Mcells/s), speedup vs the CPU chamfer baseline, and a correctness
# check (Metal-vs-CPU JFA identical; JFA-vs-chamfer within tolerance — chamfer is only approximate).

using CyclingRouter
using Printf
using Random
const M = CyclingRouter

using Metal                       # activates the Metal backend (no-op cost if absent)

const CELL_M  = 25.0              # nature-grid cell size
const DECAY_M = 450.0             # nature proximity decay

# A reproducible synthetic occupancy grid: ~`density` of cells are seeds (mimics scattered nature).
function make_occ(n::Int, m::Int; density = 0.02, seed = 1234)
    rng = MersenneTwister(seed)
    occ = falses(n, m)
    @inbounds for idx in eachindex(occ)
        rand(rng) < density && (occ[idx] = true)
    end
    return occ
end

# Median wall time of `f()` over `reps` runs after one warmup (excludes compile). Returns seconds.
function timeit(f; reps = 3)
    f()                                           # warmup / compile
    ts = Float64[]
    for _ in 1:reps; push!(ts, @elapsed f()); end
    sort!(ts); return ts[(length(ts) + 1) ÷ 2]
end

function run_size(n::Int, m::Int)
    cells = n * m
    occ = make_occ(n, m)

    # CPU chamfer baseline (current production path)
    cpu_cham = timeit(() -> M._presence(occ, CELL_M, DECAY_M))
    ref = M._presence(occ, CELL_M, DECAY_M)

    # CPU JFA (KernelAbstractions, CPU backend)
    cpu_jfa = timeit(() -> M.gpu_presence_field(occ, CELL_M, DECAY_M; backend = KernelAbstractions.CPU()))
    jfa_cpu = M.gpu_presence_field(occ, CELL_M, DECAY_M; backend = KernelAbstractions.CPU())

    # Metal JFA (if available)
    if metal_available()
        gpu_t = timeit(() -> M.gpu_presence_field(occ, CELL_M, DECAY_M; backend = gpu_backend()))
        jfa_gpu = M.gpu_presence_field(occ, CELL_M, DECAY_M; backend = gpu_backend())
        dgpu = maximum(abs.(jfa_gpu .- jfa_cpu))        # Metal vs CPU JFA — should be ~0
    else
        gpu_t = NaN; dgpu = NaN
    end
    dcham = maximum(abs.(jfa_cpu .- ref))               # JFA vs chamfer — expect small (approx DT)

    mcs(t) = cells / t / 1e6
    @printf("%6d×%-6d %7.2fM | chamfer %8.1fms (%6.1f Mc/s) | CPU-JFA %8.1fms (%6.1f Mc/s) | Metal %8.1fms (%6.1f Mc/s)  %5.1f× | Δgpu=%.0e Δcham=%.3f\n",
            n, m, cells / 1e6,
            1e3cpu_cham, mcs(cpu_cham), 1e3cpu_jfa, mcs(cpu_jfa),
            1e3gpu_t, mcs(gpu_t), cpu_cham / gpu_t, dgpu, dcham)
end

using KernelAbstractions

function main()
    sizes = isempty(ARGS) ? [(700, 700), (2200, 2200), (5500, 5500), (11000, 11000)] :
            [(parse(Int, s), parse(Int, s)) for s in ARGS]
    println("GPU spike — presence pipeline (DT + exp decay), cell=$(CELL_M)m decay=$(DECAY_M)m")
    println("backend: ", gpu_backend(), "  metal_available=", metal_available())
    println("Δgpu = max|Metal−CPU JFA| (want ~0);  Δcham = max|JFA−chamfer| presence (approx DT, expect small)")
    println(repeat("─", 132))
    for (n, m) in sizes
        try
            run_size(n, m)
        catch e
            @warn "size $(n)×$(m) failed" err = sprint(showerror, e)
        end
    end
end

main()
