# ----------------------------------------------------------------------------
# agentmoat: top-level Makefile
# ----------------------------------------------------------------------------
#
# This Makefile is the canonical entry point for local developer workflows and
# CI. It deliberately stays simple: every target shells out to standard Go
# tooling so contributors do not have to learn project-specific abstractions.
#
# Conventions used here:
#   * Every target is .PHONY (none of them produce a file at the literal target
#     name), so `make` never short-circuits because of a stale timestamp.
#   * Each target is annotated with a `## description` comment on the same
#     line. The `help` target parses this file with awk to print a list of
#     targets and their descriptions. This is the standard self-documenting
#     Makefile pattern. To add a target to the help output, just put a `##`
#     comment after the target name.
#   * `help` is the default target so `make` with no arguments prints usage
#     instead of silently building. This is friendlier for newcomers.
#
# Conventions for variables:
#   * VERSION defaults to `dev` so unversioned local builds are clearly tagged
#     as such. CI / goreleaser pass in a real semver tag at release time.
#   * GIT_SHA shells out to `git rev-parse --short HEAD`. The redirection of
#     stderr to /dev/null and the fallback to `unknown` keeps `make` working
#     in environments without a `.git` directory (for example, a vendored
#     source tarball or a sandbox without git).
# ----------------------------------------------------------------------------

# VERSION is the human-readable build label (e.g. v0.1.0). Override on the
# command line: `make build VERSION=v0.1.0`.
VERSION ?= dev

# GIT_SHA is the short commit hash baked into the binary at build time, used
# by `agentmoat version` for support and bug reports. Computed lazily by Make.
GIT_SHA := $(shell git rev-parse --short HEAD 2>/dev/null || echo unknown)

# LDFLAGS injects build metadata into the `main` package of each binary. The
# CLI and MCP server both expose `Version` and `GitSHA` package-level vars.
# Keep these names in sync with the goreleaser config (.goreleaser.yaml).
LDFLAGS := -X main.Version=$(VERSION) -X main.GitSHA=$(GIT_SHA)

# BIN_DIR is the output directory for locally built binaries. CI artifacts and
# release tarballs go elsewhere (goreleaser owns those paths).
BIN_DIR := ./bin

# GORELEASER_VERSION is the GoReleaser release that `make release-snapshot`
# runs. The release workflow takes the newest v2 (`~> v2`); this pin only
# makes the local check repeatable. Bump it when the workflow's GoReleaser
# starts to reject or deprecate something this version accepts.
GORELEASER_VERSION ?= v2.20.3

# Default goal: print help. Newcomers running a bare `make` see usage, not a
# 60-second test run.
.DEFAULT_GOAL := help

# Declare every target as phony. None of these targets produce a file at the
# literal name of the target, so Make should always run the recipe.
.PHONY: help build test lint tidy clean version release-snapshot check-gvisor-version check-gvisor-latest check-device-cgroup check-oci-seccomp check-sctp seccomp-probe-smoke kind-build kind-up kind-down e2e scan mcp-smoke offline-smoke

help: ## Print this help message (default target).
	@# The awk pattern below scans this Makefile for lines of the form
	@# `target: ## description` and prints them in two columns. This keeps the
	@# help text in sync with the recipes automatically: there is no second
	@# place to update when a target is added or renamed.
	@awk 'BEGIN {FS = ":.*?## "; printf "Usage:\n  make \033[36m<target>\033[0m\n\nTargets:\n"} \
		/^[a-zA-Z0-9_-]+:.*?##/ { printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

build: ## Build both binaries (agentmoat, agentmoat-mcp) into ./bin.
	@# We build each binary in its own invocation so that a failure on one
	@# produces a clear error message. Both binaries embed Version and GitSHA
	@# via -ldflags so `agentmoat version` and `agentmoat-mcp version` report
	@# accurate provenance even for local dev builds.
	@mkdir -p $(BIN_DIR)
	go build -ldflags "$(LDFLAGS)" -o $(BIN_DIR)/agentmoat ./cmd/agentmoat
	go build -ldflags "$(LDFLAGS)" -o $(BIN_DIR)/agentmoat-mcp ./cmd/agentmoat-mcp

test: ## Run unit tests with race detector and coverage.
	@# -race catches data races early (cheap insurance for a concurrent
	@# tool that talks to the K8s API and an MCP transport).
	@# -cover prints a per-package coverage summary; CI uploads the profile
	@# in a later phase when coverage gating is added.
	go test -race -cover ./...

check-gvisor-version: ## Verify pinned gVisor release tags resolve and packer/kind defaults match.
	@./scripts/check-gvisor-version.sh

check-gvisor-latest: ## Like check-gvisor-version, and fail (exit 2) if a newer gVisor release is published.
	@# The weekly gvisor-drift.yml workflow runs this check and opens a
	@# gvisor-drift issue when behind.
	@# Locally it answers "am I behind?" without touching any file; to
	@# bump, run ./scripts/bump-gvisor-version.sh <tag>.
	@./scripts/check-gvisor-version.sh --latest

check-device-cgroup: ## On a gVisor node (or a kind node with NODE=<name>), check each runsc sandbox is confined to a device cgroup.
	@# runsc 20261116.0 and newer restrict the sandbox cgroup to the host
	@# devices it needs. make e2e runs this against the kind worker; on an EKS
	@# node, run ./scripts/check-device-cgroup.sh as root (for example over SSM).
	@./scripts/check-device-cgroup.sh $(if $(NODE),--node $(NODE))

check-oci-seccomp: ## Check that a RuntimeDefault pod on gVisor is really filtered (current kubeconfig context; CONTEXT=<name> to pick one).
	@# runsc 20261123.1 and newer load the pod's OCI seccomp filter inside the
	@# sandbox. Runs a RuntimeDefault pod and an Unconfined control on the
	@# gvisor RuntimeClass and compares unshare(2). Works on kind and on EKS.
	@./scripts/check-oci-seccomp.sh $(if $(CONTEXT),--context $(CONTEXT))

check-sctp: ## Check that a gVisor pod cannot open an SCTP socket, with a runc control on kind (CONTEXT=<name>; RUNC_CONTROL=1 or 0 to force the control on or off).
	@# Linux commit f2540da93a11 fixes an SCTP use-after-free that an
	@# unprivileged runc pod can reach (fix in v7.4-rc4; not yet in 6.12.y on
	@# Nov 30, 2026). gVisor's netstack has no SCTP, so the call never reaches
	@# the host kernel. The runc control loads sctp.ko on its node, so it runs
	@# by default only on kind; see the script's header.
	@./scripts/check-sctp-socket.sh $(if $(CONTEXT),--context $(CONTEXT)) $(if $(filter 1,$(RUNC_CONTROL)),--runc-control)$(if $(filter 0,$(RUNC_CONTROL)),--no-runc-control)

seccomp-probe-smoke: build ## Run `agentmoat probe seccomp --dry-run=false` on three test workloads and check its report (needs the audit RuntimeClass).
	@KUBE_CONTEXT=$(CONTEXT) ./scripts/seccomp-probe-smoke.sh

lint: ## Run golangci-lint against the whole module.
	@# Configuration lives in .golangci.yml at the repo root. Run this before
	@# every PR; CI gates on the same command.
	golangci-lint run ./...

tidy: ## Run `go mod tidy` to prune and align go.mod / go.sum.
	@# Run after adding or removing imports. Keeping go.mod tidy avoids noisy
	@# diffs and surprise transitive upgrades.
	go mod tidy

clean: ## Remove build artifacts under ./bin.
	@# Intentionally narrow: we only remove our own outputs, never the Go
	@# build cache or module cache. Use `go clean -cache` if you need that.
	rm -rf $(BIN_DIR)

release-snapshot: ## Build every release artifact locally (archives, images); publishes nothing.
	@# Runs the same .goreleaser.yaml the release workflow runs, in snapshot
	@# mode: binaries for every platform, the archives, the checksums file,
	@# the Homebrew and krew manifests, and the two container images (loaded
	@# into the local Docker daemon as ghcr.io/0hardik1/agentmoat:*-<arch>).
	@# Nothing is pushed or uploaded. Needs Docker with buildx. Output goes
	@# to ./dist (git-ignored). `go run pkg@version` does not touch go.mod.
	go run github.com/goreleaser/goreleaser/v2@$(GORELEASER_VERSION) release --snapshot --clean

version: ## Print the version string that build would embed.
	@# Useful when reproducing a CI build locally, or when verifying that a
	@# tagged build picked up the expected git SHA.
	@echo "VERSION=$(VERSION)"
	@echo "GIT_SHA=$(GIT_SHA)"

# ---------------------------------------------------------------------------
# Local cluster + end-to-end. The kind targets shell out to scripts under
# scripts/ so the same logic is reachable from CI without going through
# Make (and so contributors can run the steps individually while
# debugging). All targets honor:
#
#   CLUSTER_NAME   kind cluster name (default: agentmoat-e2e)
#   KEEP_CLUSTER   set to 1 to keep the cluster after `make e2e`
#
# kind topology: a stock control-plane + a worker node built from
# kind/Dockerfile.gvisor-node (real runsc + containerd v2 shim baked in,
# labelled `runtime=gvisor`). `make kind-build` builds the worker image;
# `make kind-up` builds it implicitly before creating the cluster.
# ---------------------------------------------------------------------------

kind-build: ## Build the gVisor-enabled kind worker image (idempotent).
	@./scripts/build-gvisor-node.sh

kind-up: kind-build ## Bring up the local kind cluster used by `make e2e`.
	@./scripts/kind-up.sh

kind-down: ## Tear down the local kind cluster created by `make kind-up`.
	@./scripts/kind-down.sh

e2e: build ## Build the binary and run scripts/e2e.sh against a real kind cluster.
	@# The script handles cluster create/delete itself so iterating with
	@# KEEP_CLUSTER=1 reuses an existing cluster on subsequent runs.
	@./scripts/e2e.sh

scan: build ## Run `agentmoat scan` against the current kubeconfig context.
	@# `build` is .PHONY so Make always invokes it, but `go build` is
	@# itself incremental: a no-op run after no source change is fast.
	@# For non-default flags (e.g. --all-namespaces, --output json) just
	@# call `./bin/agentmoat scan --foo` directly; this target is the
	@# zero-flag convenience for local iteration.
	@./bin/agentmoat scan

mcp-smoke: build ## Drive a JSON-RPC session against agentmoat-mcp on the kind cluster.
	@# Assumes the kind cluster is already up (run `make kind-up` first).
	@# scripts/mcp-smoke.sh sends initialize + tools/call scan_cluster +
	@# tools/call propose_plan and asserts the result bodies parse as
	@# ScanReport and MigrationPlan respectively. Kept separate from
	@# `make e2e` so a CLI regression cannot block MCP iteration and
	@# vice versa.
	@./scripts/mcp-smoke.sh

offline-smoke: build ## Run the checks that need no cluster (scan -f, the --fail-on gate, patch, the GitHub Action script) on the built binary.
	@# scripts/offline-smoke.sh runs ./bin/agentmoat against the manifest
	@# fixtures in test/testdata/manifests and asserts exit codes and
	@# output. It runs `patch` on a copy of the fixtures in
	@# test/testdata/patch, and builds the Kustomize component that
	@# `patch --kustomize` writes. It needs jq, and no cluster: every run
	@# has KUBECONFIG set to a file that points at a dead server, and the
	@# script fails if that file's context name shows up in any output.
	@# CI runs it on every PR. kubectl and helm, when present, are used
	@# only for local renders (`kubectl kustomize`, `helm template`), and
	@# git only for `git apply`.
	@./scripts/offline-smoke.sh
	@# scripts/action-smoke.sh runs the script behind action.yml
	@# (scripts/github-action.sh) the way the action does, and checks
	@# the exit code, the job summary, the outputs, and the log. The log
	@# check is a model of the runner: no text from a manifest may reach
	@# the runner as a workflow command. It also needs curl and tar; helm
	@# and kubectl are optional.
	@./scripts/action-smoke.sh
