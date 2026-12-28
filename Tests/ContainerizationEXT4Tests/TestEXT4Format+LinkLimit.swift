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

struct Ext4FormatLinkLimitTests {
    /// Creates a formatter that holds one file, whose link count is set to `linksCount`.
    ///
    /// The link count is 16 bits wide and a layer can contain any number of hard links to one file.
    /// Setting the count directly avoids creating tens of thousands of links.
    private func makeFormatter(linksCount: UInt16) throws -> (formatter: EXT4.Formatter, url: URL) {
        let path = FilePath(
            FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: false))
        let fmt = try EXT4.Formatter(path, minDiskSize: 32.kib())
        try fmt.create(path: "/original", mode: EXT4.Inode.Mode(.S_IFREG, 0o755), buf: nil)
        fmt.inodes[fmt.inodes.count - 1].pointee.linksCount = linksCount
        return (fmt, path.url)
    }

    @Test func hardlinkIsRejectedWhenTheCountCouldOverflow() throws {
        let (fmt, url) = try makeFormatter(linksCount: UInt16.max)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: EXT4.Formatter.Error.maximumLinksExceeded("/original")) {
            try fmt.link(link: "/hardlink", target: "/original")
        }
    }

    @Test func hardlinkStopsAtTheLinkLimit() throws {
        let (fmt, url) = try makeFormatter(linksCount: UInt16(EXT4.MaxLinks) - 1)
        defer { try? FileManager.default.removeItem(at: url) }

        // One more link reaches the limit, and the next is rejected.
        try fmt.link(link: "/first", target: "/original")
        #expect(throws: EXT4.Formatter.Error.maximumLinksExceeded("/original")) {
            try fmt.link(link: "/second", target: "/original")
        }
        #expect(fmt.inodes[fmt.inodes.count - 1].pointee.linksCount == UInt16(EXT4.MaxLinks))
    }
}
