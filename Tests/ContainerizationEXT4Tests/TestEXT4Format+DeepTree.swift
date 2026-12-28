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

/// Tests that building and freeing a deep tree doesn't use stack space in proportion to its depth.
///
/// A layer controls how deep the tree gets, so both creating an entry under many missing directories and
/// releasing the formatter afterwards have to work on a thread with a small stack.
struct Ext4FormatDeepTreeTests {
    private static let stackSize = 512 * 1024

    /// Runs `body` on a new thread with a small stack and rethrows what it threw. Everything `body` creates is
    /// released on that thread before this returns.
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

    @Test func freesADeepTreeOnASmallStack() throws {
        try runOnSmallStack {
            let tree = EXT4.FileTree(EXT4.RootInode, "/")
            var parent = tree.root
            for i in 0..<100_000 {
                let child = EXT4.Ptr(
                    EXT4.FileTree.FileTreeNode(inode: EXT4.InodeNumber(i + 12), name: "d", parent: parent))
                parent.pointee.addChild(child)
                parent = child
            }
        }
    }

    @Test func createsLinksAndFreesADeepPathOnASmallStack() throws {
        let path = FilePath(
            FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: false))
        defer { try? FileManager.default.removeItem(at: path.url) }
        let directory = "/" + [String](repeating: "d", count: 1000).joined(separator: "/")

        try runOnSmallStack {
            let fmt = try EXT4.Formatter(path, minDiskSize: 16.mib())
            try fmt.create(path: FilePath(directory + "/file"), mode: EXT4.Inode.Mode(.S_IFREG, 0o644), buf: nil)
            try fmt.link(link: FilePath(directory + "/link"), target: FilePath(directory + "/file"))
            try fmt.close()
        }

        let reader = try EXT4.EXT4Reader(blockDevice: path)
        #expect(try reader.stat(FilePath(directory + "/link")).inode.linksCount == 2)
    }
}
