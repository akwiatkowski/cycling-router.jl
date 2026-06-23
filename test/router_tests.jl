using CyclingRouter
using Test

# neutral profile: cost == length (cross-check against the Dijkstra smoke)
const NEUTRAL = Profile("neutral", Dict{CyclingRouter.HighwayClass,Float64}(),
                        Dict{CyclingRouter.SurfaceClass,Float64}(), 1.0, 1.0)

@testset "router" begin
    g = grid_graph(rows=8, cols=8)

    @testset "finds a path; nodes are connected" begin
        r = astar(g, NEUTRAL, 1, g.n_nodes)
        @test r !== nothing
        @test r.nodes[1] == 1 && r.nodes[end] == g.n_nodes
        @test length(r.edges) == length(r.nodes) - 1
        @test r.cost > 0 && r.length_m > 0
        # each consecutive node pair is joined by the recorded edge
        for (k, e) in enumerate(r.edges)
            @test g.targets[e] == r.nodes[k+1]
            @test g.offsets[r.nodes[k]] <= e < g.offsets[r.nodes[k]+1]
        end
    end

    @testset "neutral A* cost == Dijkstra shortest length" begin
        r = astar(g, NEUTRAL, 1, g.n_nodes)
        @test r.cost ≈ shortest_path_length(g, 1, g.n_nodes)
        @test r.cost ≈ r.length_m                     # neutral → cost is pure length
    end

    @testset "src == dst is trivial" begin
        r = astar(g, NEUTRAL, 5, 5)
        @test r.nodes == [5] && isempty(r.edges) && r.cost == 0.0
    end

    @testset "penalty lengthens cost but path still found" begin
        # a profile that penalizes residential heavily still routes (just costs more)
        pen = Profile("pen", Dict(HW_RESIDENTIAL => 5.0), Dict{CyclingRouter.SurfaceClass,Float64}(), 1.0, 1.0)
        r = astar(g, pen, 1, g.n_nodes)
        @test r !== nothing
        @test r.cost ≈ 5 * shortest_path_length(g, 1, g.n_nodes)
    end

    @testset "forbidding the only surface ⇒ no route" begin
        # the grid is all residential/paved; forbid PAVED → nothing reachable
        forbid = Profile("forbid", Dict{CyclingRouter.HighwayClass,Float64}(),
                         Dict(PAVED => Inf), 1.0, 1.0)
        @test astar(g, forbid, 1, g.n_nodes) === nothing
    end

    @testset "find_path snaps coordinates" begin
        idx = build_grid_index(g; cell_m=150.0)
        a = nodecoord(g, 1); b = nodecoord(g, g.n_nodes)
        r = find_path(g, idx, NEUTRAL, a, b)
        @test r !== nothing && r.nodes[1] == 1 && r.nodes[end] == g.n_nodes
    end
end
