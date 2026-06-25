using CyclingRouter
using Test

const NEUTRAL_RO = Profile("neutral", Dict{CyclingRouter.HighwayClass,Float64}(),
                           Dict{CyclingRouter.SurfaceClass,Float64}(), 1.0, 1.0)

@testset "route_output" begin
    g = grid_graph(rows=6, cols=6)
    idx = build_grid_index(g; cell_m=150.0)

    @testset "materialize: geometry stitched, endpoints correct, no seam dupes" begin
        path = astar(g, NEUTRAL_RO, 1, g.n_nodes)
        r = materialize_route(g, path, "neutral")
        @test !isempty(r.coords)
        @test r.coords[1] == nodecoord(g, 1)
        @test r.coords[end] == nodecoord(g, g.n_nodes)
        # no two consecutive points identical (the shared junction is dropped at each seam)
        @test all(r.coords[k] != r.coords[k+1] for k in 1:length(r.coords)-1)
        # in this contraction-free grid, points = edges + 1
        @test length(r.coords) == length(path.edges) + 1
    end

    @testset "surface breakdown sums to length" begin
        r = find_route(g, idx, NEUTRAL_RO, nodecoord(g, 1), nodecoord(g, g.n_nodes))
        @test r !== nothing
        @test sum(values(r.surface_m)) ≈ r.length_m
        @test haskey(r.surface_m, PAVED)          # the grid is all residential/paved
    end

    @testset "suggest_routes: option set" begin
        a, b = nodecoord(g, 1), nodecoord(g, g.n_nodes)
        # no scenic → just the Fast baseline, matching the plain shortest path
        only_fast = suggest_routes(g, idx, NEUTRAL_RO, a, b)
        @test length(only_fast) == 1 && only_fast[1].label == "Fast" && only_fast[1].detour_pct == 0.0
        @test only_fast[1].route.length_m ≈ astar(g, NEUTRAL_RO, 1, g.n_nodes).length_m

        # with scenic ingredients → Fast first, labelled + deduped, never shorter than Fast
        m = n_edges(g)
        div = Float32[(e % 3 == 0) ? 1f0 : 0f0 for e in 1:m]   # deterministic scenic variation
        scenic = ScenicIngredients(div, reverse(div), zeros(Float32, m))
        opts = suggest_routes(g, idx, NEUTRAL_RO, a, b; scenic = scenic)
        @test opts[1].label == "Fast"
        @test allunique(o.label for o in opts)                  # one option per bucket
        @test all(o.label in ("Fast", "Balanced", "Scenic", "Grand Tour") for o in opts)
        Lfast = opts[1].route.length_m
        @test all(o.route.length_m >= Lfast - 1e-6 for o in opts)   # scenic options never shorter
        @test all(o.detour_pct >= -1e-9 for o in opts)
    end

    @testset "route detail: elevation profile + segments + option dict" begin
        a, b = nodecoord(g, 1), nodecoord(g, g.n_nodes)
        m = n_edges(g)
        scenic = ScenicIngredients(fill(0.8f0, m), fill(0.3f0, m), fill(0.5f0, m))
        opts = suggest_routes(g, idx, NEUTRAL_RO, a, b; scenic = scenic)
        elev = (lat, lon) -> 100.0 + 1000.0 * lat            # rises northward

        h, gain, loss = elevation_profile(opts[1].route.coords, elev)
        @test length(h) == length(opts[1].route.coords)
        @test gain >= 0 && loss >= 0

        segs = route_segments(g, opts[1].path, scenic; seg_m = 500.0)
        @test !isempty(segs)
        @test all(s.dominant == "diversity" for s in segs)   # diversity 0.8 > terrain 0.5 > quiet 0.3
        @test sum(s.length_km for s in segs) ≈ opts[1].route.length_m / 1000 rtol = 0.02
        @test isempty(route_segments(g, opts[1].path, nothing))   # no scenic → no segments

        d = route_option_detail(g, opts[1], scenic, elev)
        for k in ("label", "length_km", "coordinates", "elevation_m", "climb_m", "scenic", "surface_km", "segments")
            @test haskey(d, k)
        end
        @test d["scenic"]["diversity"] ≈ 0.8 atol = 1e-3
        @test length(d["elevation_m"]) == length(d["coordinates"])
    end

    @testset "GPX output" begin
        r = find_route(g, idx, NEUTRAL_RO, nodecoord(g, 1), nodecoord(g, g.n_nodes))
        gpx = to_gpx(r; name="Test & Route")
        @test occursin("<?xml", gpx)
        @test occursin("<gpx", gpx) && occursin("</gpx>", gpx)
        @test occursin("Test &amp; Route", gpx)   # XML-escaped
        @test count("<trkpt ", gpx) == length(r.coords)
        # round-trips to a file
        mktempdir() do d
            f = write_gpx(joinpath(d, "r.gpx"), r)
            @test isfile(f) && occursin("<trkpt", read(f, String))
        end
    end
end
