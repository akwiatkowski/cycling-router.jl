using CyclingRouter
using Test
import JSON3

region_params() = Dict("name"=>"Poznań", "minlat"=>"52.30", "minlon"=>"16.78",
                       "maxlat"=>"52.50", "maxlon"=>"17.10")

# A manager whose build_fn is a stub; worker NOT started, so submitted jobs stay queued.
# The source PBF must exist on disk because ArtifactSpec reads its mtime → write a fake one.
function stub_mgr(root)
    pbf = joinpath(root, "fake.osm.pbf")
    write(pbf, "fake pbf for mtime")
    return JobManager(root, pbf; build_fn = (r, _report) -> (built=true, seconds=0.0, dir="d"))
end

@testset "server route dispatch" begin
    @testset "GET /data" begin
        mktempdir() do root
            mgr = stub_mgr(root)
            code, body = route(mgr, "GET", "/data", Dict{String,String}())
            @test code == 200
            @test JSON3.read(body).count == 0
        end
    end

    @testset "GET /estimate" begin
        mktempdir() do root
            mgr = stub_mgr(root)
            code, body = route(mgr, "GET", "/estimate", region_params())
            @test code == 200
            j = JSON3.read(body)
            @test j.seconds > 0 && j.bytes > 0 && j.calibrated == false
        end
    end

    @testset "GET /state (not built)" begin
        mktempdir() do root
            mgr = stub_mgr(root)
            code, body = route(mgr, "GET", "/state", region_params())
            @test code == 200
            @test JSON3.read(body).valid == false
        end
    end

    @testset "POST /jobs then GET /jobs/{id}" begin
        mktempdir() do root
            mgr = stub_mgr(root)
            code, body = route(mgr, "POST", "/jobs", region_params())
            @test code == 202
            id = JSON3.read(body).id
            @test id == 1

            code2, body2 = route(mgr, "GET", "/jobs/$id", Dict{String,String}())
            @test code2 == 200
            @test JSON3.read(body2).status == "queued"     # worker not started

            code3, body3 = route(mgr, "GET", "/jobs", Dict{String,String}())
            @test code3 == 200
            @test length(JSON3.read(body3)) == 1
        end
    end

    @testset "POST /route-job + GET /route-job/{id}" begin
        mktempdir() do root
            mgr = stub_mgr(root)
            rp = Dict("fromlat"=>"52.40","fromlon"=>"16.90","tolat"=>"52.45","tolon"=>"16.95",
                      "profile"=>"gravel","hilliness"=>"65","name"=>"A-B")
            code, body = route(mgr, "POST", "/route-job", rp)
            @test code == 202
            id = JSON3.read(body).id
            code2, body2 = route(mgr, "GET", "/route-job/$id", Dict{String,String}())
            @test code2 == 200 && JSON3.read(body2).status == "queued"
            # unknown profile → 400 (before enqueue)
            @test route(mgr, "POST", "/route-job", merge(rp, Dict("profile"=>"unicycle")))[1] == 400
            @test route(mgr, "GET", "/route-job/abc", Dict{String,String}())[1] == 400
        end
    end

    @testset "errors → 4xx, never a crash" begin
        mktempdir() do root
            mgr = stub_mgr(root)
            @test route(mgr, "GET", "/jobs/999", Dict{String,String}())[1] == 404
            @test route(mgr, "GET", "/jobs/abc", Dict{String,String}())[1] == 400
            @test route(mgr, "GET", "/nope", Dict{String,String}())[1] == 404
            # missing region params → caught → 400
            @test route(mgr, "GET", "/estimate", Dict("name"=>"x"))[1] == 400
        end
    end
end
