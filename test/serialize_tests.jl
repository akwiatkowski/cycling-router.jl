using CyclingRouter
using Test

with_fake_pbf_ser(f) = mktempdir() do dir
    pbf = joinpath(dir, "poland-latest.osm.pbf")
    write(pbf, "fake pbf for mtime/basename")
    f(pbf)
end

@testset "serialize" begin
    @testset "round-trip: build → save → mmap-load → identical" begin
        with_fake_pbf_ser() do pbf
            mktempdir() do root
                nodes = [OSMNode(Int64(id), 16.0 + (k-1)*0.001, 52.0) for (k, id) in enumerate(1:5)]
                ways = [OSMWay(Int64(1), Int64.(collect(1:5)),
                               Dict("highway"=>"primary", "surface"=>"gravel"))]
                g = build_graph(nodes, ways)
                spec = ArtifactSpec(Region("ser-test", BBox(51.9, 15.9, 52.1, 16.1)), :graph;
                                    source_pbf=pbf, osmium_filter="highway-v1")

                r1 = save_graph(root, spec, g)
                @test r1.built
                r2 = save_graph(root, spec, g)
                @test !r2.built                       # cache hit — not re-rendered

                g2 = load_graph(root, spec)
                # every array survives the round-trip byte-for-byte
                @test g2.n_nodes == g.n_nodes
                @test n_edges(g2) == n_edges(g)
                @test g2.n_segs == g.n_segs
                @test g2.lat == g.lat && g2.lon == g.lon
                @test g2.offsets == g.offsets && g2.targets == g.targets
                @test g2.length_m == g.length_m
                @test g2.hwclass == g.hwclass && g2.surface == g.surface
                @test g2.geom_seg == g.geom_seg && g2.geom_rev == g.geom_rev
                @test g2.seg_offsets == g.seg_offsets
                @test g2.seg_lat == g.seg_lat && g2.seg_lon == g.seg_lon

                # ingredients and geometry reconstruct correctly after reload
                @test HighwayClass(Int(g2.hwclass[1])) == HW_PRIMARY
                @test SurfaceClass(Int(g2.surface[1])) == GRAVEL
                @test edge_geometry(g2, 1) == edge_geometry(g, 1)

                # routing identical on the reloaded graph
                a = nearest_node(g2, Coord(52.0, 16.0))
                b = nearest_node(g2, Coord(52.0, 16.004))
                @test shortest_path_length(g2, a, b) == shortest_path_length(g, a, b)

                # meta records dims + the topology/geometry split
                meta = read_meta(joinpath(r1.dir, "meta.json"))
                @test meta.graph_format == GRAPH_FORMAT_VERSION
                @test meta.n_nodes == g.n_nodes
                @test meta.n_edges == n_edges(g)
                @test meta.topology_bytes > 0 && meta.geometry_bytes > 0
            end
        end
    end
end
