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

#if os(Linux)

import CoreCgroup
import CoreSystem
import SystemPackage
import Testing

#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// A temporary directory of plain files stands in for the cgroup mount: the manager
/// opens each cgroup file without O_CREAT, so a test creates the files it expects written.
struct Cgroup2ManagerTests {
    @Test func applyWritesTheTypedLimits() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let group = try makeGroup(root, files: ["memory.max", "cpu.max", "pids.max"])

        try Cgroup2Manager(mountPoint: root, group: "/c").apply(
            CgroupResources(memoryMax: .value(1024), cpuMax: CPUMax(quota: 50_000, period: 100_000), pidsMax: .unlimited))

        #expect(try readFile(group.appending("memory.max")) == "1024")
        #expect(try readFile(group.appending("cpu.max")) == "50000 100000")
        #expect(try readFile(group.appending("pids.max")) == "max")
    }

    @Test func unifiedIsWrittenAfterTheTypedLimits() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let group = try makeGroup(root, files: ["memory.max"])

        try Cgroup2Manager(mountPoint: root, group: "/c").apply(
            CgroupResources(memoryMax: .value(1), unified: ["memory.max": "2"]))

        #expect(try readFile(group.appending("memory.max")) == "2")
    }

    @Test func anInvalidUnifiedKeyWritesNothing() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let group = try makeGroup(root, files: ["memory.max"])

        #expect(throws: Cgroup2Manager.Error.self) {
            try Cgroup2Manager(mountPoint: root, group: "/c").apply(
                CgroupResources(memoryMax: .value(5), unified: ["../x": "1"]))
        }
        #expect(try readFile(group.appending("memory.max")) == "")
    }

    @Test func togglesControllersOnEveryAncestorButNotTheLeaf() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        try writeFile(root.appending("cgroup.subtree_control"), "")
        try writeFile(root.appending("cgroup.controllers"), "cpu pids rdma\n")
        try makeDirectories(root.appending("a/b"), permissions: 0o755)
        try writeFile(root.appending("a/cgroup.subtree_control"), "")

        try Cgroup2Manager(mountPoint: root, group: "/a/b").toggleAllAvailableControllers(enable: true)

        #expect(try readFile(root.appending("cgroup.subtree_control")) == "+cpu +pids")
        #expect(try readFile(root.appending("a/cgroup.subtree_control")) == "+cpu +pids")
    }

    @Test func readsMemoryEvents() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let group = try makeGroup(root, files: [])
        try writeFile(group.appending("memory.events"), "low 1\nhigh 2\nmax 3\noom 4\noom_kill 5\n")

        let events = try Cgroup2Manager(mountPoint: root, group: "/c").getMemoryEvents()

        #expect(events.low == 1)
        #expect(events.high == 2)
        #expect(events.max == 3)
        #expect(events.oom == 4)
        #expect(events.oomKill == 5)
    }

    @Test func readsPidsStatsWithAnUnlimitedMax() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let group = try makeGroup(root, files: [])
        try writeFile(group.appending("pids.current"), "3\n")
        try writeFile(group.appending("pids.max"), "max\n")

        let pids = try Cgroup2Manager(mountPoint: root, group: "/c").stats(.pids).pids

        #expect(pids?.current == 3)
        #expect(pids?.max == UInt64.max)
    }

    @Test func readsIOStatsPerDevice() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let group = try makeGroup(root, files: [])
        try writeFile(group.appending("io.stat"), "8:0 rbytes=1 wbytes=2 rios=3 wios=4 dbytes=5 dios=6\n253:1 rbytes=7\n")

        let entries = try Cgroup2Manager(mountPoint: root, group: "/c").stats(.io).io?.entries ?? []

        #expect(entries.count == 2)
        #expect(entries.first?.major == 8)
        #expect(entries.first?.dios == 6)
        #expect(entries.last?.minor == 1)
        #expect(entries.last?.rbytes == 7)
    }

    @Test func aMissingStatFileIsNotAnError() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        _ = try makeGroup(root, files: [])

        let stats = try Cgroup2Manager(mountPoint: root, group: "/c").stats([.pids, .cpu])

        #expect(stats.pids == nil)
        #expect(stats.cpu == nil)
    }

    @Test func deleteRemovesTheGroupAndItsChildren() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        try makeDirectories(root.appending("c/x/y"), permissions: 0o755)

        try Cgroup2Manager(mountPoint: root, group: "/c").delete()

        #expect(access(root.appending("c").string, F_OK) != 0)
    }

    @Test func deleteOfAMissingGroupSucceeds() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }

        try Cgroup2Manager(mountPoint: root, group: "/missing").delete()
    }
}

private func makeGroup(_ root: FilePath, files: [String]) throws -> FilePath {
    let group = root.appending("c")
    try makeDirectories(group, permissions: 0o755)
    for file in files {
        try writeFile(group.appending(file), "")
    }
    return group
}

private func writeFile(_ path: FilePath, _ content: String) throws {
    let fd = try FileDescriptor.open(path, .writeOnly, options: [.create, .truncate], permissions: .ownerReadWrite)
    defer { try? fd.close() }
    _ = try fd.writeAll(content.utf8)
}

private func readFile(_ path: FilePath) throws -> String {
    let fd = try FileDescriptor.open(path, .readOnly)
    defer { try? fd.close() }
    var content: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = try buffer.withUnsafeMutableBytes { try fd.read(into: $0) }
        if count == 0 {
            return String(decoding: content, as: UTF8.self)
        }
        content.append(contentsOf: buffer[0..<count])
    }
}

private func makeTemporaryDirectory() throws -> FilePath {
    var template = Array("/tmp/corecgroup-test-XXXXXX".utf8CString)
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

#endif
