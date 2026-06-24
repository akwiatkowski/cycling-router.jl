# CyclingRouter.jl — common tasks. Run `make` or `make help` to list targets.
# Julia is always invoked through mise (project convention).

JULIA := mise exec -- julia --project=.
PORT  ?=          # empty → the CLI picks a random 9xxx port; override with PORT=9123

.PHONY: help instantiate test preview repl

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
