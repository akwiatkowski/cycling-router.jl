using CyclingRouter
using Test

@testset "CyclingRouter.jl" begin
    include("geo_tests.jl")
    include("artifacts_tests.jl")
    include("osm_tests.jl")
    include("substrate_tests.jl")
end
