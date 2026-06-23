using CyclingRouter
using Test

@testset "scenic features" begin
    @testset "is_nature_area" begin
        @test is_nature_area(Dict("landuse"=>"forest"))
        @test is_nature_area(Dict("natural"=>"water"))
        @test is_nature_area(Dict("leisure"=>"park"))
        @test is_nature_area(Dict("waterway"=>"river"))
        @test !is_nature_area(Dict("landuse"=>"industrial"))
        @test !is_nature_area(Dict("highway"=>"residential"))
    end

    @testset "parse_features keeps node tags + extracts nature/scenic" begin
        opl = join([
            "n1 v1 dV c0 t i0 u T x16.900 y52.400",
            "n2 v1 dV c0 t i0 u T x16.901 y52.401",
            "n3 v1 dV c0 t i0 u T x16.902 y52.402",
            "n4 v1 dV c0 t i0 u Ttourism=viewpoint,name=Wzg%C3%B3rze x16.910 y52.410",
            "n5 v1 dV c0 t i0 u Tnatural=peak x16.920 y52.420",
            "n6 v1 dV c0 t i0 u Tamenity=bench x16.930 y52.430",
            "w100 v1 dV c0 t i0 u Tlanduse=forest Nn1,n2,n3",
        ], "\n")
        parsed = parse_features(IOBuffer(opl))
        @test length(parsed.nodes) == 6
        @test length(parsed.ways) == 1
        # node tags are retained (routing parser would drop these)
        vp = parsed.nodes[4]
        @test vp.tags["tourism"] == "viewpoint"

        # build nature points from the forest way's vertices + scenic points from POIs
        nodemap = Dict(n.id => n for n in parsed.nodes)
        nature = Coord[]
        for w in parsed.ways
            is_nature_area(w.tags) || continue
            for r in w.refs
                nd = nodemap[r]
                push!(nature, Coord(nd.lat, nd.lon))
            end
        end
        @test length(nature) == 3                       # forest has 3 vertices
        @test nature[1] == Coord(52.400, 16.900)

        scenic = ScenicPoint[]
        for n in parsed.nodes
            w, kind = CyclingRouter._scenic_weight(n.tags)
            w > 0 && push!(scenic, ScenicPoint(Coord(n.lat, n.lon), w, kind))
        end
        @test length(scenic) == 2                        # viewpoint + peak (bench excluded)
        @test Set(p.kind for p in scenic) == Set(["viewpoint", "peak"])
        @test all(p.weight == 1.0 for p in scenic)
    end
end
