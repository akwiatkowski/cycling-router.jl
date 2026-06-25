using CyclingRouter
using Test

hw(c) = UInt8(Int(c))
sf(c) = UInt8(Int(c))

@testset "profiles" begin
    @testset "edge_cost: road-class ranking / forbid" begin
        # 3rd-class (tertiary) paved is the road bike's ideal → cost == length
        @test edge_cost(PROFILE_ROAD, 100.0, hw(HW_TERTIARY), sf(PAVED)) == 100.0
        # road-class preference: 3rd < 4th < residential < 2nd < 1st
        @test edge_cost(PROFILE_ROAD, 100.0, hw(HW_TERTIARY), sf(PAVED)) <
              edge_cost(PROFILE_ROAD, 100.0, hw(HW_UNCLASSIFIED), sf(PAVED)) <
              edge_cost(PROFILE_ROAD, 100.0, hw(HW_RESIDENTIAL), sf(PAVED)) <
              edge_cost(PROFILE_ROAD, 100.0, hw(HW_SECONDARY), sf(PAVED)) <
              edge_cost(PROFILE_ROAD, 100.0, hw(HW_PRIMARY), sf(PAVED))
        # national road (1st) heavily penalized (×3.0)
        @test edge_cost(PROFILE_ROAD, 100.0, hw(HW_PRIMARY), sf(PAVED)) == 300.0
        # road bike forbids dirt: gravel/singletrack surfaces and tracks/paths/steps
        @test edge_cost(PROFILE_ROAD, 100.0, hw(HW_TERTIARY), sf(GRAVEL)) == Inf
        @test edge_cost(PROFILE_ROAD, 100.0, hw(HW_PATH), sf(SINGLETRACK)) == Inf
        @test edge_cost(PROFILE_ROAD, 100.0, hw(HW_TRACK), sf(PAVED)) == Inf
        @test edge_cost(PROFILE_ROAD, 100.0, hw(HW_STEPS), sf(PAVED)) == Inf
    end

    @testset "surface gradient: road → gravel → mtb → hike" begin
        tert_paved = (hw(HW_TERTIARY), sf(PAVED))
        grav_track = (hw(HW_TRACK), sf(GRAVEL))
        # road penalty on a paved 3rd-class road grows road < gravel < mtb < hike
        @test edge_cost(PROFILE_ROAD, 100.0, tert_paved...) <
              edge_cost(PROFILE_GRAVEL, 100.0, tert_paved...) <
              edge_cost(PROFILE_MTB, 100.0, tert_paved...) <
              edge_cost(PROFILE_HIKE, 100.0, tert_paved...)
        # road FORBIDS a gravel track; gravel tolerates it; mtb prefers it over gravel
        @test edge_cost(PROFILE_ROAD, 100.0, grav_track...) == Inf
        @test isfinite(edge_cost(PROFILE_GRAVEL, 100.0, grav_track...))
        @test edge_cost(PROFILE_MTB, 100.0, grav_track...) < edge_cost(PROFILE_GRAVEL, 100.0, grav_track...)
        # gravel road-class focus: 4th (unclassified) preferred over 3rd (tertiary)
        @test edge_cost(PROFILE_GRAVEL, 100.0, hw(HW_UNCLASSIFIED), sf(PAVED)) <
              edge_cost(PROFILE_GRAVEL, 100.0, hw(HW_TERTIARY), sf(PAVED))
        # mtb/hike: a gravel track beats a paved road; mtb welcomes singletrack at neutral cost
        @test edge_cost(PROFILE_MTB, 100.0, grav_track...) < edge_cost(PROFILE_MTB, 100.0, tert_paved...)
        @test edge_cost(PROFILE_HIKE, 100.0, grav_track...) < edge_cost(PROFILE_HIKE, 100.0, tert_paved...)
        @test edge_cost(PROFILE_MTB, 100.0, hw(HW_PATH), sf(SINGLETRACK)) == 100.0
    end

    @testset "profiles differ by riding style" begin
        # the SAME gravel track: cheap for gravel/mtb, expensive/forbidden for road
        len = 100.0
        gravel_track = (hw(HW_TRACK), sf(GRAVEL))
        @test edge_cost(PROFILE_GRAVEL, len, gravel_track...) < edge_cost(PROFILE_ROAD, len, gravel_track...)
        @test edge_cost(PROFILE_MTB, len, hw(HW_PATH), sf(SINGLETRACK)) < Inf      # mtb welcomes singletrack
        @test edge_cost(PROFILE_ROAD, len, hw(HW_PATH), sf(SINGLETRACK)) == Inf    # road forbids it
        # hike accepts dirt/steps cheaply
        @test edge_cost(PROFILE_HIKE, len, hw(HW_STEPS), sf(HIKE)) < Inf
    end

    @testset "invariant: every multiplier ≥ 1.0" begin
        for p in values(PROFILES)
            @test all(>=(1.0), values(p.hw))
            @test all(>=(1.0), values(p.surf))
            @test p.hw_default >= 1.0 && p.surf_default >= 1.0
        end
    end

    @testset "lookup" begin
        @test profile("road") === PROFILE_ROAD
        @test profile("GRAVEL") === PROFILE_GRAVEL    # case-insensitive
        @test_throws ArgumentError profile("unicycle")
    end
end
