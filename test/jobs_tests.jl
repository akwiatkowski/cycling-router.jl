using CyclingRouter
using Test

@testset "jobs" begin
    @testset "queue drains; multiple tasks run to completion in order" begin
        done = Int[]
        mgr = JobManager("/tmp/store", "/tmp/pbf";
                         build_fn = (payload, _report) -> (push!(done, payload); (built=true, seconds=0.0, dir="d$payload")))
        start!(mgr)
        ids = [submit!(mgr, k; label="task-$k") for k in 1:5]
        @test await_idle(mgr; timeout=10)
        @test done == collect(1:5)                          # single worker → submission order
        @test all(job_status(mgr, i).status == JOB_DONE for i in ids)
        @test job_status(mgr, ids[1]).result.dir == "d1"
    end

    @testset "a throwing job is marked FAILED, others still run" begin
        mgr = JobManager("/tmp/store", "/tmp/pbf";
                         build_fn = (payload, _report) -> payload == :boom ? error("kaboom") : (built=true, seconds=0.0, dir="ok"))
        start!(mgr)
        good1 = submit!(mgr, :ok)
        bad = submit!(mgr, :boom)
        good2 = submit!(mgr, :ok)
        @test await_idle(mgr; timeout=10)
        @test job_status(mgr, good1).status == JOB_DONE
        @test job_status(mgr, good2).status == JOB_DONE      # failure didn't stall the queue
        bj = job_status(mgr, bad)
        @test bj.status == JOB_FAILED
        @test occursin("kaboom", bj.error)
    end

    @testset "submit returns immediately (async)" begin
        mgr = JobManager("/tmp/store", "/tmp/pbf"; build_fn = (_, _r) -> (sleep(0.05); (built=true, seconds=0.05, dir="x")))
        start!(mgr)
        id = submit!(mgr, :x)
        # not started worker yields, but the call returned without waiting for the 50ms build
        st = job_status(mgr, id).status
        @test st in (JOB_QUEUED, JOB_RUNNING)
        @test await_idle(mgr; timeout=10)
        @test job_status(mgr, id).status == JOB_DONE
    end
end
