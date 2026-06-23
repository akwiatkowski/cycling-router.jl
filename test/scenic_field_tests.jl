using CyclingRouter
using Test

@testset "scenic field" begin
    bbox = BBox(52.0, 16.0, 52.05, 16.05)   # ~5.5×3.4 km

    @testset "nature proximity decays with distance" begin
        # one nature cluster near the SW corner, no POIs
        nature = [Coord(52.005, 16.005), Coord(52.0051, 16.0051)]
        field = build_scenic_field(bbox, nature, ScenicPoint[]; cell_m=100.0, nature_decay_m=200.0)
        near = scenic_score(field, Coord(52.005, 16.005))
        far  = scenic_score(field, Coord(52.045, 16.045))
        @test near > 0.7          # on the greenery → ~nature_w
        @test far < 0.1           # far corner → ~0
        @test near > far
        @test all(0f0 .<= field.score .<= 1f0)
    end

    @testset "scenic POI adds a bonus" begin
        nature = [Coord(52.005, 16.005)]
        no_poi = build_scenic_field(bbox, nature, ScenicPoint[]; cell_m=100.0)
        with_poi = build_scenic_field(bbox, nature,
            [ScenicPoint(Coord(52.040, 16.040), 1.0, "viewpoint")]; cell_m=100.0, poi_decay_m=600.0)
        # at the viewpoint, the POI version scores higher than the bare nature field
        @test scenic_score(with_poi, Coord(52.040, 16.040)) > scenic_score(no_poi, Coord(52.040, 16.040))
    end

    @testset "empty features → negligible score everywhere" begin
        field = build_scenic_field(bbox, Coord[], ScenicPoint[]; cell_m=100.0)
        @test all(<(1f-6), field.score)        # no nature anywhere → decays to ~0
        @test scenic_score(field, Coord(52.02, 16.02)) < 1f-6
    end
end
