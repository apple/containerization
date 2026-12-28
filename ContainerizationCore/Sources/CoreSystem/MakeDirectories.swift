//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the Containerization project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import SystemPackage

#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Creates `path` and any missing parent directories, like `mkdir -p`, and sets
/// `permissions` on each directory it creates. Existing directories are left as
/// they are; anything else in the way throws `Errno.fileExists`.
package func makeDirectories(_ path: FilePath, permissions: mode_t) throws(Errno) {
    var current = FilePath()
    if let root = path.root {
        current = FilePath(root: root)
    }
    for component in path.components {
        current.append(component)
        if mkdir(current.string, 0o777) == 0 {
            guard chmod(current.string, permissions) == 0 else {
                throw Errno(rawValue: errno)
            }
            continue
        }
        guard errno == EEXIST else {
            throw Errno(rawValue: errno)
        }
        var status = stat()
        guard stat(current.string, &status) == 0 else {
            throw Errno(rawValue: errno)
        }
        guard status.st_mode & S_IFMT == S_IFDIR else {
            throw Errno.fileExists
        }
    }
}
