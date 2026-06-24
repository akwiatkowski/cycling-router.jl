using CyclingRouter
using Test

# a closed square polygon around (lon,lat), half-size h degrees → a one-ring Poly
poly(lon, lat, h) = CyclingRouter.Poly([CyclingRouter.Ring([
    (lon-h, lat-h), (lon+h, lat-h), (lon+h, lat+h), (lon-h, lat+h), (lon-h, lat-h)])])

const ALON, ALAT = 16.005, 52.005
nf(areas; lines=CyclingRouter.Ring[], lm=Coord[], parks=CyclingRouter.Poly[], nps=CyclingRouter.Poly[]) =
    NatureFeatures(areas, lines, lm, parks, nps, City[])

@testset "scenic fields" begin
    bbox = BBox(52.0, 16.0, 52.05, 16.05)
    at = Coord(ALAT, ALON)

    @testset "mosaic score interpolation" begin
        @test CyclingRouter._mosaic_score(0) == 0f0
        @test CyclingRouter._mosaic_score(1) ≈ 0.22f0
        @test CyclingRouter._mosaic_score(2) ≈ 0.43f0
        @test CyclingRouter._mosaic_score(3) ≈ 0.80f0
        @test CyclingRouter._mosaic_score(1.5) ≈ 0.325f0   # halfway between 0.22 and 0.43
        @test CyclingRouter._mosaic_score(9) ≈ 1.0f0       # saturates
    end

    @testset "polygon fill marks interior" begin
        occ = falses(120, 120)
        grid = CyclingRouter._grid_dims(bbox, 50.0)
        CyclingRouter._fill_polygon!(occ, poly(ALON, ALAT, 0.004), grid)
        i = CyclingRouter._cell_i(grid[1], grid[3], grid[5], ALAT)
        j = CyclingRouter._cell_j(grid[2], grid[4], grid[6], ALON)
        @test occ[i, j]                                    # centre filled
        @test !occ[1, 1]                                   # far corner empty
    end

    @testset "mosaic: N close types → anchor score" begin
        f1 = build_nature_field(bbox, nf([(NAT_FOREST, poly(ALON,ALAT,0.004))]); cell_m=50.0)
        f3 = build_nature_field(bbox, nf([(NAT_FOREST, poly(ALON,ALAT,0.004)),
                                          (NAT_WATER_AREA, poly(ALON,ALAT,0.004)),
                                          (NAT_MEADOW, poly(ALON,ALAT,0.004))]); cell_m=50.0)
        @test scenic_score(f1, at) ≈ 0.22f0 atol=0.03      # 1 type on spot
        @test scenic_score(f3, at) ≈ 0.80f0 atol=0.03      # 3 types on spot
        @test scenic_score(f3, at) > scenic_score(f1, at)
    end

    @testset "bonuses stack on the mosaic" begin
        base = build_nature_field(bbox, nf([(NAT_FOREST, poly(ALON,ALAT,0.004))]); cell_m=50.0)
        vp   = build_nature_field(bbox, nf([(NAT_FOREST, poly(ALON,ALAT,0.004))]; lm=[at]); cell_m=50.0)
        np   = build_nature_field(bbox, nf([(NAT_FOREST, poly(ALON,ALAT,0.004))]; nps=[poly(ALON,ALAT,0.004)]); cell_m=50.0)
        @test scenic_score(vp, at) ≈ 0.22f0 + 0.31f0 atol=0.04   # forest + viewpoint
        @test scenic_score(np, at) ≈ 0.22f0 + 0.18f0 atol=0.04   # forest + national park
        @test scenic_score(vp, at) > scenic_score(base, at)
    end

    @testset "empty → zero" begin
        f = build_nature_field(bbox, nf(Tuple{NatureCategory,CyclingRouter.Poly}[]); cell_m=50.0)
        @test all(==(0f0), f.score)
    end

    @testset "quietness: near busy road / city is less quiet" begin
        busy = [(2.0, at)]
        qf = build_quietness_field(bbox, busy, City[]; cell_m=100.0, busy_decay_m=700.0)
        @test scenic_score(qf, at) < scenic_score(qf, Coord(52.045, 16.045))
        cityf = build_quietness_field(bbox, Tuple{Float64,Coord}[], [City(Coord(52.045,16.045), 2.0)]; cell_m=100.0)
        @test scenic_score(cityf, Coord(52.045,16.045)) < scenic_score(cityf, at)
    end

    @testset "quietness: nothing busy → all quiet" begin
        qf = build_quietness_field(bbox, Tuple{Float64,Coord}[], City[]; cell_m=100.0)
        @test all(==(1f0), qf.score)
    end

    @testset "terrain: slope from elevation, capped at 10%" begin
        b = BBox(0.1, 0.1, 0.3, 0.3)
        flat = build_terrain_field(b; cell_m=100.0, elev=(lat,lon)->0.0, smooth=false)
        @test flat isa TerrainField && all(==(0f0), flat.score)
        # constant 5% slope northward: 5566 m per degree lat ⇒ 5566/111320 ≈ 0.05 rise/run
        five = build_terrain_field(b; cell_m=100.0, elev=(lat,lon)->5566.0*lat, smooth=false)
        @test isapprox(five.score[div(five.nlat,2), div(five.nlon,2)], 0.5f0; atol=0.03)  # 5%/10% cap
        steep = build_terrain_field(b; cell_m=100.0, elev=(lat,lon)->50000.0*lat, smooth=false)
        @test maximum(steep.score) == 1f0                                                  # capped at 10%
    end

    @testset "elevation reads a real SRTM tile when present" begin
        if isfile(joinpath(CyclingRouter.srtm_dir(), "N52E016.hgt.gz"))
            @test 0 < elevation_at(52.4, 16.9) < 400      # Poznań ≈ 75 m
        else
            @test elevation_at(52.4, 16.9) == 0.0          # graceful when absent
        end
    end
end
