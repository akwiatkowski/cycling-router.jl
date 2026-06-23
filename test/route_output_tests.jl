using CyclingRouter
using Test

const NEUTRAL_RO = Profile("neutral", Dict{CyclingRouter.HighwayClass,Float64}(),
                           Dict{CyclingRouter.SurfaceClass,Float64}(), 1.0, 1.0)

@testset "route_output" begin
    g = grid_graph(rows=6, cols=6)
    idx = build_grid_index(g; cell_m=150.0)

    @testset "materialize: geometry stitched, endpoints correct, no seam dupes" begin
        path = astar(g, NEUTRAL_RO, 1, g.n_nodes)
        r = materialize_route(g, path, "neutral")
        @test !isempty(r.coords)
        @test r.coords[1] == nodecoord(g, 1)
        @test r.coords[end] == nodecoord(g, g.n_nodes)
        # no two consecutive points identical (the shared junction is dropped at each seam)
        @test all(r.coords[k] != r.coords[k+1] for k in 1:length(r.coords)-1)
        # in this contraction-free grid, points = edges + 1
        @test length(r.coords) == length(path.edges) + 1
    end

    @testset "surface breakdown sums to length" begin
        r = find_route(g, idx, NEUTRAL_RO, nodecoord(g, 1), nodecoord(g, g.n_nodes))
        @test r !== nothing
        @test sum(values(r.surface_m)) ≈ r.length_m
        @test haskey(r.surface_m, PAVED)          # the grid is all residential/paved
    end

    @testset "GPX output" begin
        r = find_route(g, idx, NEUTRAL_RO, nodecoord(g, 1), nodecoord(g, g.n_nodes))
        gpx = to_gpx(r; name="Test & Route")
        @test occursin("<?xml", gpx)
        @test occursin("<gpx", gpx) && occursin("</gpx>", gpx)
        @test occursin("Test &amp; Route", gpx)   # XML-escaped
        @test count("<trkpt ", gpx) == length(r.coords)
        # round-trips to a file
        mktempdir() do d
            f = write_gpx(joinpath(d, "r.gpx"), r)
            @test isfile(f) && occursin("<trkpt", read(f, String))
        end
    end
end
