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

    @testset "field raster JPEG round-trip (lossy, preview-only)" begin
        # A realistically-sized smooth raster. Real diversity rasters are millions of 25 m cells;
        # JpegTurbo's decoder rejects files ≤623 bytes, which only degenerate sub-km² grids hit.
        nlat, nlon = 128, 160
        score = Float32[clamp(0.5f0 * i / nlat + 0.5f0 * j / nlon, 0f0, 1f0)
                        for i in 1:nlat, j in 1:nlon]
        fld = CyclingRouter.DiversityField(49.0, 19.0, 0.0002, 0.0003, 25.0, nlat, nlon, score)
        mktempdir() do dir
            CyclingRouter._write_field(dir, "field_diversity.jpg", fld)
            path = joinpath(dir, "field_diversity.jpg")
            @test isfile(path)
            # lossy: must be well under the raw Float32 footprint
            @test filesize(path) < sizeof(score)

            # decode exactly as load_scenic_field does and check the column-major layout +
            # value fidelity. JPEG quantization is ≲1 grayscale level (~1/255).
            img = CyclingRouter.JpegTurbo.jpeg_decode(
                CyclingRouter.Gray{CyclingRouter.N0f8}, path)
            scores = vec(Float32.(reinterpret(CyclingRouter.N0f8, img)))
            @test length(scores) == nlat * nlon
            @test all(0f0 .<= scores .<= 1f0)
            maxerr = 0f0
            for j in 1:nlon, i in 1:nlat
                maxerr = max(maxerr, abs(scores[(j - 1) * nlat + i] - score[i, j]))
            end
            @test maxerr < 0.02
        end
    end
end
