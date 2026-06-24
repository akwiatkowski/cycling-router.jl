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
        @test nature_category(Dict("landuse"=>"vineyard")) == NAT_ORCHARD
        @test nature_category(Dict("landuse"=>"industrial")) === nothing
        @test is_water(NAT_WATER_AREA) && !is_water(NAT_FOREST)
    end

    @testset "park / national-park / landmark classifiers" begin
        @test is_park(Dict("leisure"=>"park"))
        @test !is_park(Dict("landuse"=>"forest"))
        @test is_national_park(Dict("boundary"=>"national_park"))
        @test is_national_park(Dict("leisure"=>"nature_reserve"))
        @test is_national_park(Dict("boundary"=>"protected_area"))
        @test !is_national_park(Dict("leisure"=>"park"))
        @test is_landmark(Dict("tourism"=>"viewpoint"))
        @test is_landmark(Dict("natural"=>"peak"))
        @test !is_landmark(Dict("amenity"=>"bench"))
    end

    @testset "busy-road & city penalties" begin
        @test busy_road_penalty(Dict("highway"=>"motorway")) == 2.0
        @test busy_road_penalty(Dict("highway"=>"primary")) == 1.5
        @test busy_road_penalty(Dict("highway"=>"secondary")) == 1.2
        @test busy_road_penalty(Dict("highway"=>"residential")) == 0.0
        @test CyclingRouter._city_penalty(Dict("place"=>"city")) == 2.0
        @test CyclingRouter._city_penalty(Dict("place"=>"town")) == 1.0
        @test CyclingRouter._city_penalty(Dict("place"=>"village")) == 0.0
    end
end
