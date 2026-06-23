using CyclingRouter
using Test

@testset "geo" begin
    @testset "Coord validation" begin
        @test CyclingRouter.Coord(52.4, 16.9) isa Coord
        @test Coord(-90, -180) isa Coord            # boundaries are inclusive
        @test Coord(90, 180) isa Coord
        @test_throws ArgumentError Coord(91, 0)     # latitude out of range
        @test_throws ArgumentError Coord(0, 181)    # longitude out of range
    end

    @testset "BBox validation" begin
        b = BBox(52.0, 16.0, 53.0, 17.0)
        @test b.min_lat == 52.0 && b.max_lon == 17.0
        @test_throws ArgumentError BBox(53.0, 16.0, 52.0, 17.0)  # min_lat !< max_lat
        @test_throws ArgumentError BBox(52.0, 17.0, 53.0, 16.0)  # min_lon !< max_lon
        @test_throws ArgumentError BBox(52.0, 16.0, 91.0, 17.0)  # corner out of range
    end

    @testset "contains" begin
        b = BBox(52.0, 16.0, 53.0, 17.0)
        @test CyclingRouter.contains(b, Coord(52.5, 16.5))
        @test CyclingRouter.contains(b, Coord(52.0, 16.0))       # on the edge → inside
        @test !CyclingRouter.contains(b, Coord(51.9, 16.5))
    end

    @testset "Region slug" begin
        @test slug(Region("Wielkopolska", BBox(52.0, 16.0, 53.0, 17.0))) == "wielkopolska"
        @test slug(Region("  Greater Poland! ", BBox(52.0, 16.0, 53.0, 17.0))) == "greater-poland"
        @test slug(Region("Łódź region", BBox(51.0, 19.0, 52.0, 20.0))) == "lodz-region"  # transliterated
        @test slug(Region("Małopolska", BBox(49.0, 19.0, 50.0, 20.0))) == "malopolska"     # ł → l
        @test_throws ArgumentError slug(Region("???", BBox(52.0, 16.0, 53.0, 17.0)))
    end
end
