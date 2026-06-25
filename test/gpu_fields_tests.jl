using CyclingRouter
using Test
using KernelAbstractions

# The jump-flooding kernels run on whatever backend is passed; CI exercises the CPU() backend
# (the portable fallback). Metal, when present, is verified separately by bin/gpu-spike.jl.
const CPUB = KernelAbstractions.CPU()

@testset "gpu fields (CPU backend)" begin
    @testset "distance transform = exact Euclidean to nearest seed" begin
        occ = falses(5, 5)
        occ[1, 1] = true                       # single seed at corner
        d = Array(CyclingRouter.gpu_distance_transform(occ; backend = CPUB))
        @test d[1, 1] == 0f0
        @test d[1, 2] ≈ 1f0
        @test d[2, 2] ≈ sqrt(2f0)
        @test d[5, 5] ≈ sqrt(32f0)             # (4,4) offset
    end

    @testset "two seeds → distance to the nearer one" begin
        occ = falses(1, 9)
        occ[1, 1] = true; occ[1, 9] = true
        d = Array(CyclingRouter.gpu_distance_transform(occ; backend = CPUB))
        @test d[1, 5] ≈ 4f0                    # equidistant midpoint
        @test d[1, 3] ≈ 2f0                    # nearer the left seed
    end

    @testset "presence pipeline ≈ chamfer presence (both valid DTs)" begin
        occ = falses(60, 60)
        for _ in 1:30
            occ[rand(1:60), rand(1:60)] = true
        end
        jfa = CyclingRouter.gpu_presence_field(occ, 25.0, 450.0; backend = CPUB)
        cham = CyclingRouter._presence(occ, 25.0, 450.0)
        @test size(jfa) == size(cham)
        @test all(0f0 .<= jfa .<= 1f0)
        @test maximum(abs.(jfa .- cham)) < 0.1   # JFA exact vs chamfer approx — close, not equal
    end

    @testset "backend selection" begin
        @test gpu_backend() isa KernelAbstractions.Backend
        # CPU-only CI: metal_available() is false; on Apple Silicon with Metal loaded it flips true.
        @test metal_available() == !(gpu_backend() isa KernelAbstractions.CPU)
    end
end
