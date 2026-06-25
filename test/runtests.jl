using CyclingRouter
using Test

@testset "CyclingRouter.jl" begin
    include("grid_graph.jl")     # shared fixture for spatial/router tests
    include("geo_tests.jl")
    include("artifacts_tests.jl")
    include("osm_tests.jl")
    include("substrate_tests.jl")
    include("scenic_tests.jl")
    include("scenic_field_tests.jl")
    include("gpu_fields_tests.jl")
    include("graph_tests.jl")
    include("spatial_tests.jl")
    include("profiles_tests.jl")
    include("router_tests.jl")
    include("route_output_tests.jl")
    include("scenic_ingredients_tests.jl")
    include("serialize_tests.jl")
    include("runtime_tests.jl")
    include("cli_tests.jl")
    include("jobs_tests.jl")
    include("server_tests.jl")
end
