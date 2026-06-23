#!/usr/bin/env julia
#
# CLI entry point. Run with the project active:
#   mise exec -- julia --project=. bin/cycling-router.jl <command> [args]
#
# Examples:
#   … bin/cycling-router.jl estimate "Poznań" 52.30 16.78 52.50 17.10
#   … bin/cycling-router.jl build    "Poznań" 52.30 16.78 52.50 17.10
#   … bin/cycling-router.jl data

using CyclingRouter

exit(CyclingRouter.cli_main(ARGS))
