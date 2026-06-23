using CyclingRouter
using Test

@testset "CyclingRouter.jl" begin
    include("geo_tests.jl")
    include("artifacts_tests.jl")
    include("osm_tests.jl")
    include("substrate_tests.jl")
    include("graph_tests.jl")
    include("serialize_tests.jl")
    include("runtime_tests.jl")
    include("cli_tests.jl")
end
