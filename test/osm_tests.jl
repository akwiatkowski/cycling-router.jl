using CyclingRouter
using Test

# Real lines captured from `osmium cat -f opl` on a Poznań extract (see Phase 2 notes).
const NODE_LINE = "n29832519 v17 dV c0 t2015-04-18T17:19:39Z i0 u T x16.8999333 y52.3951638"
const WAY_LINE = "w4694498 v26 dV c0 t2024-10-12T09:56:06Z i0 u Tbicycle=yes,highway=residential,lanes=1,lit=yes,maxspeed=30,name=Józefa%20%Łukaszewicza,oneway=yes,oneway:bicycle=no,surface=asphalt,wikidata=Q9365413,wikipedia=pl:Ulica%20%Józefa%20%Łukaszewicza%20%w%20%Poznaniu Nn29832524,n6616465084,n10785133506,n10785133509,n2949461931,n364655355"

@testset "osm" begin
    @testset "opl_decode (%<hex>% scheme)" begin
        @test CyclingRouter.opl_decode("Józefa%20%Łukaszewicza") == "Józefa Łukaszewicza"
        @test CyclingRouter.opl_decode("pl:Ulica%20%Józefa%20%w%20%Poznaniu") == "pl:Ulica Józefa w Poznaniu"
        @test CyclingRouter.opl_decode("a%2C%b") == "a,b"        # escaped comma
        @test CyclingRouter.opl_decode("k%3D%v") == "k=v"        # escaped equals
        @test CyclingRouter.opl_decode("nothing-here") == "nothing-here"  # fast path
    end

    @testset "parse_noderefs" begin
        @test CyclingRouter.parse_noderefs("n29832524,n6616465084,n364655355") ==
              [29832524, 6616465084, 364655355]
        @test CyclingRouter.parse_noderefs("") == Int64[]
    end

    @testset "parse_tags" begin
        # body of the WAY_LINE T column (separators inside values are escaped, so safe to split)
        body = "bicycle=yes,highway=residential,name=Józefa%20%Łukaszewicza,oneway:bicycle=no,surface=asphalt"
        tags = CyclingRouter.parse_tags(body)
        @test tags["highway"] == "residential"
        @test tags["bicycle"] == "yes"
        @test tags["surface"] == "asphalt"
        @test tags["name"] == "Józefa Łukaszewicza"          # decoded
        @test tags["oneway:bicycle"] == "no"                  # ':' in key preserved
        @test isempty(CyclingRouter.parse_tags(""))
    end

    @testset "parse_opl (node + way)" begin
        io = IOBuffer(NODE_LINE * "\n" * WAY_LINE * "\n")
        parsed = parse_opl(io)
        @test length(parsed.nodes) == 1
        @test length(parsed.ways) == 1

        n = parsed.nodes[1]
        @test n.id == 29832519
        @test n.lon ≈ 16.8999333
        @test n.lat ≈ 52.3951638

        w = parsed.ways[1]
        @test w.id == 4694498
        @test w.refs == [29832524, 6616465084, 10785133506, 10785133509, 2949461931, 364655355]
        @test w.tags["highway"] == "residential"
        @test w.tags["maxspeed"] == "30"
        @test w.tags["name"] == "Józefa Łukaszewicza"
    end

    @testset "parse_opl ignores relations and blank lines" begin
        io = IOBuffer("r123 v1 dV c0 t i0 u Ttype=route Mn1,w2\n\n" * NODE_LINE * "\n")
        parsed = parse_opl(io)
        @test length(parsed.nodes) == 1
        @test isempty(parsed.ways)
    end
end
