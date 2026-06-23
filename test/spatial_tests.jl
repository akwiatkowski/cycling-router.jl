using CyclingRouter
using Test

# A small grid-shaped road network so there are many nodes spread over an area.
function grid_graph(; rows=8, cols=8, lat0=52.0, lon0=16.0, step=0.002)
    nodes = OSMNode[]
    id(r, c) = Int64((r-1)*cols + c)
    for r in 1:rows, c in 1:cols
        push!(nodes, OSMNode(id(r, c), lon0 + (c-1)*step, lat0 + (r-1)*step))
    end
    ways = OSMWay[]
    wid = 0
    for r in 1:rows, c in 1:cols-1            # horizontal segments
        wid += 1
        push!(ways, OSMWay(Int64(wid), [id(r, c), id(r, c+1)], Dict("highway"=>"residential")))
    end
    for r in 1:rows-1, c in 1:cols            # vertical segments
        wid += 1
        push!(ways, OSMWay(Int64(wid), [id(r, c), id(r+1, c)], Dict("highway"=>"residential")))
    end
    return build_graph(nodes, ways)
end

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
