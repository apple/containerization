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

import Foundation
import SystemPackage
import Testing

@testable import ContainerizationEXT4

/// Tests that hashing an extended attribute name works on bytes and never traps.
///
/// A name comes from an image layer, so it can contain characters that aren't ASCII.
struct TestEXT4ExtendedAttributeHash {
    @Test
    func aNonAsciiNameWithAValueTooLargeForTheInodeIsRejected() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ext4-xattr-\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: url) }
        let formatter = try EXT4.Formatter(FilePath(url.path), minDiskSize: 4 * 1024 * 1024)

        // The value doesn't fit in the inode, so the attribute is written to an xattr block, which hashes the name.
        let name = "user.caf\u{e9}"
        #expect(throws: EXT4.FileXattrsState.Error.self) {
            try formatter.create(
                path: FilePath("/f"), mode: EXT4.Inode.Mode(.S_IFREG, 0o644),
                xattrs: [name: Data(repeating: 1, count: 200)])
        }
    }
}
