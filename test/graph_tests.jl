using CyclingRouter
using Test

# Build a straight chain of nodes at a fixed latitude, lon stepping by `step` degrees.
chain_nodes(ids; lat=52.0, lon0=16.0, step=0.001) =
    [OSMNode(Int64(id), lon0 + (k-1)*step, lat) for (k, id) in enumerate(ids)]

way(id, refs; tags=Dict("highway"=>"residential")) =
    OSMWay(Int64(id), Int64.(refs), Dict{String,String}(tags))

@testset "graph" begin
    @testset "highway_class & edge_directions" begin
        @test highway_class(Dict("highway"=>"primary")) == HW_PRIMARY
        @test highway_class(Dict("highway"=>"secondary_link")) == HW_SECONDARY
        @test highway_class(Dict("highway"=>"track")) == HW_TRACK
        @test highway_class(Dict("highway"=>"weird")) == HW_OTHER

        @test edge_directions(Dict("highway"=>"residential")) == (true, true)
        @test edge_directions(Dict("oneway"=>"yes")) == (true, false)
        @test edge_directions(Dict("oneway"=>"-1")) == (false, true)
        @test edge_directions(Dict("oneway"=>"yes", "oneway:bicycle"=>"no")) == (true, true)
    end

    @testset "contraction: degree-2 chain collapses to one edge pair" begin
        nodes = chain_nodes(1:5)
        ways = [way(1, 1:5)]              # 5 shape points, interior nodes are degree-2
        g = build_graph(nodes, ways)
        @test g.n_nodes == 2             # only endpoints 1 and 5 survive
        @test n_edges(g) == 2            # bidirectional residential → fwd + bwd
        # geometry deduped: ONE segment shared by both directed edges, opposite reversal
        @test g.n_segs == 1
        @test g.seg_offsets[2] - g.seg_offsets[1] == 5   # full 5-point polyline, stored once
        @test g.geom_seg[1] == g.geom_seg[2]
        @test g.geom_rev[1] != g.geom_rev[2]
        @test length(edge_geometry(g, 1)) == 5
        @test reverse(edge_geometry(g, 1)) == edge_geometry(g, 2)   # fwd is bwd reversed
        # length matches the haversine sum over the original points
        expected = sum(haversine(nodes[k].lat, nodes[k].lon, nodes[k+1].lat, nodes[k+1].lon)
                       for k in 1:4)
        @test g.length_m[1] ≈ Float32(expected)
        @test g.length_m[1] == g.length_m[2]   # symmetric
    end

    @testset "shared node becomes a junction" begin
        nodes = chain_nodes(1:5)
        ways = [way(1, 1:3), way(2, 3:5)]   # share node 3
        g = build_graph(nodes, ways)
        @test g.n_nodes == 3                # 1, 3, 5 are junctions
        @test n_edges(g) == 4               # two ways × bidirectional
    end

    @testset "oneway produces a single directed edge" begin
        nodes = chain_nodes(1:3)
        g = build_graph(nodes, [way(1, 1:3; tags=Dict("highway"=>"residential", "oneway"=>"yes"))])
        @test g.n_nodes == 2
        @test n_edges(g) == 1               # forward only
    end

    @testset "ingredients are stored per edge" begin
        nodes = chain_nodes(1:3)
        g = build_graph(nodes, [way(1, 1:3; tags=Dict("highway"=>"primary", "surface"=>"gravel"))])
        @test HighwayClass(Int(g.hwclass[1])) == HW_PRIMARY
        @test SurfaceClass(Int(g.surface[1])) == GRAVEL
    end

    @testset "largest connected component is kept" begin
        # component A: nodes 1-2-3 (two ways sharing node 2) → 3 junctions
        # component B: isolated way 10-11 → 2 junctions, far away
        nodes = vcat(chain_nodes(1:3), chain_nodes([10, 11]; lon0=18.0))
        ways = [way(1, 1:2), way(2, 2:3), way(3, 10:11)]
        g = build_graph(nodes, ways)
        @test g.n_nodes == 3                # component B dropped
    end

    @testset "shortest_path_length smoke" begin
        nodes = chain_nodes(1:5)
        g = build_graph(nodes, [way(1, 1:5)])
        a = nearest_node(g, Coord(52.0, 16.0))
        b = nearest_node(g, Coord(52.0, 16.004))
        @test a != b
        d = shortest_path_length(g, a, b)
        @test isfinite(d) && d > 0
        # unreachable node pair → Inf
        @test shortest_path_length(g, a, a) == 0f0
    end
end
