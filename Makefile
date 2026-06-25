# CyclingRouter.jl — common tasks. Run `make` or `make help` to list targets.
# Julia is always invoked through mise (project convention).

JULIA := mise exec -- julia --project=.
PORT  ?=          # empty → the CLI picks a random 9xxx port; override with PORT=9123
BBOX    ?=                  # DTM prefetch bbox "minlat,minlon,maxlat,maxlon"
SOURCES ?= gugik5m,gugik1m  # DTM providers to try; set to "gugik5m" for 5 m only (no 1 m fallback)

.PHONY: help instantiate test preview repl fetch-dtm fetch-dtm-wlkp

help:            ## list available targets
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}'

instantiate:     ## install / resolve dependencies
	$(JULIA) -e 'using Pkg; Pkg.instantiate()'

test:            ## run the test suite
	$(JULIA) -e 'using Pkg; Pkg.test()'

preview:         ## launch the interactive map server (override with PORT=9000)
	$(JULIA) bin/cycling-router.jl preview $(PORT)

repl:            ## start a Julia REPL with CyclingRouter loaded
	$(JULIA) -i -e 'using CyclingRouter'

fetch-dtm:       ## prefetch DTM for BBOX="minlat,minlon,maxlat,maxlon" (SOURCES=gugik5m for 5m-only)
	DTM_BBOX="$(BBOX)" DTM_SOURCES="$(SOURCES)" $(JULIA) bin/fetch-poland-dtm.jl

fetch-dtm-wlkp:  ## prefetch 5m DTM for the whole Wielkopolskie voivodeship (5m only, resume-safe)
	DTM_BBOX="51.05,15.68,53.74,19.19" DTM_SOURCES=gugik5m $(JULIA) bin/fetch-poland-dtm.jl
