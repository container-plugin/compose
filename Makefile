SWIFT ?= swift
CONFIGURATION ?= release
PREFIX ?= $(shell if command -v container >/dev/null; then dirname "$$(dirname "$$(command -v container)")"; else printf '/usr/local'; fi)
PLUGIN_DIR ?= $(PREFIX)/libexec/container-plugins
DESTDIR ?=

.PHONY: all build test lint format check install uninstall package test-package test-fixture-cleanup test-compare-fds test-compare-lifetime
.PHONY: compare compare-all compare-pinned compare-extra compare-yaml compare-cli compare-upstream compare-loader compare-examples compare-modes compare-loader-modes compare-hashes compare-listings
.PHONY: smoke smoke-build smoke-buildx smoke-oci smoke-oci-transport smoke-image-push smoke-digests diagnose-apple

all: build

build:
	$(SWIFT) build -c $(CONFIGURATION) --product compose

test:
	$(SWIFT) test
	@$(MAKE) test-fixture-cleanup test-compare-lifetime

test-fixture-cleanup:
	@scripts/test-fixture-cleanup.sh "$(SWIFT)"

test-compare-lifetime:
	$(SWIFT) build --product compose-compare
	@python3 -B scripts/test-comparator-lifetime.py "$$($(SWIFT) build --show-bin-path)/compose-compare"

lint:
	$(SWIFT) format lint --strict --recursive Sources Tests Package.swift scripts/*.swift
	shellcheck scripts/*.sh

format:
	$(SWIFT) format format --in-place --recursive Sources Tests Package.swift scripts/*.swift

check: lint test test-package

install: build
	@scripts/install.sh install "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)" "$(DESTDIR)$(PLUGIN_DIR)"

uninstall:
	@scripts/install.sh uninstall "" "$(DESTDIR)$(PLUGIN_DIR)"

package: build
	@scripts/install.sh install "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)" ".build/package"
	/usr/bin/tar --no-mac-metadata --no-xattrs --no-fflags \
		--uid 0 --uname root --gid 0 --gname wheel \
		-C .build/package -czf .build/container-compose.tar.gz compose

test-package: package
	@scripts/test-install.sh "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)" .build/container-compose.tar.gz

compare:
	$(SWIFT) build --product compose
	@scripts/compare.sh "$$($(SWIFT) build --show-bin-path)/compose"

compare-pinned:
	@SWIFT="$(SWIFT)" DOCKER_COMPOSE_CHECKOUT="$(DOCKER_COMPOSE_CHECKOUT)" scripts/compare-pinned.sh $(MAKE) compare-all

compare-all: compare-cli
compare-extra compare-yaml: build
compare-all compare-extra compare-yaml:
	@set -e; binary="$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose"; \
	mode="--$(patsubst compare-%,%,$@)"; \
	if [ "$$mode" = --all ]; then scripts/compare.sh "$$binary"; fi; \
	scripts/compare.sh "$$binary" --upstream $(if $(DOCKER_COMPOSE_CHECKOUT),"$(DOCKER_COMPOSE_CHECKOUT)") "$$mode"; \
	scripts/compare.sh "$$binary" --loader $(if $(COMPOSE_GO_CHECKOUT),"$(COMPOSE_GO_CHECKOUT)") "$$mode"; \
	scripts/compare.sh "$$binary" --spec $(if $(COMPOSE_SPEC_CHECKOUT),"$(COMPOSE_SPEC_CHECKOUT)") "$$mode"; \
	scripts/compare.sh "$$binary" --inline $(if $(COMPOSE_GO_CHECKOUT),"$(COMPOSE_GO_CHECKOUT)") "$$mode"

compare-cli: build
	@scripts/compare-cli.sh "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose"

compare-upstream: build
	@scripts/compare.sh "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose" --upstream $(if $(DOCKER_COMPOSE_CHECKOUT),"$(DOCKER_COMPOSE_CHECKOUT)")

test-compare-fds: build
	$(SWIFT) build --product compose-compare
	@set -e; comparator="$$($(SWIFT) build --show-bin-path)/compose-compare"; \
	binary="$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose"; \
	ulimit -n 128; COMPOSE_COMPARE_JOBS=2 "$$comparator" "$$binary" --upstream $(if $(DOCKER_COMPOSE_CHECKOUT),"$(DOCKER_COMPOSE_CHECKOUT)")

compare-loader: build
	@scripts/compare.sh "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose" --loader $(if $(COMPOSE_GO_CHECKOUT),"$(COMPOSE_GO_CHECKOUT)")

compare-examples: build
	@scripts/compare.sh "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose" --spec $(if $(COMPOSE_SPEC_CHECKOUT),"$(COMPOSE_SPEC_CHECKOUT)")
	@scripts/compare.sh "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose" --inline $(if $(COMPOSE_GO_CHECKOUT),"$(COMPOSE_GO_CHECKOUT)")

compare-modes: build
	@scripts/compare.sh "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose" --upstream $(if $(DOCKER_COMPOSE_CHECKOUT),"$(DOCKER_COMPOSE_CHECKOUT)") --modes

compare-loader-modes: build
	@scripts/compare.sh "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose" --loader $(if $(COMPOSE_GO_CHECKOUT),"$(COMPOSE_GO_CHECKOUT)") --modes

compare-hashes: build
	@scripts/compare.sh "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose" --upstream $(if $(DOCKER_COMPOSE_CHECKOUT),"$(DOCKER_COMPOSE_CHECKOUT)") --hashes
	@scripts/compare.sh "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose" --loader $(if $(COMPOSE_GO_CHECKOUT),"$(COMPOSE_GO_CHECKOUT)") --hashes

compare-listings: build
	@scripts/compare.sh "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose" --upstream $(if $(DOCKER_COMPOSE_CHECKOUT),"$(DOCKER_COMPOSE_CHECKOUT)") --listings
	@scripts/compare.sh "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose" --loader $(if $(COMPOSE_GO_CHECKOUT),"$(COMPOSE_GO_CHECKOUT)") --listings

smoke:
	@scripts/smoke.sh
	@scripts/smoke-native.sh
	@scripts/smoke-files.sh
	@scripts/smoke-oneoff.sh
	@scripts/smoke-launch-proxy.sh
	@scripts/smoke-shared-volumes.sh
	@scripts/smoke-reconcile.sh
	@scripts/smoke-volume-init.sh
	@scripts/smoke-bind-volumes.sh
	@scripts/smoke-image-mounts.sh
	@scripts/smoke-init.sh
	@scripts/smoke-jobs.sh
	@scripts/smoke-job-volumes.sh
	@scripts/smoke-operations.sh
	@scripts/smoke-copy.sh
	@scripts/smoke-copy-read-only.sh
	@scripts/smoke-commit.sh
	@scripts/smoke-restart.sh
	@scripts/smoke-foreground.sh
	@scripts/smoke-health-diagnostics.sh
	@scripts/smoke-health-diagnostics.sh --one-off
	@scripts/smoke-exit.sh
	@python3 scripts/smoke-wait-live.py
	@scripts/smoke-attach.sh
	@python3 scripts/smoke-attach-resize.py
	@scripts/smoke-observation.sh
	@scripts/smoke-logging.sh
	@scripts/smoke-pause.sh
	@scripts/smoke-network.sh
	@scripts/smoke-network-options.sh
	@python3 scripts/smoke-ports.py
	@scripts/smoke-provider-recovery.sh
	@scripts/smoke-provider.sh
	@python3 scripts/smoke-loopback.py
	@scripts/smoke-models.sh

smoke-build:
	@scripts/smoke-build.sh
	@scripts/smoke-build-cache.sh
	@scripts/smoke-image-health.sh
	@scripts/smoke-image-volumes.sh
	@scripts/smoke-copy-minimal.sh
	@scripts/smoke-build-sources.sh
	@scripts/smoke-launch.sh
	@scripts/smoke-bridge.sh

smoke-buildx:
	@scripts/smoke-buildx.sh "$(BUILDER)"

smoke-oci:
	@scripts/smoke-oci.sh

smoke-oci-transport: build
	@python3 scripts/smoke-oci-transport.py "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose" $(if $(DOCKER_PLUGIN_DIR),--docker-plugin-dir "$(DOCKER_PLUGIN_DIR)")
	@python3 scripts/smoke-oci-transport.py --https-only "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose"

smoke-image-push: build
	@python3 scripts/smoke-image-push.py --compose "$$($(SWIFT) build -c $(CONFIGURATION) --show-bin-path)/compose"

smoke-digests:
	@scripts/smoke-digests.sh

diagnose-apple:
	@scripts/diagnose-apple.sh
