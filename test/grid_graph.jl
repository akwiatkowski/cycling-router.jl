using CyclingRouter

# Shared test fixture: a rows×cols lattice of residential nodes wired into a grid network.
# Used by spatial and router tests (many nodes spread over an area).
function grid_graph(; rows=8, cols=8, lat0=52.0, lon0=16.0, step=0.002)
    nodes = OSMNode[]
    gid(r, c) = Int64((r-1)*cols + c)
    for r in 1:rows, c in 1:cols
        push!(nodes, OSMNode(gid(r, c), lon0 + (c-1)*step, lat0 + (r-1)*step))
    end
    ways = OSMWay[]
    wid = 0
    for r in 1:rows, c in 1:cols-1            # horizontal segments
        wid += 1
        push!(ways, OSMWay(Int64(wid), [gid(r, c), gid(r, c+1)], Dict("highway"=>"residential")))
    end
    for r in 1:rows-1, c in 1:cols            # vertical segments
        wid += 1
        push!(ways, OSMWay(Int64(wid), [gid(r, c), gid(r+1, c)], Dict("highway"=>"residential")))
    end
    return build_graph(nodes, ways)
end
