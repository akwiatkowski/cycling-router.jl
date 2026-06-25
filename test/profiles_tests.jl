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

    @testset "gravel/mtb prefer ground over tarmac" begin
        # a gravel track beats an equal-length paved road for both off-road profiles
        @test edge_cost(PROFILE_GRAVEL, 100.0, hw(HW_TRACK), sf(GRAVEL)) <
              edge_cost(PROFILE_GRAVEL, 100.0, hw(HW_TERTIARY), sf(PAVED))
        @test edge_cost(PROFILE_MTB, 100.0, hw(HW_TRACK), sf(GRAVEL)) <
              edge_cost(PROFILE_MTB, 100.0, hw(HW_TERTIARY), sf(PAVED))
        @test edge_cost(PROFILE_MTB, 100.0, hw(HW_PATH), sf(SINGLETRACK)) == 100.0   # mtb: singletrack ideal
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
