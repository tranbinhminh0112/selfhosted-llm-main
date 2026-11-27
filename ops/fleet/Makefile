# ops/fleet/Makefile -- package and ship the worker "stack" tarball.
#
# A worker boots from a stock DLAMI and installs everything from ONE tarball in
# S3 (see worker/bootstrap.sh). This Makefile is the only thing that builds it,
# so the layout below IS the contract with bootstrap.sh:
#
#   stack/bin/*             -> /usr/local/bin/            (0755)
#   stack/patches/*         -> /opt/llmstack/patches/
#   stack/profiles/*.env    -> /opt/llmstack/profiles/
#   stack/systemd/*.service -> /etc/systemd/system/
#   stack/nginx-worker.conf -> /opt/llmstack/nginx-worker.conf
#   stack/mooncake.json     -> /opt/llmstack/mooncake.json (segment size set per profile)
#   stack/README.md         -> /opt/llmstack/README-worker.md
#   stack/STACK_VERSION     -> /opt/llmstack/STACK_VERSION, tag glm-stack-version
#
# Usage (owner, with their AWS profile):
#   make -C ops/fleet lint stack-tarball
#   AWS_PROFILE=<owner> make -C ops/fleet stack-upload          # <sha> + latest
#   AWS_PROFILE=<owner> make -C ops/fleet stack-list
# Workers pick up stack/latest.tar.gz on their next boot (hunter stop/start).
SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DELETE_ON_ERROR:

REPO   := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../..)
BOX    := $(REPO)/ops/box
WORKER := $(REPO)/ops/fleet/worker
DIST   := $(REPO)/ops/fleet/dist
BUCKET ?= vd-glm-artifacts
SHELLCHECK ?= $(HOME)/miniconda3/bin/shellcheck

# Version = short sha, "-dirty" when the packaged trees have uncommitted edits,
# so a tarball built from a half-edited checkout can never pass as a release.
SHA     := $(shell git -C $(REPO) rev-parse --short HEAD)$(shell git -C $(REPO) diff --quiet -- ops/box ops/fleet/worker 2>/dev/null || echo -dirty)
TARBALL := $(DIST)/stack-$(SHA).tar.gz
STAGE   := $(DIST)/stage-$(SHA)

# bootstrap.sh is shipped too, as bin/worker-bootstrap.sh: the copy in the launch
# template runs only on the FIRST boot, after which worker-bootstrap.service runs
# the one from the last tarball -- so bootstrap fixes ship without a template change.
BIN_FILES     := $(BOX)/mooncake-master.sh $(BOX)/wait-for-mooncake-master.sh $(BOX)/wait-for-vram.sh \
                 $(BOX)/nvfp4-test/preflight.py $(BOX)/nvfp4-test/exclude-mtp-layer.py \
                 $(WORKER)/spot-watcher.sh $(WORKER)/restore-engine.sh

# PATCHES: source path on the left, SHIPPED NAME on the right, and the shipped
# name is load-bearing. bootstrap.sh:279 installs each file to
# /opt/llmstack/patches/$$(basename "$$f"), and a profile's PATCH_MOUNTS binds
# that exact path. So `install $(PATCH_FILES) patches/` -- which flattens to the
# source basename -- ships `mooncake_store_scheduler.py` where the profile wants
# `mooncake_store_scheduler-dsv41-0909.py`, and docker then CREATES A DIRECTORY
# at the missing source, mounts it over the Python module, and Restart=always
# turns that into an unattended crash loop. The verify-patches step below makes
# that unshippable rather than merely documented.
#
# Until 2026-09-23 this listed the GLM-era scheduler.py/unquantized.py, which no
# DeepSeek profile has mounted since 09-16 -- a tarball built any day since would
# have crash-looped a fresh worker.
PATCH_0909    := $(BOX)/patches/dsv41-0909/mooncake_store_scheduler.py
PATCH_0921    := $(BOX)/patches/dsv41-0921/deepseek_v41_tokenizer.py
PATCH_FILES   := $(PATCH_0909) $(PATCH_0921)
# Ship only profiles a worker could actually be launched with. Retired ones mark
# themselves `# RETIRED <date>` on line 1, so this is derived from the files and
# cannot drift the way a hardcoded list would. It also keeps the patch guard
# honest: hopper-fp8-tp8 and sm120-nvfp4-tp4 mount GLM-era patches that no
# DeepSeek worker has on disk, so shipping them would either fail the guard or
# force us to ship dead weight to every box.
PROFILE_FILES := $(shell grep -LE '^# RETIRED' $(wildcard $(WORKER)/profiles/*.env))
UNIT_FILES    := $(WORKER)/vllm-worker@.service $(WORKER)/spot-watcher.service \
                 $(WORKER)/restore-engine.service
ROOT_FILES    := $(WORKER)/nginx-worker.conf $(BOX)/mooncake.json $(WORKER)/README.md
SHELL_FILES   := $(WORKER)/bootstrap.sh $(WORKER)/spot-watcher.sh $(BOX)/mooncake-master.sh

.PHONY: stack-tarball stack-upload stack-list lint clean

stack-tarball: $(TARBALL)

$(TARBALL): $(BIN_FILES) $(PATCH_FILES) $(PROFILE_FILES) $(UNIT_FILES) $(ROOT_FILES) $(WORKER)/bootstrap.sh
	rm -rf "$(STAGE)"; mkdir -p "$(STAGE)/stack"/{bin,patches,profiles,systemd}
	install -m 0755 $(BIN_FILES) "$(STAGE)/stack/bin/"
	install -m 0755 "$(WORKER)/bootstrap.sh" "$(STAGE)/stack/bin/worker-bootstrap.sh"
	install -m 0644 "$(PATCH_0909)" "$(STAGE)/stack/patches/mooncake_store_scheduler-dsv41-0909.py"
	install -m 0644 "$(PATCH_0921)" "$(STAGE)/stack/patches/deepseek_v41_tokenizer-dsv41-0921.py"
	install -m 0644 $(PROFILE_FILES) "$(STAGE)/stack/profiles/"
	install -m 0644 $(UNIT_FILES) "$(STAGE)/stack/systemd/"
	install -m 0644 $(ROOT_FILES) "$(STAGE)/stack/"
	echo "$(SHA) $$(date -u +%FT%TZ)" > "$(STAGE)/stack/STACK_VERSION"
	@# Every /opt/llmstack/patches/... that any shipped profile mounts must exist
	@# in this tarball. Checked here, where it is a build failure, rather than on
	@# a fresh worker at 09:00, where it is an unattended crash loop.
	@missing=0; for prof in $(PROFILE_FILES); do \
	  for want in $$(sed -n 's#.*-v /opt/llmstack/patches/\([^:]*\):.*#\1#p' "$$prof"); do \
	    if [ -f "$(STAGE)/stack/patches/$$want" ]; then \
	      echo "   patch ok   $$(basename $$prof) -> $$want"; \
	    else \
	      echo "   PATCH MISSING: $$(basename $$prof) mounts $$want, not in the tarball" >&2; \
	      missing=$$((missing+1)); \
	    fi; \
	  done; \
	done; \
	[ "$$missing" = 0 ] || { echo "refusing to build: $$missing unshipped patch mount(s)" >&2; exit 1; }
	# root-owned, name-sorted: the same tree always packs to the same listing.
	tar --owner=0 --group=0 --numeric-owner --sort=name -czf "$@" -C "$(STAGE)" stack
	rm -rf "$(STAGE)"
	@echo "built $@"; tar -tzf "$@" | sed 's/^/   /'

# Both keys on purpose: <sha> is immutable history (roll back by re-pointing
# the glm-stack tag or copying it over latest); latest is what workers boot from.
stack-upload: $(TARBALL)
	aws s3 cp "$(TARBALL)" "s3://$(BUCKET)/stack/stack-$(SHA).tar.gz"
	aws s3 cp "s3://$(BUCKET)/stack/stack-$(SHA).tar.gz" "s3://$(BUCKET)/stack/latest.tar.gz"
	@echo "latest -> stack-$(SHA).tar.gz"

stack-list:
	aws s3 ls "s3://$(BUCKET)/stack/"

# What CI would run: syntax, shellcheck, unit files, nginx config (docker only).
# The units are verified against a staged root (--root) holding the scripts
# they ExecStart, because on a laptop /usr/local/bin/wait-for-vram.sh does not
# exist and verify would report only that. worker-bootstrap.service is embedded
# in bootstrap.sh (heredoc) and is extracted for the same check.
LINT_ROOT := $(DIST)/lint-root
lint:
	bash -n $(SHELL_FILES)
	$(SHELLCHECK) -S warning $(SHELL_FILES)
	rm -rf "$(LINT_ROOT)"; mkdir -p "$(LINT_ROOT)"/{usr/local/bin,usr/bin,etc/systemd/system}
	install -m 0755 $(BIN_FILES) "$(LINT_ROOT)/usr/local/bin/"
	install -m 0755 "$(WORKER)/bootstrap.sh" "$(LINT_ROOT)/usr/local/bin/worker-bootstrap.sh"
	printf '#!/bin/sh\n' > "$(LINT_ROOT)/usr/bin/docker"; chmod 0755 "$(LINT_ROOT)/usr/bin/docker"
	install -m 0644 $(UNIT_FILES) "$(LINT_ROOT)/etc/systemd/system/"
	awk "/<<'UNIT'/{p=1;next} /^UNIT\$$/{p=0} p" "$(WORKER)/bootstrap.sh" > "$(LINT_ROOT)/etc/systemd/system/worker-bootstrap.service"
	systemd-analyze verify --root="$(LINT_ROOT)" --recursive-errors=no "$(LINT_ROOT)"/etc/systemd/system/*.service
	rm -rf "$(LINT_ROOT)"
	@if command -v docker >/dev/null && docker info >/dev/null 2>&1; then \
	  docker run --rm -v "$(WORKER)/nginx-worker.conf:/etc/nginx/nginx.conf:ro" nginx:1.27-alpine nginx -t; \
	else echo "nginx -t skipped (no docker)"; fi
	@echo "lint OK"

clean:
	rm -rf "$(DIST)"
