# Copyright © 2026 Apple Inc. and the Containerization project authors.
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

BUILD_CONFIGURATION ?= debug
WARNINGS_AS_ERRORS ?= true

ifeq ($(shell uname -s),Darwin)
SWIFT ?= /usr/bin/swift
else
SWIFT ?= swift
endif

# MUSL_ARCH selects the Static Linux SDK triple ($(MUSL_ARCH)-swift-linux-musl).
ifndef MUSL_ARCH
UNAME_M := $(shell uname -m)
ifeq ($(UNAME_M),arm64)
MUSL_ARCH := aarch64
else ifeq ($(UNAME_M),aarch64)
MUSL_ARCH := aarch64
else
MUSL_ARCH := x86_64
endif
endif

SCRATCH_ROOT ?=
SCRATCH_PATH ?= $(if $(SCRATCH_ROOT),$(SCRATCH_ROOT)/build-containerization-core)
SWIFT_CONFIGURATION := $(if $(filter-out false,$(WARNINGS_AS_ERRORS)),-Xswiftc -warnings-as-errors) --disable-automatic-resolution $(if $(SCRATCH_PATH),--scratch-path $(SCRATCH_PATH))

.DEFAULT_GOAL := all

.PHONY: all
all:
	@echo Building ContainerizationCore...
	@$(SWIFT) build -c $(BUILD_CONFIGURATION) $(SWIFT_CONFIGURATION)

.PHONY: test
test:
	@echo Testing ContainerizationCore...
	@$(SWIFT) test $(SWIFT_CONFIGURATION)

.PHONY: musl
musl:
	@echo Building ContainerizationCore for $(MUSL_ARCH)-swift-linux-musl...
	@$(SWIFT) build -c $(BUILD_CONFIGURATION) $(SWIFT_CONFIGURATION) --swift-sdk $(MUSL_ARCH)-swift-linux-musl

.PHONY: clean
clean:
	@echo Cleaning the ContainerizationCore build files...
	@rm -rf .build $(SCRATCH_PATH)
