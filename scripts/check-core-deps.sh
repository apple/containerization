#!/bin/bash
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

# Checks that a ContainerizationCore package depends only on allowed packages
# and that its Swift sources import only allowed modules. `import Foundation` is
# allowed only as the fallback of `#if canImport(FoundationEssentials)`, the form
# protoc-gen-swift generates.
#
# Usage: check-core-deps.sh <package-dir>

set -euo pipefail

if [ $# -ne 1 ]; then
    echo "usage: $0 <package-dir>" >&2
    exit 2
fi
package_dir="$1"

allowed_pins="swift-log swift-system
    swift-protobuf grpc-swift-2 grpc-swift-protobuf
    swift-collections"
allowed_imports="Swift _Concurrency Synchronization Darwin Glibc Musl Logging SystemPackage CSystem
    FoundationEssentials SwiftProtobuf GRPCCore GRPCProtobuf"
allowed_test_imports="Testing"

# Matches `import X`, `@testable import X`, `@_spi(S) import X`,
# `public import X` and `import struct X.Y`. Group 7 is the module name.
import_regex='^[[:space:]]*(@[A-Za-z_]+(\([^)]*\))?[[:space:]]+)*((public|package|internal|fileprivate|private)[[:space:]]+)?import[[:space:]]+((typealias|struct|class|enum|protocol|let|var|func)[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)'

failed=0

contains() {
    local list="$1"
    local word="$2"
    local item
    for item in $list; do
        if [ "$item" = "$word" ]; then
            return 0
        fi
    done
    return 1
}

check_pins() {
    local resolved="$package_dir/Package.resolved"
    local pin
    if [ ! -f "$resolved" ]; then
        return 0
    fi
    for pin in $(sed -n 's/^[[:space:]]*"identity"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$resolved"); do
        if ! contains "$allowed_pins" "$pin"; then
            echo "$resolved: package dependency '$pin' is not allowed" >&2
            failed=1
        fi
    done
}

own_modules() {
    local dir
    for dir in "$package_dir"/Sources/*/; do
        if [ -d "$dir" ]; then
            basename "$dir"
        fi
    done
}

check_imports() {
    local dir="$1"
    local allowed="$2"
    local file text fallback module
    if [ ! -d "$dir" ]; then
        return 0
    fi
    while IFS=$'\t' read -r file text fallback; do
        module=$(echo "$text" | sed -E "s/${import_regex}.*/\\7/")
        if [ "$module" = "Foundation" ] && [ "$fallback" = "1" ]; then
            continue
        fi
        if ! contains "$allowed" "$module"; then
            echo "$file: import of '$module' is not allowed" >&2
            failed=1
        fi
    done < <(find "$dir" -name '*.swift' -exec env IMPORT_REGEX="$import_regex" awk '
        FNR == 1 { before = ""; previous = "" }
        $0 ~ ENVIRON["IMPORT_REGEX"] {
            fallback = (before ~ /^[[:space:]]*import FoundationEssentials[[:space:]]*$/ && previous ~ /^[[:space:]]*#else[[:space:]]*$/) ? 1 : 0
            print FILENAME "\t" $0 "\t" fallback
        }
        $0 !~ /^[[:space:]]*$/ { before = previous; previous = $0 }
    ' {} +)
}

modules=$(own_modules)
check_pins
check_imports "$package_dir/Sources" "$allowed_imports $modules"
check_imports "$package_dir/Tests" "$allowed_imports $allowed_test_imports $modules"

if [ "$failed" -ne 0 ]; then
    exit 1
fi
echo "$package_dir: dependencies OK"
