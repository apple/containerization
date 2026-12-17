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
import Testing

@testable import CoreSystem

#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

struct MakeDirectoriesTests {
    @Test func createsEveryMissingDirectoryWithThePermissions() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }

        try makeDirectories(root.appending("a/b"), permissions: 0o750)

        #expect(try permissions(of: root.appending("a")) == 0o750)
        #expect(try permissions(of: root.appending("a/b")) == 0o750)
    }

    @Test func leavesAnExistingDirectoryAsItIs() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let existing = root.appending("a")
        #expect(mkdir(existing.string, 0o755) == 0)
        #expect(chmod(existing.string, 0o755) == 0)

        try makeDirectories(root.appending("a/b"), permissions: 0o700)

        #expect(try permissions(of: existing) == 0o755)
        #expect(try permissions(of: root.appending("a/b")) == 0o700)
    }

    @Test func succeedsWhenTheWholePathExists() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }

        try makeDirectories(root, permissions: 0o700)
    }

    @Test func throwsWhenAFileIsInTheWay() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let file = try FileDescriptor.open(root.appending("f"), .writeOnly, options: .create, permissions: .ownerReadWrite)
        try file.close()

        #expect(throws: Errno.fileExists) {
            try makeDirectories(root.appending("f/x"), permissions: 0o700)
        }
    }
}

private func makeTemporaryDirectory() throws -> FilePath {
    var template = Array("/tmp/coreos-test-XXXXXX".utf8CString)
    let path: FilePath? = template.withUnsafeMutableBufferPointer { buffer in
        guard let base = buffer.baseAddress, mkdtemp(base) != nil else {
            return nil
        }
        return FilePath(platformString: base)
    }
    guard let path else {
        throw Errno(rawValue: errno)
    }
    return path
}

private func removeTemporaryDirectory(_ path: FilePath) {
    guard let name = path.lastComponent else {
        return
    }
    guard let parent = try? FileDescriptor.open(path.removingLastComponent(), .readOnly, options: .directory) else {
        return
    }
    defer { try? parent.close() }
    try? FileDescriptorOps.unlinkRecursive(parent, filename: name)
}

private func permissions(of path: FilePath) throws -> mode_t {
    var status = stat()
    guard stat(path.string, &status) == 0 else {
        throw Errno(rawValue: errno)
    }
    return status.st_mode & 0o777
}
