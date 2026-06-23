# Async job manager — "multiple tasks" + "kick it off and poll state".
#
# A single background worker drains a queue of build jobs sequentially (builds are CPU+osmium
# heavy and we expect low concurrency, so one-at-a-time is the right, race-free model). Submit
# returns immediately with a job id; poll `job_status`. The build function is INJECTABLE so the
# manager is testable without osmium (tests pass a stub; production uses `build_region_graph`).

@enum JobStatus JOB_QUEUED JOB_RUNNING JOB_DONE JOB_FAILED

"A single build job and its lifecycle timestamps/result."
mutable struct Job
    id::Int
    label::String
    status::JobStatus
    submitted::Float64
    started::Union{Nothing,Float64}
    finished::Union{Nothing,Float64}
    result::Any
    error::Union{Nothing,String}
end

"""
Job manager: a queue + one background worker. `build_fn(payload)` does the work and returns a
result (or throws → the job is marked failed). `root`/`source_pbf` are carried for the routes
that inspect the store. Construct with `JobManager(root, source_pbf)`; pass `build_fn` to stub
it in tests.
"""
mutable struct JobManager
    root::String
    source_pbf::String
    build_fn::Function
    jobs::Dict{Int,Job}
    payloads::Dict{Int,Any}
    queue::Channel{Int}
    next_id::Int
    lock::ReentrantLock
    worker::Union{Nothing,Task}
end

function JobManager(root::AbstractString, source_pbf::AbstractString;
                    build_fn::Function = region -> build_region_graph(root, region; source_pbf = source_pbf),
                    queue_size::Int = 1024)
    return JobManager(String(root), String(source_pbf), build_fn,
                      Dict{Int,Job}(), Dict{Int,Any}(), Channel{Int}(queue_size),
                      1, ReentrantLock(), nothing)
end

function _worker_loop(mgr::JobManager)
    for id in mgr.queue
        job = lock(() -> mgr.jobs[id], mgr.lock)
        payload = lock(() -> mgr.payloads[id], mgr.lock)
        lock(() -> (job.status = JOB_RUNNING; job.started = time()), mgr.lock)
        try
            res = mgr.build_fn(payload)
            lock(() -> (job.status = JOB_DONE; job.finished = time(); job.result = res), mgr.lock)
        catch err
            msg = sprint(showerror, err)
            lock(() -> (job.status = JOB_FAILED; job.finished = time(); job.error = msg), mgr.lock)
        end
    end
end

"Start the background worker (idempotent)."
function start!(mgr::JobManager)
    mgr.worker === nothing || return mgr
    mgr.worker = @async _worker_loop(mgr)
    return mgr
end

"""
    submit!(mgr, payload; label) -> Int

Enqueue a job; returns its id immediately. The worker processes it when it reaches the front.
"""
function submit!(mgr::JobManager, payload; label::AbstractString = "job")
    id = lock(mgr.lock) do
        i = mgr.next_id
        mgr.next_id += 1
        mgr.jobs[i] = Job(i, String(label), JOB_QUEUED, time(), nothing, nothing, nothing, nothing)
        mgr.payloads[i] = payload
        i
    end
    put!(mgr.queue, id)
    return id
end

"Fetch one job by id, or `nothing`."
job_status(mgr::JobManager, id::Integer) = lock(() -> get(mgr.jobs, id, nothing), mgr.lock)

"All jobs, ordered by id."
all_jobs(mgr::JobManager) = lock(() -> sort(collect(values(mgr.jobs)), by = j -> j.id), mgr.lock)

"""
    await_idle(mgr; timeout=60.0) -> Bool

Block (cooperatively) until no job is queued/running, or `timeout` elapses. Mainly for tests
and batch runs.
"""
function await_idle(mgr::JobManager; timeout::Real = 60.0)
    t0 = time()
    while time() - t0 < timeout
        busy = lock(() -> any(j -> j.status in (JOB_QUEUED, JOB_RUNNING), values(mgr.jobs)), mgr.lock)
        busy || return true
        sleep(0.01)
    end
    return false
end

"Lowercase status without the `JOB_` prefix (e.g. `:JOB_DONE` → \"done\")."
status_label(s::JobStatus) = lowercase(replace(string(s), "JOB_" => ""))

"Serialize a job to a plain Dict (for JSON responses)."
function job_dict(j::Job)
    d = Dict{String,Any}("id" => j.id, "label" => j.label,
                         "status" => status_label(j.status), "submitted" => j.submitted)
    j.started === nothing || (d["started"] = j.started)
    j.finished === nothing || (d["finished"] = j.finished)
    j.error === nothing || (d["error"] = j.error)
    if j.result !== nothing && j.result isa NamedTuple
        d["result"] = Dict("built" => j.result.built, "seconds" => j.result.seconds,
                           "dir" => j.result.dir)
    end
    return d
end
