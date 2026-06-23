using CyclingRouter
using Test

@testset "scenic features" begin
    @testset "nature_category classification" begin
        @test nature_category(Dict("waterway"=>"river")) == NAT_WATER_LINE
        @test nature_category(Dict("natural"=>"water")) == NAT_WATER_AREA
        @test nature_category(Dict("natural"=>"wetland")) == NAT_WETLAND
        @test nature_category(Dict("landuse"=>"forest")) == NAT_FOREST
        @test nature_category(Dict("natural"=>"wood")) == NAT_FOREST
        @test nature_category(Dict("landuse"=>"meadow")) == NAT_MEADOW
        @test nature_category(Dict("leisure"=>"park")) == NAT_MEADOW
        @test nature_category(Dict("natural"=>"scrub")) == NAT_SCRUB
        @test nature_category(Dict("landuse"=>"vineyard")) == NAT_ORCHARD
        @test nature_category(Dict("landuse"=>"industrial")) === nothing
        @test nature_category(Dict("highway"=>"residential")) === nothing
        @test is_water(NAT_WATER_LINE) && is_water(NAT_WATER_AREA)
        @test !is_water(NAT_FOREST)
    end

    @testset "busy_road_penalty & city penalty" begin
        @test busy_road_penalty(Dict("highway"=>"motorway")) == 2.0
        @test busy_road_penalty(Dict("highway"=>"primary")) == 1.5     # droga krajowa
        @test busy_road_penalty(Dict("highway"=>"secondary")) == 1.2   # wojewódzka
        @test busy_road_penalty(Dict("highway"=>"residential")) == 0.0
        @test CyclingRouter._city_penalty(Dict("place"=>"city")) == 2.0
        @test CyclingRouter._city_penalty(Dict("place"=>"town")) == 1.0
        @test CyclingRouter._city_penalty(Dict("place"=>"village")) == 0.0
    end

    @testset "parse_features keeps node tags; extracts categories/POIs/cities" begin
        opl = join([
            "n1 v1 dV c0 t i0 u T x16.900 y52.400",
            "n2 v1 dV c0 t i0 u T x16.901 y52.401",
            "n3 v1 dV c0 t i0 u T x16.902 y52.402",
            "n4 v1 dV c0 t i0 u Ttourism=viewpoint x16.910 y52.410",
            "n5 v1 dV c0 t i0 u Tplace=city,name=Pozna%C5%84 x16.930 y52.430",
            "w100 v1 dV c0 t i0 u Tlanduse=forest Nn1,n2,n3",
        ], "\n")
        parsed = parse_features(IOBuffer(opl))
        @test parsed.nodes[4].tags["tourism"] == "viewpoint"
        @test parsed.nodes[5].tags["place"] == "city"

        nodemap = Dict(n.id => n for n in parsed.nodes)
        nature = Tuple{NatureCategory,Coord}[]
        for w in parsed.ways
            cat = nature_category(w.tags)
            cat === nothing && continue
            for r in w.refs
                nd = nodemap[r]
                push!(nature, (cat, Coord(nd.lat, nd.lon)))
            end
        end
        @test length(nature) == 3 && all(c -> c[1] == NAT_FOREST, nature)

        scenic = ScenicPoint[]; cities = City[]
        for n in parsed.nodes
            w, _ = CyclingRouter._scenic_weight(n.tags); w > 0 && push!(scenic, ScenicPoint(Coord(n.lat,n.lon), w, ""))
            cp = CyclingRouter._city_penalty(n.tags); cp > 0 && push!(cities, City(Coord(n.lat,n.lon), cp))
        end
        @test length(scenic) == 1 && scenic[1].weight == 1.0
        @test length(cities) == 1 && cities[1].penalty == 2.0
    end
end
