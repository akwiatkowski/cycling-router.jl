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

    @testset "estimate uses seed when store is empty, calibrates when not" begin
        with_fake_pbf_rt() do pbf
            mktempdir() do root
                region = Region("Wielkopolska", BBox(51.7, 15.8, 53.7, 18.6))

                e_seed = estimate_build(root, region)
                @test !e_seed.calibrated
                @test e_seed.seconds > 0 && e_seed.bytes > 0
                @test e_seed.area_km2 ≈ area_km2(region.bbox)

                # seed estimate equals area × seed constants
                @test e_seed.bytes == round(Int, e_seed.area_km2 * CyclingRouter.SEED_BYTES_PER_KM2)

                # write a recorded actual: tiny area, known time/bytes → moves the calibration
                rec_region = Region("Recorded", BBox(52.0, 16.0, 52.1, 16.1))
                spec = graph_spec(rec_region; source_pbf = pbf)
                write_meta(root, spec; extra = Dict(
                    "area_km2" => 100.0, "build_seconds" => 50.0))
                # add a payload byte so dir_bytes > 0
                write(joinpath(CyclingRouter.artifact_dir(root, spec), "graph.bin"), "x"^1000)

                e_cal = estimate_build(root, region)
                @test e_cal.calibrated
                # calibrated s/km² = 50/100 = 0.5 → seconds = area × 0.5
                @test e_cal.seconds ≈ e_cal.area_km2 * 0.5 rtol=1e-6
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
