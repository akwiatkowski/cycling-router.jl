using CyclingRouter
using Test

@testset "CyclingRouter.jl" begin
    @testset "scaffold loads" begin
        # Phase 0: the only contract is "the package loads and is callable".
        @test CyclingRouter.greet() isa String
        @test !isempty(CyclingRouter.greet())
    end
end
