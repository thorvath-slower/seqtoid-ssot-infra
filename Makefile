# czid-infra developer tasks. `make check` runs the same gates as CI so you can validate
# locally before pushing (local == CI, CZID-311).
.DEFAULT_GOAL := help

.PHONY: check
check: ## Run all CI checks locally (terraform fmt + validate + security scanners)
	@./bin/check

.PHONY: fmt
fmt: ## Auto-format the IaC (terraform fmt -recursive infra/)
	@terraform fmt -recursive infra/

.PHONY: version-check
version-check: ## Enforce the platform-version SSOT (root VERSION == _shared/platform.tf)
	@./bin/check-version-ssot

.PHONY: env-reconstitute
env-reconstitute: ## Tear down + rebuild an env (ENV=dev|staging|prod|sandbox; APPLY=1 to execute, else plan; ONLY="stages" to scope). dev enabled; staging held; prod heavily guarded; sandbox = isolated rehearsal account.
	@test -n "$(ENV)" || { echo "usage: make env-reconstitute ENV=dev [APPLY=1] [ONLY=\"provision bootstrap ...\"]"; exit 2; }; \
	FLAGS="--env $(ENV)"; [ "$(APPLY)" = "1" ] && FLAGS="$$FLAGS --apply"; \
	[ -n "$(ONLY)" ] && FLAGS="$$FLAGS --only \"$(ONLY)\""; \
	eval "./env-reconstitute/reconstitute.sh $$FLAGS"

.PHONY: help
help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-8s\033[0m %s\n", $$1, $$2}'
