using CyclingRouter
using Test
import JSON3

# A throwaway PBF stand-in so we can build ArtifactSpecs without the real 1.9 GB file.
function with_fake_pbf(f)
    mktempdir() do dir
        pbf = joinpath(dir, "poland-latest.osm.pbf")
        write(pbf, "not a real pbf, just here for mtime + basename")
        f(pbf)
    end
end

region() = Region("Wielkopolska", BBox(52.0, 16.0, 53.0, 17.0))

@testset "artifacts" begin
    @testset "version_hash is deterministic and sensitive to inputs" begin
        with_fake_pbf() do pbf
            s1 = ArtifactSpec(region(), :graph; source_pbf=pbf, osmium_filter="highway-v1")
            s2 = ArtifactSpec(region(), :graph; source_pbf=pbf, osmium_filter="highway-v1")
            @test version_hash(s1) == version_hash(s2)        # same inputs → same hash
            @test length(version_hash(s1)) == 16
            @test all(c -> c in "0123456789abcdef", version_hash(s1))

            # Each identity input must move the hash.
            diff_filter = ArtifactSpec(region(), :graph; source_pbf=pbf, osmium_filter="highway-v2")
            @test version_hash(diff_filter) != version_hash(s1)

            diff_region = ArtifactSpec(Region("Mazowsze", BBox(51.5, 20.5, 52.5, 21.5)), :graph;
                                       source_pbf=pbf, osmium_filter="highway-v1")
            @test version_hash(diff_region) != version_hash(s1)

            diff_params = ArtifactSpec(region(), :graph; source_pbf=pbf, osmium_filter="highway-v1",
                                       build_params=Dict("contract" => "true"))
            @test version_hash(diff_params) != version_hash(s1)

            # build_params order must not matter.
            p_ab = ArtifactSpec(region(), :graph; source_pbf=pbf, osmium_filter="highway-v1",
                                build_params=Dict("a"=>"1", "b"=>"2"))
            p_ba = ArtifactSpec(region(), :graph; source_pbf=pbf, osmium_filter="highway-v1",
                                build_params=Dict("b"=>"2", "a"=>"1"))
            @test version_hash(p_ab) == version_hash(p_ba)
        end
    end

    @testset "directory layout" begin
        with_fake_pbf() do pbf
            s = ArtifactSpec(region(), :graph; source_pbf=pbf, osmium_filter="highway-v1")
            dir = artifact_dir("/store", s)
            @test dir == joinpath("/store", "wielkopolska", "graph", version_hash(s))
        end
    end

    @testset "write_meta / read_meta / status / scan round-trip" begin
        with_fake_pbf() do pbf
            mktempdir() do root
                s = ArtifactSpec(region(), :graph; source_pbf=pbf, osmium_filter="highway-v1")

                # Missing before writing.
                st0 = status(root, s)
                @test !st0.exists && !st0.valid && st0.bytes == 0
                @test st0.hash == version_hash(s)

                dir = write_meta(root, s; extra = Dict("node_count" => 42))
                @test isdir(dir) && isfile(joinpath(dir, "meta.json"))

                meta = read_meta(joinpath(dir, "meta.json"))
                @test meta.schema_version == SCHEMA_VERSION
                @test meta.version_hash == version_hash(s)
                @test meta.region.name == "Wielkopolska"
                @test meta.region.bbox.min_lat == 52.0
                @test meta.osmium_filter == "highway-v1"
                @test meta.node_count == 42              # extra field merged

                st1 = status(root, s)
                @test st1.exists && st1.valid && st1.bytes > 0

                found = scan(root)
                @test length(found) == 1
                @test found[1].meta.version_hash == version_hash(s)
                @test found[1].bytes == st1.bytes
            end
        end
    end

    @testset "ensure_artifact: built once, reused on next cache check" begin
        with_fake_pbf() do pbf
            mktempdir() do root
                spec = ArtifactSpec(region(), :graph; source_pbf=pbf, osmium_filter="highway-v1")
                builds = Ref(0)
                # build! records each invocation and writes a payload file
                build! = (dir, s) -> begin
                    builds[] += 1
                    write(joinpath(dir, "graph.bin"), "payload-for-$(version_hash(s))")
                    Dict("payload_bytes" => 7)
                end

                # 1) first check → cache MISS → build runs once, artifact committed
                r1 = ensure_artifact(build!, root, spec)
                @test r1.built
                @test builds[] == 1
                @test isfile(joinpath(r1.dir, "graph.bin"))
                @test isfile(joinpath(r1.dir, "meta.json"))   # commit marker present

                # 2) second check, same spec → cache HIT → build does NOT run again
                r2 = ensure_artifact(build!, root, spec)
                @test !r2.built
                @test builds[] == 1                            # not re-rendered
                @test r2.dir == r1.dir                         # same artifact reused

                # 3) force=true rebuilds even on a hit
                r3 = ensure_artifact(build!, root, spec; force=true)
                @test r3.built && builds[] == 2 && r3.dir == r1.dir

                # 4) changed input (filter) → different hash → separate artifact, builds again
                spec2 = ArtifactSpec(region(), :graph; source_pbf=pbf, osmium_filter="highway-v2")
                r4 = ensure_artifact(build!, root, spec2)
                @test r4.built && builds[] == 3 && r4.dir != r1.dir
                # the original is still a hit — independent areas don't re-render each other
                @test !ensure_artifact(build!, root, spec).built && builds[] == 3
            end
        end
    end

    @testset "ensure_artifact: partial build (no commit marker) is rebuilt, not reused" begin
        with_fake_pbf() do pbf
            mktempdir() do root
                spec = ArtifactSpec(region(), :graph; source_pbf=pbf, osmium_filter="highway-v1")
                # simulate a crashed build: payload written but meta.json never committed
                dir = artifact_dir(root, spec)
                mkpath(dir)
                write(joinpath(dir, "graph.bin"), "half-written")
                @test !status(root, spec).valid               # no meta → invalid

                builds = Ref(0)
                r = ensure_artifact((d, s) -> (builds[] += 1; nothing), root, spec)
                @test r.built && builds[] == 1                 # rebuilt rather than reused
                @test status(root, spec).valid                 # now committed
            end
        end
    end

    @testset "two areas are cached independently" begin
        with_fake_pbf() do pbf
            mktempdir() do root
                wlkp = ArtifactSpec(Region("Wielkopolska", BBox(51.7, 15.8, 53.7, 18.6)), :graph;
                                    source_pbf=pbf, osmium_filter="highway-v1")
                mazo = ArtifactSpec(Region("Mazowsze", BBox(51.5, 20.5, 52.5, 21.5)), :graph;
                                    source_pbf=pbf, osmium_filter="highway-v1")
                builds = Ref(0)
                build! = (d, s) -> (builds[] += 1; nothing)

                ensure_artifact(build!, root, wlkp)            # build area A
                ensure_artifact(build!, root, mazo)            # build area B
                @test builds[] == 2
                # rechecking A reuses A and leaves B untouched
                @test !ensure_artifact(build!, root, wlkp).built
                @test !ensure_artifact(build!, root, mazo).built
                @test builds[] == 2
                @test length(scan(root)) == 2
            end
        end
    end

    @testset "stale schema version is present but invalid" begin
        with_fake_pbf() do pbf
            mktempdir() do root
                s = ArtifactSpec(region(), :graph; source_pbf=pbf, osmium_filter="highway-v1")
                dir = write_meta(root, s)
                # Rewrite meta.json with a mismatched schema_version to simulate an old artifact.
                meta = Dict(read_meta(joinpath(dir, "meta.json")))
                meta[:schema_version] = SCHEMA_VERSION - 1
                open(joinpath(dir, "meta.json"), "w") do io
                    JSON3.pretty(io, meta)
                end
                st = status(root, s)
                @test st.exists && !st.valid
            end
        end
    end
end
