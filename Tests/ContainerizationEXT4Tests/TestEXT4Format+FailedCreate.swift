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

/// Tests that a `Formatter.create` that throws adds nothing to the image.
@Suite
struct EXT4FormatFailedCreateTests {
    /// Runs `body` on a new formatter, closes it and returns a reader over the finished image.
    private func finishedImage(_ body: (EXT4.Formatter) throws -> Void) throws -> (reader: EXT4.EXT4Reader, url: URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ext4-failed-create-\(UUID().uuidString).img")
        let formatter = try EXT4.Formatter(FilePath(url.path), minDiskSize: 4 * 1024 * 1024)
        try body(formatter)
        try formatter.close()
        return (try EXT4.EXT4Reader(blockDevice: FilePath(url.path)), url)
    }

    @Test
    func unsupportedFileTypeLeavesNoEntry() throws {
        let (reader, url) = try finishedImage { formatter in
            #expect(throws: EXT4.Formatter.Error.unsupportedFiletype) {
                try formatter.create(path: FilePath("/fifo"), mode: EXT4.Inode.Mode(.S_IFIFO, 0o644))
            }
        }
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: EXT4.PathIOError.self) {
            _ = try reader.stat(FilePath("/fifo"))
        }
    }

    @Test
    func unsupportedFileTypeDoesNotChangeTheInodeCount() throws {
        let (clean, cleanURL) = try finishedImage { formatter in
            try formatter.create(path: FilePath("/a"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
        }
        let (withFailure, failureURL) = try finishedImage { formatter in
            try formatter.create(path: FilePath("/a"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            #expect(throws: EXT4.Formatter.Error.unsupportedFiletype) {
                try formatter.create(path: FilePath("/b"), mode: EXT4.Inode.Mode(.S_IFIFO, 0o644))
            }
        }
        defer {
            try? FileManager.default.removeItem(at: cleanURL)
            try? FileManager.default.removeItem(at: failureURL)
        }

        #expect(withFailure.superBlock.inodesCount == clean.superBlock.inodesCount)
        #expect(withFailure.superBlock.freeInodesCount == clean.superBlock.freeInodesCount)
    }
}
