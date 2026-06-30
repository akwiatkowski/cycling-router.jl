# CyclingRouter.jl — common tasks. Run `make` or `make help` to list targets.
# Julia is always invoked through mise (project convention).

JULIA := mise exec -- julia --project=.
PORT  ?=          # empty → the CLI picks a random 9xxx port; override with PORT=9123
BBOX    ?=                  # DTM prefetch bbox "minlat,minlon,maxlat,maxlon"
SOURCES ?= gugik5m,gugik1m  # DTM providers to try; set to "gugik5m" for 5 m only (no 1 m fallback)

.PHONY: help instantiate test preview repl fetch-dtm

help:            ## list available targets
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}'
	@printf "  \033[36m%-12s\033[0m %s\n" "fetch-dtm-<v>" "prefetch 5m DTM for one voivodeship (codes below)"
	@printf "               codes: %s\n" "$(VOIVODESHIPS)"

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

# Per-voivodeship 5 m prefetch: `make fetch-dtm-<code>` (e.g. fetch-dtm-maz).
# Bounding boxes "minlat,minlon,maxlat,maxlon" (WGS84) come from OpenStreetMap /
# Nominatim admin boundaries, rounded ~0.01° OUTWARD so edges are never clipped.
# Boxes are axis-aligned, so neighbouring voivodeships overlap — that is fine and
# intended: the fetch is resume-safe and already-cached chunks are skipped instantly.
VOIVODESHIPS := dln kp lub lbu ldz mlp maz opo pkr pdl pom sla swk wm wlkp zp
BBOX_dln  := 50.09,14.81,51.81,17.80   # dolnośląskie
BBOX_kp   := 52.33,17.24,53.79,19.77   # kujawsko-pomorskie
BBOX_lub  := 50.25,21.61,52.29,24.15   # lubelskie
BBOX_lbu  := 51.36,14.53,53.13,16.42   # lubuskie
BBOX_ldz  := 50.84,18.07,52.40,20.66   # łódzkie
BBOX_mlp  := 49.17,19.08,50.53,21.43   # małopolskie
BBOX_maz  := 51.01,19.25,53.49,23.13   # mazowieckie
BBOX_opo  := 49.97,16.90,51.20,18.70   # opolskie
BBOX_pkr  := 49.00,21.14,50.83,23.55   # podkarpackie
BBOX_pdl  := 52.27,21.59,54.42,23.95   # podlaskie
BBOX_pom  := 53.49,16.69,54.84,19.65   # pomorskie
BBOX_sla  := 49.39,18.03,51.10,19.98   # śląskie
BBOX_swk  := 50.18,19.70,51.35,21.87   # świętokrzyskie
BBOX_wm   := 53.13,19.12,54.46,22.81   # warmińsko-mazurskie
BBOX_wlkp := 51.05,15.68,53.74,19.19   # wielkopolskie
BBOX_zp   := 52.62,14.12,54.58,16.99   # zachodniopomorskie

fetch-dtm-%:     # prefetch 5m DTM for one voivodeship (resume-safe); see VOIVODESHIPS
	@test -n "$(BBOX_$*)" || { echo "unknown voivodeship '$*' — codes: $(VOIVODESHIPS)"; exit 2; }
	DTM_BBOX="$(strip $(BBOX_$*))" DTM_SOURCES=gugik5m $(JULIA) bin/fetch-poland-dtm.jl
