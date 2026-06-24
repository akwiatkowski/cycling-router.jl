using CyclingRouter
using Test

@testset "scenic ingredients" begin
    g = grid_graph(rows=6, cols=6, lat0=52.0, lon0=16.0, step=0.002)
    bbox = BBox(51.99, 15.99, 52.02, 16.02)
    # a forest+water mosaic patch covering the grid; one busy road for quietness
    ring(h) = CyclingRouter.Ring([(15.99,51.99),(16.02,51.99),(16.02,52.02),(15.99,52.02),(15.99,51.99)])
    blob = CyclingRouter.Poly([ring(0)])
    feat = NatureFeatures([(NAT_FOREST, blob), (NAT_WATER_AREA, blob)],
                          CyclingRouter.Ring[], Coord[], CyclingRouter.Poly[], CyclingRouter.Poly[], City[])
    divf = build_nature_field(bbox, feat; cell_m=100.0)
    qf = build_quietness_field(bbox, [(2.0, Coord(52.01, 16.01))], City[]; cell_m=100.0)
    tf = build_terrain_field(bbox; cell_m=100.0)   # no SRTM tile here → flat (zeros), fine

    @testset "per-edge ingredients in range, aligned to edges" begin
        ing = build_scenic_ingredients(g, divf, qf, tf)
        @test length(ing.diversity) == n_edges(g)
        @test length(ing.quiet) == n_edges(g)
        @test length(ing.terrain) == n_edges(g)
        @test all(0f0 .<= ing.diversity .<= 1f0)
        @test all(0f0 .<= ing.quiet .<= 1f0)
        @test all(0f0 .<= ing.terrain .<= 1f0)
    end

    @testset "serialize round-trip (mmap)" begin
        ing = build_scenic_ingredients(g, divf, qf, tf)
        mktempdir() do dir
            dims = write_scenic_files(dir, ing)
            @test dims["n_edges"] == n_edges(g)
            back = load_scenic_files(dir)
            @test back.diversity == ing.diversity
            @test back.quiet == ing.quiet
            @test back.terrain == ing.terrain
        end
    end
end
