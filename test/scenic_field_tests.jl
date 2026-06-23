using CyclingRouter
using Test

@testset "scenic fields" begin
    bbox = BBox(52.0, 16.0, 52.05, 16.05)        # ~5.5×3.4 km
    A = Coord(52.005, 16.005)                     # a mosaic corner
    B = Coord(52.045, 16.045)                     # a monoculture corner

    @testset "diversity: mosaic > monoculture, water bonus" begin
        nature = [(NAT_FOREST, A), (NAT_WATER_AREA, A), (NAT_MEADOW, A),  # 3 categories + water at A
                  (NAT_FOREST, B)]                                       # forest only at B
        field = build_diversity_field(bbox, nature; cell_m=100.0, radius_m=800.0)
        @test scenic_score(field, A) > scenic_score(field, B)
        @test 0f0 <= scenic_score(field, B) <= 1f0
        # water bonus: same single forest with vs without an adjacent water feature
        f_dry = build_diversity_field(bbox, [(NAT_FOREST, A)]; cell_m=100.0)
        f_wet = build_diversity_field(bbox, [(NAT_FOREST, A), (NAT_WATER_LINE, A)]; cell_m=100.0)
        @test scenic_score(f_wet, A) > scenic_score(f_dry, A)
    end

    @testset "diversity: empty → zero" begin
        field = build_diversity_field(bbox, Tuple{NatureCategory,Coord}[]; cell_m=100.0)
        @test all(==(0f0), field.score)
    end

    @testset "quietness: near busy road / city is less quiet" begin
        busy = [(2.0, A)]                          # a motorway-class road at A
        qf = build_quietness_field(bbox, busy, City[]; cell_m=100.0, busy_decay_m=700.0)
        @test scenic_score(qf, A) < scenic_score(qf, B)     # A is right on the busy road
        @test scenic_score(qf, A) < 0.2f0

        cityf = build_quietness_field(bbox, Tuple{Float64,Coord}[], [City(B, 2.0)]; cell_m=100.0)
        @test scenic_score(cityf, B) < scenic_score(cityf, A)   # B is at the city
    end

    @testset "quietness: nothing busy → all quiet" begin
        qf = build_quietness_field(bbox, Tuple{Float64,Coord}[], City[]; cell_m=100.0)
        @test all(==(1f0), qf.score)
    end
end
