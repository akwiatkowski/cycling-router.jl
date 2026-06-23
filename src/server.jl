# HTTP API server (Oxygen.jl) over the task runtime + job manager.
#
# Long-lived process exposing the build tool: estimate cost, inspect state/inventory, and
# submit async build jobs. Low concurrency expected (matches the design). The request dispatch
# is a PURE function `route(mgr, method, path, params) -> (code, json)` so it's unit-testable
# without binding a socket; the Oxygen layer is a thin shim that extracts params and delegates.

using Oxygen: @get, @post, serve, terminate
import HTTP
import JSON3

# --- pure dispatcher (tested directly) -----------------------------------------------------

function _region_from_params(p::AbstractDict)
    name = string(p["name"])
    f(k) = parse(Float64, string(p[k]))
    return Region(name, BBox(f("minlat"), f("minlon"), f("maxlat"), f("maxlon")))
end

"""
    route(mgr, method, path, params) -> (code::Int, body::String)

Dispatch one API request to the runtime/job manager and return an HTTP status + JSON body.
`params` merges query string and (for POST) JSON body into a string-keyed dict.

Routes:
  GET  /data                inventory the store
  GET  /estimate  ?region   time + disk estimate
  GET  /state     ?region   artifact state
  POST /jobs       region   submit an async build job → 202 {id}
  GET  /jobs                list jobs
  GET  /jobs/{id}           one job's status
(?region = name, minlat, minlon, maxlat, maxlon)
"""
function route(mgr::JobManager, method::AbstractString, path::AbstractString, params::AbstractDict)
    try
        if method == "GET" && path == "/data"
            d = data_on_disk(mgr.root)
            return (200, JSON3.write(Dict("count" => d.count, "bytes" => d.bytes,
                                          "human" => format_bytes(d.bytes))))
        elseif method == "GET" && path == "/estimate"
            e = estimate_build(mgr.root, _region_from_params(params))
            return (200, JSON3.write(Dict("area_km2" => e.area_km2, "seconds" => e.seconds,
                                          "bytes" => e.bytes, "calibrated" => e.calibrated)))
        elseif method == "GET" && path == "/state"
            st = region_state(mgr.root, _region_from_params(params); source_pbf = mgr.source_pbf)
            return (200, JSON3.write(Dict("valid" => st.valid, "exists" => st.exists,
                                          "bytes" => st.bytes, "hash" => st.hash)))
        elseif method == "POST" && path == "/jobs"
            region = _region_from_params(params)
            id = submit!(mgr, region; label = region.name)
            return (202, JSON3.write(Dict("id" => id, "status" => "queued")))
        elseif method == "GET" && path == "/jobs"
            return (200, JSON3.write([job_dict(j) for j in all_jobs(mgr)]))
        elseif method == "GET" && startswith(path, "/jobs/")
            id = tryparse(Int, path[length("/jobs/")+1:end])
            id === nothing && return (400, JSON3.write(Dict("error" => "bad job id")))
            j = job_status(mgr, id)
            j === nothing && return (404, JSON3.write(Dict("error" => "no such job")))
            return (200, JSON3.write(job_dict(j)))
        end
        return (404, JSON3.write(Dict("error" => "not found: $method $path")))
    catch err
        return (400, JSON3.write(Dict("error" => sprint(showerror, err))))
    end
end

# --- Oxygen shim ---------------------------------------------------------------------------

# Merge query string + (POST) JSON body into a string-keyed dict for the dispatcher.
function _params(req)
    p = Dict{String,String}()
    for (k, v) in HTTP.queryparams(HTTP.URI(req.target))
        p[k] = v
    end
    if req.method == "POST" && !isempty(req.body)
        try
            j = JSON3.read(String(req.body))
            for (k, v) in pairs(j)
                p[string(k)] = string(v)
            end
        catch
            # leave params as-is; the dispatcher will report the missing fields
        end
    end
    return p
end

_resp((code, body)) = HTTP.Response(code, ["Content-Type" => "application/json"], body)

"Register API routes on Oxygen's default router, delegating to `route`."
function register_routes!(mgr::JobManager)
    @get "/data" req -> _resp(route(mgr, "GET", "/data", _params(req)))
    @get "/estimate" req -> _resp(route(mgr, "GET", "/estimate", _params(req)))
    @get "/state" req -> _resp(route(mgr, "GET", "/state", _params(req)))
    @post "/jobs" req -> _resp(route(mgr, "POST", "/jobs", _params(req)))
    @get "/jobs" req -> _resp(route(mgr, "GET", "/jobs", _params(req)))
    @get "/jobs/{id}" (req, id::Int) -> _resp(route(mgr, "GET", "/jobs/$id", _params(req)))
    return nothing
end

"""
    serve_api(mgr; host=\"127.0.0.1\", port=8080, async=true)

Start the job worker and the Oxygen HTTP server. With `async=true` returns immediately (server
runs in the background); call `stop_api()` to shut down.
"""
function serve_api(mgr::JobManager; host::AbstractString = "127.0.0.1", port::Int = 8080, async::Bool = true)
    start!(mgr)
    register_routes!(mgr)
    return serve(; host = host, port = port, show_banner = false, async = async)
end

"Stop the Oxygen HTTP server."
stop_api() = terminate()
