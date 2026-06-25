using CyclingRouter
using Test

with_fake_pbf_rt(f) = mktempdir() do dir
    pbf = joinpath(dir, "poland-latest.osm.pbf")
    write(pbf, "fake pbf")
    f(pbf)
end

@testset "runtime" begin
    @testset "area_km2" begin
        # 1°×1° box centered on the equator (midlat 0 → cos=1) ≈ 111.32² ≈ 12 392 km²
        @test area_km2(BBox(-0.5, -0.5, 0.5, 0.5)) ≈ 111.32^2 rtol=1e-6
        # Poznań test box is roughly 480–500 km²
        @test 450 < area_km2(BBox(52.30, 16.78, 52.50, 17.10)) < 520
        # longitude shrinks with latitude → same degree-span is smaller area up north
        @test area_km2(BBox(52.0, 16.0, 53.0, 17.0)) < area_km2(BBox(0.0, 16.0, 1.0, 17.0))
    end

    @testset "format helpers" begin
        @test format_bytes(512) == "512 B"
        @test format_bytes(1536) == "1.5 KB"
        @test endswith(format_bytes(15_200_000), "MB")
        @test format_duration(2.34) == "2.3 s"
        @test endswith(format_duration(200), "min")
        @test endswith(format_duration(7200), "h")
    end

    @testset "estimate: fixed+linear time, area-linear bytes (calibrates on actuals)" begin
        with_fake_pbf_rt() do pbf
            mktempdir() do root
                region = Region("Wielkopolska", BBox(51.7, 15.8, 53.7, 18.6))

                e = estimate_build(root, region)
                @test !e.calibrated                              # empty store → seed bytes
                @test e.area_km2 ≈ area_km2(region.bbox)
                @test e.seconds ≈ CyclingRouter.GRAPH_FIXED_S + e.area_km2 * CyclingRouter.GRAPH_RATE_S_PER_KM2
                @test e.bytes == round(Int, e.area_km2 * CyclingRouter.SEED_BYTES_PER_KM2)

                # a recorded graph artifact → the bytes estimate calibrates
                rec = Region("Recorded", BBox(52.0, 16.0, 52.1, 16.1))
                spec = graph_spec(rec; source_pbf = pbf)
                write_meta(root, spec; extra = Dict("area_km2" => 100.0, "build_seconds" => 50.0))
                write(joinpath(CyclingRouter.artifact_dir(root, spec), "graph.bin"), "x"^1000)
                @test estimate_build(root, region).calibrated

                f = estimate_full(root, region)
                @test f.total_seconds ≈ f.graph_seconds + f.scenic_seconds   # build doesn't block on DTM download
                @test f.scenic_seconds > f.graph_seconds         # scenic carries the larger fixed cost
                @test f.dtm_cached isa Bool                       # flags terrain source (GUGiK cached vs SRTM)
            end
        end
    end

    @testset "data_on_disk inventories the store" begin
        with_fake_pbf_rt() do pbf
            mktempdir() do root
                @test data_on_disk(root).count == 0
                @test data_on_disk(root).bytes == 0
                for name in ("A", "B")
                    spec = graph_spec(Region(name, BBox(52.0, 16.0, 52.5, 16.5)); source_pbf = pbf)
                    write_meta(root, spec)
                    write(joinpath(CyclingRouter.artifact_dir(root, spec), "graph.bin"), "data")
                end
                d = data_on_disk(root)
                @test d.count == 2
                @test d.bytes > 0
            end
        end
    end

    @testset "snap + containment reuse" begin
        # canonical_region: snap a viewport outward to the grid + pad; nearby views collapse to one
        v = Region("preview", BBox(52.012, 16.034, 52.041, 16.078))
        c = canonical_region(v)
        @test c.bbox.min_lat ≤ 52.012 && c.bbox.max_lat ≥ 52.041
        @test c.bbox.min_lon ≤ 16.034 && c.bbox.max_lon ≥ 16.078
        @test canonical_region(Region("preview", BBox(52.018, 16.041, 52.039, 16.071))).bbox == c.bbox

        with_fake_pbf_rt() do pbf
            mktempdir() do root
                # empty store → resolve falls back to the canonical region (not reused)
                r0 = resolve_region(root, v; source_pbf = pbf)
                @test r0.reused == false && r0.region.bbox == c.bbox

                # plant a built graph artifact covering a wide area → an inside view reuses it
                write_meta(root, graph_spec(Region("big", BBox(52.0, 16.0, 52.5, 16.6)); source_pbf = pbf))
                inside = resolve_region(root, Region("preview", BBox(52.1, 16.1, 52.2, 16.2)); source_pbf = pbf)
                @test inside.reused == true && inside.region.name == "big"
                @test find_covering_region(root, BBox(60.0, 16.1, 60.1, 16.2); source_pbf = pbf) === nothing  # outside
                @test resolve_region(root, Region("preview", BBox(52.1, 16.1, 52.2, 16.2));
                                     source_pbf = "/x/other.pbf").reused == false                            # other PBF
            end
        end
    end

    @testset "region_state reflects presence" begin
        with_fake_pbf_rt() do pbf
            mktempdir() do root
                region = Region("Statetest", BBox(52.0, 16.0, 52.5, 16.5))
                @test !region_state(root, region; source_pbf = pbf).valid
                write_meta(root, graph_spec(region; source_pbf = pbf))
                @test region_state(root, region; source_pbf = pbf).valid
            end
        end
    end
end
