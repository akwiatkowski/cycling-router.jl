using CyclingRouter
using Test

@testset "cli" begin
    @testset "_parse_region" begin
        r = CyclingRouter._parse_region(["Poznań", "52.30", "16.78", "52.50", "17.10"])
        @test r.name == "Poznań"
        @test r.bbox.min_lat == 52.30 && r.bbox.max_lon == 17.10
        @test_throws ErrorException CyclingRouter._parse_region(["TooFew", "1.0", "2.0"])
    end

    @testset "dispatch exit codes" begin
        @test cli_main(String[]) == 0          # usage
        @test cli_main(["help"]) == 0
        @test cli_main(["bogus-command"]) == 1
        # a malformed build is caught and returns 1 (not an unhandled throw)
        @test cli_main(["estimate", "OnlyName"]) == 1
    end

    @testset "data on an empty store" begin
        mktempdir() do root
            withenv("CYCLING_ROUTER_STORE" => root) do
                @test cli_main(["data"]) == 0
            end
        end
    end
end
