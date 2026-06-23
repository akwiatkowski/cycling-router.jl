using CyclingRouter
using Test

@testset "scenic ingredients" begin
    g = grid_graph(rows=6, cols=6, lat0=52.0, lon0=16.0, step=0.002)
    bbox = BBox(51.99, 15.99, 52.02, 16.02)
    # diversity high in the SW, a quiet field with one busy road in the NE
    nature = [(NAT_FOREST, Coord(52.0, 16.0)), (NAT_WATER_AREA, Coord(52.0, 16.0)),
              (NAT_MEADOW, Coord(52.0, 16.0))]
    divf = build_diversity_field(bbox, nature; cell_m=100.0)
    qf = build_quietness_field(bbox, [(2.0, Coord(52.01, 16.01))], City[]; cell_m=100.0)

    @testset "per-edge ingredients in range, aligned to edges" begin
        ing = build_scenic_ingredients(g, divf, qf)
        @test length(ing.diversity) == n_edges(g)
        @test length(ing.quiet) == n_edges(g)
        @test all(0f0 .<= ing.diversity .<= 1f0)
        @test all(0f0 .<= ing.quiet .<= 1f0)
    end

    @testset "serialize round-trip (mmap)" begin
        ing = build_scenic_ingredients(g, divf, qf)
        mktempdir() do dir
            dims = write_scenic_files(dir, ing)
            @test dims["n_edges"] == n_edges(g)
            back = load_scenic_files(dir)
            @test back.diversity == ing.diversity
            @test back.quiet == ing.quiet
        end
    end
end
