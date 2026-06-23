using CyclingRouter
using Test

@testset "spatial" begin
    g = grid_graph()
    idx = build_grid_index(g; cell_m = 150.0)

    @testset "snap matches brute-force nearest_node" begin
        # deterministic sweep of query points across (and slightly past) the grid
        for a in 0:11, b in 0:11
            c = Coord(51.999 + a*0.0013, 15.999 + b*0.0013)
            @test snap(g, idx, c) == nearest_node(g, c)
        end
    end

    @testset "queries outside the bbox still snap to the closest node" begin
        @test snap(g, idx, Coord(51.5, 15.5)) == nearest_node(g, Coord(51.5, 15.5))
        @test snap(g, idx, Coord(53.0, 17.0)) == nearest_node(g, Coord(53.0, 17.0))
    end

    @testset "exact node hit" begin
        c = nodecoord(g, 5)
        @test snap(g, idx, c) == 5
    end

    @testset "empty graph rejected" begin
        empty_g = build_graph(OSMNode[], OSMWay[])
        @test_throws ArgumentError build_grid_index(empty_g)
    end
end
