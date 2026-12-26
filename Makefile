.PHONY: help build test test-coverage-check lint nilcheck sg gitnexus adr-find eventlog-gate check-pubkey-sync check-schema-sync check-file-size check-any-not-interface check-golangci-pin check-arrow-notation verify-deps govulncheck secrets fix setup ci clean release pre-release changelog changelog-preview

# git exports these into every hook's environment so the hook's own git
# invocations resolve to the repo/worktree that triggered it. If a recipe
# below (or a script it shells out to, e.g. go-crap-gate.sh's own `git diff`)
# inherits a leaked value, an explicit `git -C <dir>` gets silently
# overridden and targets the wrong repo instead of the one it names.
unexport GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES

COVERAGE_THRESHOLD ?= 75
BINARY_NAME=argus
GOBIN=./bin

# golangci-lint's cache defaults to one shared directory per user and keys
# entries on file content. Two worktrees of this repo hold identical sources,
# so their keys collide and one tree is served the other's stored findings,
# carrying the paths recorded when they were first analysed. argus runs
# several worktrees at once by design, which is exactly the condition that
# triggers it. Keeping the cache in the worktree makes collision impossible
# and needs no reaping, since it is removed with the tree that owns it.
# lefthook sets this inline too - it invokes golangci-lint directly, so this
# export never reaches it. Must be absolute; $(CURDIR) is.
export GOLANGCI_LINT_CACHE := $(CURDIR)/.cache/golangci-lint

# Single source of truth for the golangci-lint version, read from a plain
# text file instead of duplicated across lint/fix/setup so bumping it is a
# one-line change. lefthook.yml reads the same file independently, since it
# invokes golangci-lint outside this Makefile.
GOLANGCI_LINT_VERSION := $(shell cat .golangci-lint-version)

VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo "dev")
COMMIT ?= $(shell git rev-parse --short HEAD 2>/dev/null || echo "none")
BUILD_DATE ?= $(shell date -u '+%Y-%m-%d %H:%M:%S UTC')
VERSION_PKG := github.com/Elysium-Labs-EU/argus/internal/buildinfo
LDFLAGS := -ldflags "-X '$(VERSION_PKG).Version=$(VERSION)' -X '$(VERSION_PKG).GitCommit=$(COMMIT)' -X '$(VERSION_PKG).BuildDate=$(BUILD_DATE)' -w -s"

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-28s\033[0m %s\n", $$1, $$2}' | sort

build: ## Build binary
	@mkdir -p $(GOBIN)
	CGO_ENABLED=0 go build $(LDFLAGS) -o $(GOBIN)/$(BINARY_NAME) .

test: ## Run tests
	go test ./... -race -count=2

lint-skill: ## Check skills/argus/SKILL.md's flags/defaults/forge-list against the real CLI (already part of `make test`)
	go test ./cmd/... -run TestSkillMD -v

test-coverage-check: ## Fail if total coverage is below COVERAGE_THRESHOLD
	@go test -coverprofile=coverage.out ./... -covermode=atomic -count=1 2>&1 | grep -v "^?" || true
	@total=$$(go tool cover -func=coverage.out | awk '/^total:/{gsub(/%/,""); print $$3}'); \
	echo "Total coverage: $${total}%"; \
	awk -v total="$${total}" -v threshold="$(COVERAGE_THRESHOLD)" \
		'BEGIN { if (total+0 < threshold+0) { print "Coverage " total "% below threshold " threshold "%"; exit 1 } }'

lint: ## Run all linters
	go run github.com/golangci/golangci-lint/v2/cmd/golangci-lint@$(GOLANGCI_LINT_VERSION) run --timeout=5m

nilcheck: ## Static nil-pointer safety analysis
	@command -v nilaway >/dev/null 2>&1 || { echo "nilaway not found. Run: make setup"; exit 1; }
	nilaway ./...

sg: ## Scan codebase with ast-grep rules (skipped until rules/ ported)
	@if [ -d rules ]; then command -v ast-grep >/dev/null 2>&1 || { echo "ast-grep not found. Install: brew install ast-grep"; exit 1; }; ast-grep scan; else echo "no rules/ dir yet, skipping"; fi

gitnexus: ## Index this repo with GitNexus for AI-assisted code search (no install needed, runs via npx)
	npx gitnexus analyze

adr-find: ## Find the ADR for a concept, e.g. make adr-find Q="deny floor"
	@test -n "$(Q)" || (echo 'Usage: make adr-find Q="concept"'; exit 1)
	@echo "== docs/adr matches for '$(Q)' (status alongside each) =="
	@matches="$$(grep -ril -- "$(Q)" docs/adr 2>/dev/null)"; \
	if [ -z "$$matches" ]; then \
		echo "  (no filename or content match)"; \
	else \
		for f in $$matches; do \
			status="$$(grep -m1 '^Status:' "$$f" 2>/dev/null | sed 's/^Status:[[:space:]]*//')"; \
			if [ -z "$$status" ]; then \
				status="$$(awk '/^## Status$$/{f=1;next} f && NF{print;exit}' "$$f")"; \
			fi; \
			echo "  $$f [$${status:-unknown}]"; \
		done; \
	fi
	@echo "== ast-grep: code comments referencing an ADR by number =="
	@if command -v ast-grep >/dev/null 2>&1; then \
		ast-grep scan --rule docs/adr/adr-reference.sgrule.yml . 2>/dev/null | grep -i -- "$(Q)" || echo "  (no matching code reference)"; \
	else \
		echo "  ast-grep not installed, skipping (brew install ast-grep to enable)"; \
	fi
	@echo "== GitNexus: indexed code search =="
	@if [ -d .gitnexus ]; then \
		echo "  .gitnexus index present, ask GitNexus about '$(Q)' for deeper code context"; \
	else \
		echo "  no .gitnexus index in this worktree, skipping (run: npx gitnexus analyze)"; \
	fi

eventlog-gate: ## Fail if any _test.go file calls eventlog.Open directly instead of eventlog.OpenForTest
	bash scripts/check-eventlog-open.sh

check-pubkey-sync: ## Fail if the release-signing pubkey differs between cmd/update.go and scripts/install.sh
	bash scripts/check-pubkey-sync.sh .

check-schema-sync: ## Fail if schemas/config.schema.json's keys drift from internal/repoconfig/yaml.go's
	bash scripts/check-schema-sync.sh .

verify-deps: ## Verify downloaded modules match go.sum, beyond go.sum's own presence check
	go mod verify

check-file-size: ## Fail if a diff vs origin/main adds/modifies a file above the size threshold without Git LFS
	bash scripts/check-file-size.sh .

check-any-not-interface: ## Fail if tracked Go source uses interface{} instead of any
	bash scripts/check-any-not-interface.sh .

govulncheck: ## Reachability-aware vulnerability scan (complements OSV-Scanner's lockfile-only scan)
	@command -v govulncheck >/dev/null 2>&1 || { echo "govulncheck not found. Run: make setup"; exit 1; }
	govulncheck ./...

secrets: ## Scan full git history + working tree for committed secrets
	@command -v gitleaks >/dev/null 2>&1 || { echo "gitleaks not found. Run: make setup"; exit 1; }
	gitleaks detect --source . --no-banner --redact

crap: test-coverage-check ## go-crap change-risk gate on changed functions only (vs origin/main)
	@command -v go-crap >/dev/null 2>&1 || { echo "go-crap not found. Run: make setup"; exit 1; }
	bash scripts/go-crap-gate.sh .

crap-report: ## Full whole-repo go-crap debt report (informational, no gate)
	@command -v go-crap >/dev/null 2>&1 || { echo "go-crap not found. Run: make setup"; exit 1; }
	go-crap scan . --exclude '.*_test\.go'

fix: ## Fix go formatting and struct field alignment
	go run github.com/golangci/golangci-lint/v2/cmd/golangci-lint@$(GOLANGCI_LINT_VERSION) fmt
	go tool fieldalignment -fix ./...

check-golangci-pin: ## Fail if any consumer resolves golangci-lint's version from somewhere other than .golangci-lint-version
	bash scripts/check-golangci-pin.sh .

check-arrow-notation: ## Fail if markdown prose contains arrow notation (->, <-, →, ←, &rarr;, &larr;)
	bash scripts/check-arrow-notation.sh

setup: ## Install dev tools (golangci-lint, lefthook, nilaway, go-crap, ast-grep) — same versions as eos/themis
	@echo "Installing golangci-lint $(GOLANGCI_LINT_VERSION)..."
	go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@$(GOLANGCI_LINT_VERSION)
	@echo "Installing lefthook..."
	@version=$$(sed -n 's/^min_version: //p' lefthook.yml); \
		if [ "$$(lefthook version 2>/dev/null)" = "$$version" ]; then \
			echo "  lefthook $$version already installed"; \
		else \
			GOTOOLCHAIN=auto go install "github.com/evilmartians/lefthook/v2@v$$version"; \
		fi
	@echo "Installing nilaway..."
	go install go.uber.org/nilaway/cmd/nilaway@latest
	@echo "Installing go-crap (change-risk analysis)..."
	go install github.com/padiazg/go-crap@latest
	@echo "Installing govulncheck..."
	go install golang.org/x/vuln/cmd/govulncheck@latest
	@echo "Installing gitleaks..."
	go install github.com/zricethezav/gitleaks/v8@latest
	@command -v ast-grep >/dev/null 2>&1 || echo "ast-grep not found — install with: brew install ast-grep (or see https://ast-grep.github.io/guide/quick-start.html)"
	@echo "Setup complete."

ci: test lint sg nilcheck test-coverage-check crap eventlog-gate check-pubkey-sync check-schema-sync check-file-size check-any-not-interface check-golangci-pin check-arrow-notation verify-deps govulncheck secrets ## Run all CI checks locally
	@echo "All CI checks passed!"

release: ## Update changelog, tag and push a release (requires TAG=v1.2.0)
	@if [ -z "$(TAG)" ]; then echo "Usage: make release TAG=v1.2.0"; exit 1; fi
	@command -v git-cliff >/dev/null 2>&1 || { echo "git-cliff not found. Install: https://git-cliff.org/docs/installation"; exit 1; }
	git cliff --tag $(TAG) --output CHANGELOG.md
	git add CHANGELOG.md
	git diff --cached --quiet CHANGELOG.md || git commit -m "chore: update changelog for $(TAG)"
	git push origin HEAD
	git tag -a $(TAG) -m "Release $(TAG)"
	git push origin $(TAG)

pre-release: ## Tag and push a pre-release (requires TAG=v1.2.0-rc.1, no changelog update)
	@if [ -z "$(TAG)" ]; then echo "Usage: make pre-release TAG=v1.2.0-rc.1"; exit 1; fi
	git tag -a $(TAG) -m "Pre-release $(TAG)"
	git push origin $(TAG)

changelog: ## Generate CHANGELOG.md from git history
	@command -v git-cliff >/dev/null 2>&1 || { echo "git-cliff not found. Install: https://git-cliff.org/docs/installation"; exit 1; }
	git cliff --output CHANGELOG.md

changelog-preview: ## Preview unreleased changes (does not write to file)
	@command -v git-cliff >/dev/null 2>&1 || { echo "git-cliff not found. Install: https://git-cliff.org/docs/installation"; exit 1; }
	git cliff --unreleased

clean: ## Remove build artifacts
	rm -rf $(GOBIN) dist/ coverage.out $(GOLANGCI_LINT_CACHE)
	go clean
