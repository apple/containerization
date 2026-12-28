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
import Synchronization
import SystemPackage
import Testing

@testable import ContainerizationEXT4

/// Tests that creating an entry whose ancestors don't exist yet doesn't use stack space in proportion to its depth.
///
/// A layer can contain an entry with any number of path components and no entries for the directories above it.
/// The tests run the formatter on a thread with a small stack, so that recursion over the path overflows it
/// at a depth that is quick to build.
struct Ext4FormatDeepPathTests {
    private static let depth = 100
    private static let stackSize = 512 * 1024

    /// Runs `body` to completion on a new thread with a small stack and rethrows what it threw.
    private func runOnSmallStack(_ body: @escaping @Sendable () throws -> Void) throws {
        let failure = Mutex<(any Error)?>(nil)
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            do {
                try body()
            } catch {
                failure.withLock { $0 = error }
            }
            done.signal()
        }
        thread.stackSize = Self.stackSize
        thread.start()
        done.wait()
        if let error = failure.withLock({ $0 }) {
            throw error
        }
    }

    private func deepDirectory() -> String {
        "/" + [String](repeating: "d", count: Self.depth).joined(separator: "/")
    }

    private func makePath() -> FilePath {
        FilePath(
            FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: false))
    }

    @Test func createsAFileUnderManyMissingDirectories() throws {
        let path = makePath()
        defer { try? FileManager.default.removeItem(at: path.url) }
        let file = FilePath(deepDirectory() + "/file")
        let directory = FilePath(deepDirectory())

        try runOnSmallStack {
            let fmt = try EXT4.Formatter(path, minDiskSize: 16.mib())
            try fmt.create(path: file, mode: EXT4.Inode.Mode(.S_IFREG, 0o644), buf: nil)
            try fmt.close()
        }

        let reader = try EXT4.EXT4Reader(blockDevice: path)
        #expect(try reader.stat(file).inode.mode.isReg())
        #expect(try reader.stat(directory).inode.mode.isDir())
    }

    @Test func createsAHardlinkUnderManyMissingDirectories() throws {
        let path = makePath()
        defer { try? FileManager.default.removeItem(at: path.url) }
        let link = FilePath(deepDirectory() + "/link")

        try runOnSmallStack {
            let fmt = try EXT4.Formatter(path, minDiskSize: 16.mib())
            try fmt.create(path: "/original", mode: EXT4.Inode.Mode(.S_IFREG, 0o644), buf: nil)
            try fmt.link(link: link, target: "/original")
            try fmt.close()
        }

        let reader = try EXT4.EXT4Reader(blockDevice: path)
        #expect(try reader.stat(link).inode.linksCount == 2)
    }

    @Test func stillRejectsAFileAsAParentDirectory() throws {
        let path = makePath()
        defer { try? FileManager.default.removeItem(at: path.url) }
        let fmt = try EXT4.Formatter(path, minDiskSize: 32.kib())

        try fmt.create(path: "/a", mode: EXT4.Inode.Mode(.S_IFREG, 0o644), buf: nil)
        #expect(throws: EXT4.Formatter.Error.notDirectory("/a")) {
            try fmt.create(path: "/a/b/c/d", mode: EXT4.Inode.Mode(.S_IFREG, 0o644), buf: nil)
        }
    }
}
