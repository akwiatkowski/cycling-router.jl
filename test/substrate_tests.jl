using CyclingRouter
using Test

@testset "substrate" begin
    @testset "rideable" begin
        @test rideable(Dict("highway" => "residential"))
        @test rideable(Dict("highway" => "track"))
        @test rideable(Dict("highway" => "path"))
        @test !rideable(Dict("highway" => "motorway"))
        @test !rideable(Dict("highway" => "trunk"))
        @test !rideable(Dict())                                   # no highway tag
        @test !rideable(Dict("highway" => "residential", "bicycle" => "no"))
        @test !rideable(Dict("highway" => "service", "access" => "private"))
        @test rideable(Dict("highway" => "service", "access" => "private", "bicycle" => "yes"))
    end

    @testset "surface_class — explicit surface wins" begin
        @test surface_class(Dict("highway" => "residential", "surface" => "asphalt")) == PAVED
        @test surface_class(Dict("highway" => "track", "surface" => "gravel")) == GRAVEL
        @test surface_class(Dict("highway" => "path", "surface" => "sand")) == HIKE
        # paved footway: surface branch overrides the footway→SINGLETRACK default
        @test surface_class(Dict("highway" => "footway", "surface" => "paving_stones")) == PAVED
    end

    @testset "surface_class — inferred from highway/tracktype" begin
        @test surface_class(Dict("highway" => "residential")) == PAVED
        @test surface_class(Dict("highway" => "primary")) == PAVED
        @test surface_class(Dict("highway" => "cycleway")) == PAVED
        @test surface_class(Dict("highway" => "track")) == GRAVEL
        @test surface_class(Dict("highway" => "track", "tracktype" => "grade1")) == GRAVEL
        @test surface_class(Dict("highway" => "track", "tracktype" => "grade5")) == HIKE
        @test surface_class(Dict("highway" => "path")) == SINGLETRACK
        @test surface_class(Dict("highway" => "bridleway")) == SINGLETRACK
        @test surface_class(Dict("highway" => "footway")) == SINGLETRACK
        @test surface_class(Dict("highway" => "steps")) == HIKE
    end

    @testset "surface_class — unknowns" begin
        @test surface_class(Dict("highway" => "elevator")) == UNKNOWN
        # unrecognized surface value falls through to highway inference
        @test surface_class(Dict("highway" => "residential", "surface" => "moon_dust")) == PAVED
    end
end
