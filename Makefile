# Copyright © 2025-2026 Apple Inc. and the Containerization project authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#   https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Build configuration variables
BUILD_CONFIGURATION ?= debug
WARNINGS_AS_ERRORS ?= true

# Allow for a custom build cache directory
# By default this is left unset, and swift uses the default directory as `./.build`
# The `linux_run` target exports SCRATCH_ROOT inside of the container
SCRATCH_ROOT ?=
SCRATCH_PATH ?= $(if $(SCRATCH_ROOT),$(SCRATCH_ROOT)/build-containerization)
SWIFT_SCRATCH_FLAGS := $(if $(SCRATCH_PATH),--scratch-path $(SCRATCH_PATH))
# Extra swift build flags, appended last so callers can add to (rather than
# replace) the configuration above.
SWIFT_CONFIGURATION_EXTRA ?=
SWIFT_CONFIGURATION := $(if $(filter-out false,$(WARNINGS_AS_ERRORS)),-Xswiftc -warnings-as-errors) --disable-automatic-resolution $(SWIFT_SCRATCH_FLAGS) $(SWIFT_CONFIGURATION_EXTRA)

# Commonly used locations
UNAME_S := $(shell uname -s)
UNAME_M := $(shell uname -m)
KERNEL_ARCH := $(if $(filter $(UNAME_M),aarch64 arm64),arm64,$(UNAME_M))
# Candidate kernel filenames in bin/ (compiled vmlinuz first, kata-fetched vmlinux fallback).
ifeq ($(KERNEL_ARCH),x86_64)
KERNEL_CANDIDATES := bin/vmlinuz-x86_64 bin/vmlinux-x86_64
else
KERNEL_CANDIDATES := bin/vmlinux-$(KERNEL_ARCH)
endif
# In-repo KVM-capable kernel built by `make -C kernel` (vmlinuz for x86_64 bzImage,
# vmlinux for arm64 Image). linux-integration requires this; the kata-fetched
# kernel under bin/ does not enable KVM.
ifeq ($(KERNEL_ARCH),x86_64)
LINUX_INTEGRATION_KERNEL := kernel/vmlinuz-x86_64
else
LINUX_INTEGRATION_KERNEL := kernel/vmlinux-$(KERNEL_ARCH)
endif

# Optional test-name filter for `make linux-integration`, e.g.
#   make linux-integration FILTER="pod hotplug"
# Comma-separated; a test is kept if its name contains ANY of the substrings.
FILTER ?=
linux_integration_filter = $(if $(strip $(FILTER)),--filter '$(strip $(FILTER))')
# `make linux-test FILTER=VolumeSubpathTests` passes FILTER to `swift test --filter`.
linux_test_filter = $(if $(strip $(FILTER)),--filter '$(strip $(FILTER))')
ifeq ($(UNAME_S),Darwin)
SWIFT ?= /usr/bin/swift
else
SWIFT ?= swift
endif

ROOT_DIR := $(shell git rev-parse --show-toplevel)
BUILD_BIN_DIR = $(shell $(SWIFT) build -c $(BUILD_CONFIGURATION) $(SWIFT_SCRATCH_FLAGS) --show-bin-path)
COV_DATA_DIR = $(shell $(SWIFT) test --show-coverage-path | xargs dirname)
COV_REPORT_DIR = $(ROOT_DIR)/code-coverage-report
# swiftbuild emits one bundle per test target; native emits containerizationPackageTests.xctest.
COV_TEST_BIN = $(addprefix -object ,$(wildcard $(BUILD_BIN_DIR)/*.xctest/Contents/MacOS/*))
COV_IGNORE = --ignore-filename-regex=".build/" \
	--ignore-filename-regex=".pb.swift" \
	--ignore-filename-regex=".proto" \
	--ignore-filename-regex=".grpc.swift"

# Variables for libarchive integration
LIBARCHIVE_UPSTREAM_REPO := https://github.com/libarchive/libarchive
LIBARCHIVE_UPSTREAM_VERSION := v3.7.7
LIBARCHIVE_LOCAL_DIR := workdir/libarchive

KATA_BINARY_PACKAGE := https://github.com/kata-containers/kata-containers/releases/download/3.17.0/kata-static-3.17.0-arm64.tar.xz
# SHA256 of the tarball above. The release publishes no checksum, so this is the hash of the downloaded asset, which
# matched an earlier download of it. Bump alongside KATA_BINARY_PACKAGE.
KATA_SHA256 := 647c7612e6edf789d5e14698c48c99d8bac15ad139ffaa1c8bb7d229f748d181
# SHA256 of vmlinux.container inside the tarball above. `fetch-default-kernel` checks the kernel in .local/ against it,
# so a kernel left there by an earlier run is replaced. Bump alongside KATA_BINARY_PACKAGE.
KATA_KERNEL_SHA256 := 67bac9f416af4cdc9b151e4ba4962d6515e0ad7acc53816761cf964aa6af6ea0
CLOUD_HYPERVISOR_VERSION := v52.0
CLOUD_HYPERVISOR_REPO := https://github.com/cloud-hypervisor/cloud-hypervisor.git
CLOUD_HYPERVISOR_URL := https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/$(CLOUD_HYPERVISOR_VERSION)/cloud-hypervisor-static-aarch64
# SHA256 of the v52.0 aarch64 static binary (verified locally from the
# upstream release artifact). Bump alongside CLOUD_HYPERVISOR_VERSION.
CLOUD_HYPERVISOR_SHA256 := bf004ddc1a148f47caa87ac49a783b8dbd6bf9bc27abe522ed197df7b982d3b1

# virtiofsd source pin. v1.13.3 is the revision
# scripts/patches/virtiofsd-skip-cap-drop-with-sandbox-none.patch targets;
# `make build-virtiofsd` fails loudly if the patch stops applying.
VIRTIOFSD_VERSION := v1.13.3
VIRTIOFSD_REPO := https://gitlab.com/virtio-fs/virtiofsd.git

RUNC_VERSION := v1.5.1
RUNC_ASSET_ARCH := $(if $(filter $(KERNEL_ARCH),arm64),arm64,amd64)
RUNC_URL := https://github.com/opencontainers/runc/releases/download/$(RUNC_VERSION)/runc.$(RUNC_ASSET_ARCH)
# SHA256 of the pinned static release binaries, from the PGP-signed
# runc.sha256sum manifest of the $(RUNC_VERSION) release. Bump alongside
# RUNC_VERSION.
RUNC_SHA256_arm64 := ca70e7dbd6616ca782a59b5d3ac86909123fdaa9fa3f89dcf29051c70eee7ce9
RUNC_SHA256_amd64 := 177df879d50c913eb205e898d5c1c05a18f574053c0ce5524c471208eaf06f6f
RUNC_SHA256 := $(RUNC_SHA256_$(RUNC_ASSET_ARCH))
# Staged into the initfs at /sbin/runc when present. Opt-in: `make fetch-runc`.
RUNC_BIN := bin/runc-$(KERNEL_ARCH)

SWIFT_VERSION := $(shell cat $(ROOT_DIR)/.swift-version)
SWIFT_SDK_URL := $(shell grep '^SWIFT_SDK_URL' vminitd/Makefile | head -1 | sed 's/.*:= *//')
SWIFT_SDK_CHECKSUM := $(shell grep '^SWIFT_SDK_CHECKSUM' vminitd/Makefile | head -1 | sed 's/.*:= *//')
LINUX_DEV_IMAGE := containerization-dev:$(SWIFT_VERSION)

# Use an alternative path (backed by a named volume) for the build cache
# when building products inside of a container
# LINUX_SCRATCH_ROOT is used for the build cache
# LINUX_SHARED_CACHE is used for the dependency cache
LINUX_BUILD_VOLUME := containerization-linux-build
LINUX_SCRATCH_ROOT := /build
LINUX_SHARED_CACHE := $(LINUX_SCRATCH_ROOT)/cache

# Honor whichever spelling of the proxy variables the caller exported.
# `:=` copies the value once. `?=` would leave the two names referring to
# each other when both are unset.
ifeq ($(origin http_proxy), undefined)
http_proxy := $(HTTP_PROXY)
endif
ifeq ($(origin HTTP_PROXY), undefined)
HTTP_PROXY := $(http_proxy)
endif
ifeq ($(origin https_proxy), undefined)
https_proxy := $(HTTPS_PROXY)
endif
ifeq ($(origin HTTPS_PROXY), undefined)
HTTPS_PROXY := $(https_proxy)
endif
ifeq ($(origin no_proxy), undefined)
no_proxy := $(NO_PROXY)
endif
ifeq ($(origin NO_PROXY), undefined)
NO_PROXY := $(no_proxy)
endif
# Forwarded into `container build` and `container run`. Empty values are omitted
# so an unset proxy does not override a value set inside the image build.
PROXY_BUILD_ARGS := \
	$(if $(HTTP_PROXY),--build-arg HTTP_PROXY="$(HTTP_PROXY)") \
	$(if $(HTTPS_PROXY),--build-arg HTTPS_PROXY="$(HTTPS_PROXY)") \
	$(if $(NO_PROXY),--build-arg NO_PROXY="$(NO_PROXY)") \
	$(if $(http_proxy),--build-arg http_proxy="$(http_proxy)") \
	$(if $(https_proxy),--build-arg https_proxy="$(https_proxy)") \
	$(if $(no_proxy),--build-arg no_proxy="$(no_proxy)")
PROXY_RUN_ENV := \
	$(if $(HTTP_PROXY),--env HTTP_PROXY="$(HTTP_PROXY)") \
	$(if $(HTTPS_PROXY),--env HTTPS_PROXY="$(HTTPS_PROXY)") \
	$(if $(NO_PROXY),--env NO_PROXY="$(NO_PROXY)") \
	$(if $(http_proxy),--env http_proxy="$(http_proxy)") \
	$(if $(https_proxy),--env https_proxy="$(https_proxy)") \
	$(if $(no_proxy),--env no_proxy="$(no_proxy)")

# Prints the flags `linux-image` and `linux_run` would receive.
# scripts/check-proxy-forwarding.sh uses this so the check does not build the image.
.PHONY: proxy-forwarding-args
proxy-forwarding-args:
	@printf 'BUILD %s\n' '$(PROXY_BUILD_ARGS)'
	@printf 'RUN %s\n' '$(PROXY_RUN_ENV)'

# Literal `,` for use inside $(call ...) arguments — bare commas are
# treated as the call's argument separator and split the value early.
comma := ,

# Run a command inside a Linux dev container.
# Requires 'container' (https://github.com/apple/container).
# Automatically builds the dev image if it doesn't exist.
#
# Bind-mounts $(ROOT_DIR)/.local/integration-cache → the dev container's
# appRoot (`~/.local/share/com.apple.containerization`) so cctl-populated
# imageStore content (e.g. `vminit:latest` from `make init`, plus images
# pulled by the integration suite like alpine) persists across `container
# run` invocations. Without this, every `make linux-integration` re-pulls
# alpine and re-imports vminit, which dominates per-suite ramp-up. The
# macOS path gets this for free because $HOME persists.
#
# $(1): bash command to run inside the container.
# $(2): optional extra flags for `container run` (empty by default). Use this
#       for linux-integration to pass `--kernel kernel/vmlinux-<arch>` so
#       /dev/kvm is exposed in the dev container's Linux VM (the kata kernel
#       fetched by `make fetch-default-kernel` does not enable KVM).
define linux_run
	@if ! command -v container > /dev/null 2>&1; then \
		echo "Error: 'container' CLI not found. Install from https://github.com/apple/container"; \
		exit 1; \
	fi
	@if ! container image list -q 2>/dev/null | grep -q "$(LINUX_DEV_IMAGE)"; then \
		echo "Building Linux dev container image..."; \
		$(MAKE) linux-image; \
	fi
	@mkdir -p $(ROOT_DIR)/.local/integration-cache
	@if ! container volume inspect $(LINUX_BUILD_VOLUME) > /dev/null 2>&1; then \
		echo "Creating Linux build volume $(LINUX_BUILD_VOLUME)..."; \
		container volume create $(LINUX_BUILD_VOLUME) > /dev/null; \
	fi
	@container run --tty --rm $(2) --memory 16gb --cpus 8 $(PROXY_RUN_ENV) \
		--env SCRATCH_ROOT=$(LINUX_SCRATCH_ROOT) \
		--env XDG_CACHE_HOME=$(LINUX_SHARED_CACHE) \
		-v $(ROOT_DIR):/workspace \
		-v $(LINUX_BUILD_VOLUME):$(LINUX_SCRATCH_ROOT) \
		-v $(ROOT_DIR)/.local/integration-cache:/root/.local/share/com.apple.containerization \
		-w /workspace $(LINUX_DEV_IMAGE) \
		bash -c "$(1)"
endef

include Protobuf.Makefile
.DEFAULT_GOAL := all

.PHONY: deps
deps:
ifeq ($(UNAME_S),Linux)
	sudo apt-get install -y libarchive-dev libbz2-dev liblzma-dev libssl-dev
else
	@echo "No additional dependencies required on $(UNAME_S)"
endif

ifeq ($(UNAME_S),Darwin)
.PHONY: linux-image
linux-image:
	@container build \
		--progress plain \
		-f images/linux-dev/Dockerfile \
		--build-arg SWIFT_VERSION=$(SWIFT_VERSION) \
		--build-arg SWIFT_SDK_URL=$(SWIFT_SDK_URL) \
		--build-arg SWIFT_SDK_CHECKSUM=$(SWIFT_SDK_CHECKSUM) $(PROXY_BUILD_ARGS) \
		-t $(LINUX_DEV_IMAGE) \
		.

.PHONY: linux-build
linux-build: LIBC ?= musl
linux-build:
ifeq ($(LIBC),all)
	$(call linux_run,make containerization && make core core-musl && make -C vminitd LIBC=glibc && make -C vminitd LIBC=musl && make init)
else
	$(call linux_run,make containerization && make core core-musl && make -C vminitd LIBC=$(LIBC) && make init)
endif

.PHONY: linux-test
linux-test:
	$(call linux_run,swift test $(SWIFT_CONFIGURATION) --scratch-path $(LINUX_SCRATCH_ROOT)/build-containerization $(linux_test_filter) && make core-test)

.PHONY: fetch-cloud-hypervisor-source
# Clone cloud-hypervisor at $(CLOUD_HYPERVISOR_VERSION) into
# .local/cloud-hypervisor. Full history on purpose — `git log -p` and
# `git blame` on the upstream source are the primary tools for working out
# why the REST surface behaves the way it does, and they need the history
# locally to work offline. No-op when a checkout is already there, so an
# existing clone keeps whatever revision you moved it to.
fetch-cloud-hypervisor-source:
ifeq (,$(wildcard .local/cloud-hypervisor/Cargo.toml))
	@mkdir -p .local
	@if [ -e .local/cloud-hypervisor ]; then \
		echo "ERROR: .local/cloud-hypervisor exists but has no Cargo.toml (interrupted clone?)." >&2; \
		echo "  inspect it, then 'rm -rf .local/cloud-hypervisor' and re-run" >&2; \
		exit 1; \
	fi
	git clone --branch $(CLOUD_HYPERVISOR_VERSION) $(CLOUD_HYPERVISOR_REPO) .local/cloud-hypervisor
endif

.PHONY: fetch-virtiofsd
# Clone virtiofsd at $(VIRTIOFSD_VERSION) into .local/virtiofsd. Same
# full-history rationale as fetch-cloud-hypervisor-source, and likewise a
# no-op when the checkout already exists.
fetch-virtiofsd:
ifeq (,$(wildcard .local/virtiofsd/Cargo.toml))
	@mkdir -p .local
	@if [ -e .local/virtiofsd ]; then \
		echo "ERROR: .local/virtiofsd exists but has no Cargo.toml (interrupted clone?)." >&2; \
		echo "  inspect it, then 'rm -rf .local/virtiofsd' and re-run" >&2; \
		exit 1; \
	fi
	git clone --branch $(VIRTIOFSD_VERSION) $(VIRTIOFSD_REPO) .local/virtiofsd
endif

.PHONY: build-cloud-hypervisor
# Build cloud-hypervisor from the patched source at .local/cloud-hypervisor and
# install it to bin/cloud-hypervisor. Runs inside the Linux dev container so the
# resulting binary is aarch64-linux-gnu and can run nested-virt under
# `container run --virtualization`. Installs build deps + rustup the first
# time. Forces HOME=/root since the container inherits the host HOME otherwise,
# which breaks rustup's $HOME/.cargo path.
#
# Clones the source via fetch-cloud-hypervisor-source when .local/cloud-hypervisor
# is absent. To build a different revision, check one out there yourself — the
# fetch leaves an existing clone alone.
build-cloud-hypervisor: fetch-cloud-hypervisor-source
	$(call linux_run,export HOME=/root && if ! command -v curl >/dev/null 2>&1; then apt-get update && apt-get install -y --no-install-recommends curl ca-certificates build-essential pkg-config libssl-dev; fi && if [ ! -x /root/.cargo/bin/cargo ]; then curl --proto =https --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain stable --profile minimal; fi && . /root/.cargo/env && cd .local/cloud-hypervisor && cargo build --release --bin cloud-hypervisor && cp target/release/cloud-hypervisor /workspace/bin/cloud-hypervisor && chmod +x /workspace/bin/cloud-hypervisor)

.PHONY: build-virtiofsd
# Build virtiofsd from the source at .local/virtiofsd and install it to
# bin/virtiofsd. Runs inside the Linux dev container so the resulting
# binary is aarch64-linux-gnu and matches the cloud-hypervisor binary
# built by `make build-cloud-hypervisor`.
#
# Clones the source via fetch-virtiofsd when .local/virtiofsd is absent, at
# the revision the patch below targets. To build a different revision, check
# one out there yourself — the fetch leaves an existing clone alone.
#
# virtiofsd has two hard build deps that aren't in the base dev image:
#   * libcap-ng-dev — capng crate is unconditional in [dependencies].
#   * libseccomp-dev — Cargo.toml has `default = ["seccomp"]` and
#     `[[bin]] required-features = ["seccomp"]`, and libseccomp-sys is a
#     -sys crate that links against the system library via pkg-config.
# Both are required even though we run with `--sandbox none` (capng is
# called for capability-drop at startup, before any sandbox setup).
#
# Before building, applies the patch at
# scripts/patches/virtiofsd-skip-cap-drop-with-sandbox-none.patch (see
# that file for rationale). Idempotent: skips if already applied via
# git apply --reverse --check.
#
# Sentinel for the apt-get block is libcap-ng + libseccomp via pkg-config
# (not `command -v curl`) so this target works correctly even after
# `build-cloud-hypervisor` has already installed curl in the same dev
# container.
build-virtiofsd: fetch-virtiofsd
	$(call linux_run,export HOME=/root && \
		if ! pkg-config --exists libcap-ng libseccomp 2>/dev/null; then \
			apt-get update && apt-get install -y --no-install-recommends \
				curl ca-certificates build-essential pkg-config libssl-dev \
				libcap-ng-dev libseccomp-dev; \
		fi && \
		if [ ! -x /root/.cargo/bin/cargo ]; then \
			curl --proto =https --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain stable --profile minimal; \
		fi && \
		. /root/.cargo/env && \
		cd /workspace/.local/virtiofsd && \
		if git apply --check /workspace/scripts/patches/virtiofsd-skip-cap-drop-with-sandbox-none.patch 2>/dev/null; then \
			git apply /workspace/scripts/patches/virtiofsd-skip-cap-drop-with-sandbox-none.patch && \
			echo 'applied virtiofsd cap-drop patch'; \
		elif git apply --reverse --check /workspace/scripts/patches/virtiofsd-skip-cap-drop-with-sandbox-none.patch 2>/dev/null; then \
			echo 'virtiofsd cap-drop patch already applied'; \
		else \
			echo 'ERROR: virtiofsd cap-drop patch does not apply cleanly' >&2; \
			exit 1; \
		fi && \
		cargo build --release && \
		cp target/release/virtiofsd /workspace/bin/virtiofsd && \
		chmod +x /workspace/bin/virtiofsd)

.PHONY: linux-integration
linux-integration:
ifeq (,$(wildcard bin/cloud-hypervisor))
	@echo "missing bin/cloud-hypervisor; run 'make fetch-cloud-hypervisor' first"
	@exit 1
endif
ifeq (,$(wildcard bin/virtiofsd))
	@echo "missing bin/virtiofsd; run 'make build-virtiofsd' first"
	@exit 1
endif
ifeq (,$(wildcard $(LINUX_INTEGRATION_KERNEL)))
	@echo "missing $(LINUX_INTEGRATION_KERNEL); run 'make -C kernel' first to build a KVM-capable kernel"
	@exit 1
endif
ifeq (,$(wildcard bin/containerization-integration))
	@echo "missing bin/containerization-integration; run 'make linux-build' first"
	@exit 1
endif
ifeq (,$(wildcard bin/initfs.ext4))
	@echo "missing bin/initfs.ext4; run 'make init' first (this also seeds the persistent imageStore at .local/integration-cache)"
	@exit 1
endif
	$(call linux_run,CONTAINERIZATION_RELAXED_SANDBOX=1 ./bin/containerization-integration --kernel ./$(LINUX_INTEGRATION_KERNEL) --ch-binary ./bin/cloud-hypervisor --virtiofsd-binary ./bin/virtiofsd --max-concurrency 1 $(linux_integration_filter),--kernel $(LINUX_INTEGRATION_KERNEL) --virtualization)

# Builds the x86_64 deployment tarball.
#
# Cross-compiles cctl, vminitd, cloud-hypervisor, and virtiofsd to
# x86_64-linux-musl inside the aarch64 Linux dev container (using the
# musl cross toolchain + static C deps installed by the dev image),
# packs an initfs.ext4 with the x86_64 vminitd inside, and emits
# bin/containerization-x86_64-<sha>.tar.gz.
#
# Depends on linux-image so that Dockerfile / build-musl-x86_64-deps.sh
# changes are picked up automatically. `container build` is cheap when
# layers are cached, so the no-change path is a few seconds of overhead.
#
# Prereqs:
#   * .local/cloud-hypervisor and .local/virtiofsd source checkouts, cloned
#     by fetch-cloud-hypervisor-source / fetch-virtiofsd if not already there.
#   * kernel/vmlinuz-x86_64 (preferred) or kernel/vmlinux-x86_64 present.
#     Build via `make -C kernel TARGET_ARCH=x86_64` (or `make -C kernel x86_64`).
#     The script fails hard if neither is present.
.PHONY: dist-x86_64
dist-x86_64: linux-image fetch-cloud-hypervisor-source fetch-virtiofsd
	$(call linux_run,./scripts/build-dist-x86_64.sh)
endif

.PHONY: all
all: containerization
all: init

.PHONY: release
release: BUILD_CONFIGURATION = release
release: all

.PHONY: containerization
containerization:
	@echo Building containerization binaries...
	@$(SWIFT) --version
	@$(SWIFT) build -c $(BUILD_CONFIGURATION) $(SWIFT_CONFIGURATION)

	@echo Copying containerization binaries...
	@mkdir -p bin
	@install "$(BUILD_BIN_DIR)/cctl" ./bin/
	@install "$(BUILD_BIN_DIR)/containerization-integration" ./bin/
ifeq ($(UNAME_S),Darwin)
	@echo Signing containerization binaries...
	@codesign --force --sign - --timestamp=none --entitlements=signing/vz.entitlements bin/cctl
	@codesign --force --sign - --timestamp=none --entitlements=signing/vz.entitlements bin/containerization-integration
endif

# Shell fragments run inside the Linux dev container (see linux_run). Kept as
# variables so `vminitd` (compile only) and `init` (compile + build the initfs
# in a single container run) don't duplicate the command.
VMINITD_BUILD_CMD = make -C vminitd BUILD_CONFIGURATION=$(BUILD_CONFIGURATION) WARNINGS_AS_ERRORS=$(WARNINGS_AS_ERRORS)
INITFS_BUILD_CMD = ./scripts/build-initfs.sh --vminitd vminitd/bin/vminitd --vmexec vminitd/bin/vmexec --ext4 bin/initfs.ext4 --tar bin/init.rootfs.tar.gz $(if $(wildcard $(RUNC_BIN)),--runc $(RUNC_BIN))

.PHONY: init
ifeq ($(UNAME_S),Darwin)
# Compile the guest and build the initfs (ext4 + rootfs tar) in a single dev
# container run — where mkfs/loop-mount live — then create the vminit:latest
# OCI image natively from the tar. The container's output is the finished
# initfs, not raw binaries.
init: containerization
	@mkdir -p ./bin
	$(call linux_run,$(VMINITD_BUILD_CMD) && $(INITFS_BUILD_CMD))
	@"$(MAKE)" init-image
else
init: containerization
	@mkdir -p ./bin
	@$(VMINITD_BUILD_CMD)
	@$(INITFS_BUILD_CMD)
	@"$(MAKE)" init-image
endif

# Create the vminit:latest OCI image from the container-built rootfs tar, using
# the native cctl. Split out from `init` so CI can create the image after
# downloading the initfs artifact built by the Linux container job — no
# apple/container needed on the macOS runner. The integration suite and the
# release ghcr push consume this image.
.PHONY: init-image
init-image:
	@echo Creating vminit:latest image...
	@rm -f bin/init.block
	@./bin/cctl rootfs create \
		--image vminit:latest \
		--label org.opencontainers.image.source=https://github.com/apple/containerization \
		bin/init.rootfs.tar.gz

.PHONY: vminitd
ifeq ($(UNAME_S),Darwin)
# On macOS, vminitd/vmexec are static musl Linux binaries. Rather than
# cross-compiling on the host (which used to require Swiftly + the Static
# Linux SDK via `make cross-prep`), build them inside the Linux dev container
# via `linux_run` — the same model `build-cloud-hypervisor` uses. The dev
# image bakes in the Static Linux SDK, and the /workspace mount makes the
# resulting binaries visible on the host at vminitd/bin/.
vminitd:
	@mkdir -p ./bin
	$(call linux_run,$(VMINITD_BUILD_CMD))
else
vminitd:
	@mkdir -p ./bin
	@$(VMINITD_BUILD_CMD)
endif

CORE_MAKE = "$(MAKE)" -C ContainerizationCore BUILD_CONFIGURATION=$(BUILD_CONFIGURATION) WARNINGS_AS_ERRORS=$(WARNINGS_AS_ERRORS)

.PHONY: core
core:
	@$(CORE_MAKE)

.PHONY: core-test
core-test:
	@$(CORE_MAKE) test

.PHONY: core-musl
core-musl:
	@$(CORE_MAKE) musl

# Runs the dependency allowlist check on ContainerizationCore, then on the
# fixtures under scripts/testdata/core-deps: pass must pass, fail-* must fail.
.PHONY: core-check-deps
core-check-deps:
	@./scripts/check-core-deps.sh ContainerizationCore
	@if ! ./scripts/check-core-deps.sh scripts/testdata/core-deps/pass > /dev/null; then \
		echo "check-core-deps.sh rejected scripts/testdata/core-deps/pass"; \
		exit 1; \
	fi
	@for fixture in scripts/testdata/core-deps/fail-*; do \
		if ./scripts/check-core-deps.sh "$$fixture" > /dev/null 2>&1; then \
			echo "check-core-deps.sh accepted $$fixture"; \
			exit 1; \
		fi; \
	done

.PHONY: update-libarchive-source
update-libarchive-source:
	@echo Updating the libarchive source files...
	@git clone $(LIBARCHIVE_UPSTREAM_REPO) --depth 1 --branch $(LIBARCHIVE_UPSTREAM_VERSION) "$(LIBARCHIVE_LOCAL_DIR)"
	@cp "$(LIBARCHIVE_LOCAL_DIR)/libarchive/archive_entry.h" Sources/ContainerizationArchive/CArchive/include
	@cp "$(LIBARCHIVE_LOCAL_DIR)/libarchive/archive.h" Sources/ContainerizationArchive/CArchive/include
	@cp "$(LIBARCHIVE_LOCAL_DIR)/COPYING" Sources/ContainerizationArchive/CArchive/COPYING
	@rm -rf "$(LIBARCHIVE_LOCAL_DIR)"

.PHONY: test
test:
	@echo Testing all test targets...
	@$(SWIFT) test --enable-code-coverage $(SWIFT_CONFIGURATION) $(if $(strip $(FILTER)),--filter '$(strip $(FILTER))')

.PHONY: coverage
coverage: test
	@echo Generating code coverage report...
	@rm -rf $(COV_REPORT_DIR)
	@mkdir -p $(COV_REPORT_DIR)
	@xcrun llvm-cov show --compilation-dir=`pwd` \
		-instr-profile=$(COV_DATA_DIR)/default.profdata \
		$(COV_IGNORE) \
		--format=html \
		-output-dir=$(COV_REPORT_DIR)/html \
		$(COV_TEST_BIN)
	@xcrun llvm-cov export --compilation-dir=`pwd` \
		-instr-profile=$(COV_DATA_DIR)/default.profdata \
		$(COV_IGNORE) \
		-format=text \
		$(COV_TEST_BIN) > $(COV_REPORT_DIR)/coverage.json
	@echo Code coverage report generated: $(COV_REPORT_DIR)/html/index.html
	@echo Code coverage JSON generated: $(COV_REPORT_DIR)/coverage.json
	@echo ""
	@echo "Coverage summary:"
	@jq -r '.data[0].totals as $$t | \
		"  lines:     \($$t.lines.percent | . * 100 | round | . / 100)% (\($$t.lines.covered) of \($$t.lines.count))\n" + \
		"  functions: \($$t.functions.percent | . * 100 | round | . / 100)% (\($$t.functions.covered) of \($$t.functions.count))\n" + \
		"  regions:   \($$t.regions.percent | . * 100 | round | . / 100)% (\($$t.regions.covered) of \($$t.regions.count))"' \
		$(COV_REPORT_DIR)/coverage.json

.PHONY: integration
integration:
	@kernel="$$(for f in $(KERNEL_CANDIDATES); do [ -f $$f ] && echo $$f && break; done)"; \
	if [ -z "$$kernel" ]; then \
		echo "No kernel found. Looked for: $(KERNEL_CANDIDATES). See fetch-default-kernel target or build via kernel/Makefile."; \
		exit 1; \
	fi; \
	echo "Running the integration tests with kernel $$kernel..."; \
	./bin/containerization-integration --kernel "$$kernel" $(linux_integration_filter)

.PHONY: fetch-default-kernel
fetch-default-kernel:
	@mkdir -p .local/ bin/
	@# Check the tarball every time, so a copy left by an earlier run is never trusted. Download it to a .tmp path and
	@# only move it into place after the checksum passes, since the checks below are presence-only.
	@if [ -f .local/kata.tar.gz ] && [ "$$(shasum -a 256 .local/kata.tar.gz | awk '{print $$1}')" = "$(KATA_SHA256)" ]; then \
		true; \
	else \
		curl -fSsL -o .local/kata.tar.gz.tmp $(KATA_BINARY_PACKAGE) || { rm -f .local/kata.tar.gz.tmp; exit 1; }; \
		actual=$$(shasum -a 256 .local/kata.tar.gz.tmp | awk '{print $$1}'); \
		if [ "$$actual" != "$(KATA_SHA256)" ]; then \
			echo "ERROR: kata tarball checksum mismatch" >&2; \
			echo "  expected: $(KATA_SHA256)" >&2; \
			echo "  actual:   $$actual" >&2; \
			rm -f .local/kata.tar.gz.tmp; \
			exit 1; \
		fi; \
		mv .local/kata.tar.gz.tmp .local/kata.tar.gz; \
	fi
	@if [ ! -f .local/vmlinux-$(KERNEL_ARCH) ] || [ "$$(shasum -a 256 .local/vmlinux-$(KERNEL_ARCH) | awk '{print $$1}')" != "$(KATA_KERNEL_SHA256)" ]; then \
		tar -zxf .local/kata.tar.gz -C .local/ --strip-components=1; \
		cp -L .local/opt/kata/share/kata-containers/vmlinux.container .local/vmlinux-$(KERNEL_ARCH); \
		actual=$$(shasum -a 256 .local/vmlinux-$(KERNEL_ARCH) | awk '{print $$1}'); \
		if [ "$$actual" != "$(KATA_KERNEL_SHA256)" ]; then \
			echo "ERROR: kata kernel checksum mismatch" >&2; \
			echo "  expected: $(KATA_KERNEL_SHA256)" >&2; \
			echo "  actual:   $$actual" >&2; \
			exit 1; \
		fi; \
	fi
	@if [ ! -f bin/vmlinux-$(KERNEL_ARCH) ]; then \
		cp .local/vmlinux-$(KERNEL_ARCH) bin/vmlinux-$(KERNEL_ARCH); \
	fi

.PHONY: fetch-cloud-hypervisor
fetch-cloud-hypervisor:
	@mkdir -p bin
	@curl -SsL -o bin/cloud-hypervisor $(CLOUD_HYPERVISOR_URL)
	@actual=$$(shasum -a 256 bin/cloud-hypervisor | awk '{print $$1}'); \
	if [ "$$actual" != "$(CLOUD_HYPERVISOR_SHA256)" ]; then \
		echo "ERROR: cloud-hypervisor checksum mismatch" >&2; \
		echo "  expected: $(CLOUD_HYPERVISOR_SHA256)" >&2; \
		echo "  actual:   $$actual" >&2; \
		rm -f bin/cloud-hypervisor; \
		exit 1; \
	fi
	@chmod +x bin/cloud-hypervisor

.PHONY: fetch-runc
# Downloads to a .tmp path and only moves it into place after the checksum
# passes: nothing downstream re-validates the binary, it is staged into the
# initfs by presence alone.
fetch-runc:
	@mkdir -p bin
	@curl -fSsL -o $(RUNC_BIN).tmp $(RUNC_URL)
	@actual=$$(shasum -a 256 $(RUNC_BIN).tmp | awk '{print $$1}'); \
	if [ "$$actual" != "$(RUNC_SHA256)" ]; then \
		echo "ERROR: runc checksum mismatch" >&2; \
		echo "  expected: $(RUNC_SHA256)" >&2; \
		echo "  actual:   $$actual" >&2; \
		rm -f $(RUNC_BIN).tmp; \
		exit 1; \
	fi
	@chmod +x $(RUNC_BIN).tmp
	@mv $(RUNC_BIN).tmp $(RUNC_BIN)

.PHONY: check
check: swift-fmt-check check-licenses core-check-deps

.PHONY: fmt
fmt: swift-fmt update-licenses

.PHONY: swift-fmt
SWIFT_SRC = $(shell find . -type f -name '*.swift' -not -path "*/.*" -not -path "*.pb.swift" -not -path "*.grpc.swift" -not -path "*/checkouts/*")
swift-fmt:
	@echo Applying the standard code formatting...
	@$(SWIFT) format --recursive --configuration .swift-format -i $(SWIFT_SRC)

swift-fmt-check:
	@echo Checking code formatting compliance...
	@$(SWIFT) format lint --recursive --strict --configuration .swift-format-nolint $(SWIFT_SRC)

.PHONY: update-licenses
update-licenses:
	@echo Updating license headers...
	@./scripts/ensure-hawkeye-exists.sh
	@.local/bin/hawkeye format --fail-if-unknown --fail-if-updated false

.PHONY: check-licenses
check-licenses:
	@echo Checking license headers existence in source files...
	@./scripts/ensure-hawkeye-exists.sh
	@.local/bin/hawkeye check --fail-if-unknown

.PHONY: pre-commit
pre-commit:
	   cp Scripts/pre-commit.fmt .git/hooks
	   touch .git/hooks/pre-commit
	   cat .git/hooks/pre-commit | grep -v 'hooks/pre-commit\.fmt' > /tmp/pre-commit.new || true
	   echo 'PRECOMMIT_NOFMT=$${PRECOMMIT_NOFMT} $$(git rev-parse --show-toplevel)/.git/hooks/pre-commit.fmt' >> /tmp/pre-commit.new
	   mv /tmp/pre-commit.new .git/hooks/pre-commit
	   chmod +x .git/hooks/pre-commit

.PHONY: serve-docs
serve-docs:
	@echo 'to browse: open http://127.0.0.1:8000/containerization/documentation/'
	@rm -rf _serve
	@mkdir -p _serve
	@cp -a _site _serve/containerization
	@python3 -m http.server --bind 127.0.0.1 --directory ./_serve

.PHONY: docs
docs:
	@echo Updating API documentation...
	@rm -rf _site
	@scripts/make-docs.sh _site containerization

.PHONY: cleancontent
cleancontent:
	@echo Cleaning the content...
	@rm -rf ~/Library/Application\ Support/com.apple.containerization

.PHONY: cleanlinux
cleanlinux:
	@echo Cleaning Linux build files...
	@container image delete --force $(LINUX_DEV_IMAGE) > /dev/null 2>&1 || true
	@container volume delete $(LINUX_BUILD_VOLUME) > /dev/null 2>&1 || true

.PHONY: clean
clean: cleanlinux
	@echo Cleaning build files...
	@rm -rf bin/
	@rm -rf _site/
	@rm -rf _serve/
	@rm -rf $(COV_REPORT_DIR)
	@$(SWIFT) package clean
	@"$(MAKE)" -C vminitd clean
	@"$(MAKE)" -C ContainerizationCore clean
