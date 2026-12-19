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

import ContainerizationOS
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@Suite("Command privilege drop tests")
final class CommandPrivilegeDropTests {
    /// `UInt32.max` is `(uid_t)-1`, which `setreuid` reads as "leave unchanged". A child
    /// asked to become it would silently keep the parent's id, so `start` refuses it.
    @Test func startRefusesTheReservedIDs() throws {
        for (uid, gid) in [(UInt32.max, nil), (nil, UInt32.max), (UInt32.max, UInt32.max)] as [(UInt32?, UInt32?)] {
            var command = Command("/usr/bin/true")
            command.attrs.uid = uid
            command.attrs.gid = gid
            let error = #expect(throws: POSIXError.self) { try command.start() }
            #expect(error?.code == .EINVAL)
            #expect(command.pid == -1, "no child may be spawned for uid=\(String(describing: uid)) gid=\(String(describing: gid))")
        }
    }

    /// A parent that isn't root can't call `setgroups`, and has no privileged groups to
    /// give up, so asking for its own ids has to keep working.
    @Test func childCanTakeTheParentsOwnIDs() async throws {
        var command = Command("/usr/bin/true")
        command.attrs.uid = getuid()
        command.attrs.gid = getgid()
        try command.start()
        #expect(try await command.waitAsync() == 0)
    }

    #if os(Linux)
    /// `setgid` and `setreuid` leave the supplementary groups alone, so a child that drops
    /// from root to another user used to keep root's groups.
    @Test(.enabled(if: geteuid() == 0, "needs root to set supplementary groups and change ids"))
    func childDroppedFromRootLosesTheParentsSupplementaryGroups() async throws {
        let count = getgroups(0, nil)
        var saved = [gid_t](repeating: 0, count: Int(max(count, 0)))
        _ = getgroups(count, &saved)
        defer { _ = setgroups(saved.count, saved) }

        let parentGroups: [gid_t] = [0, 1, 2, 3]
        try #require(setgroups(parentGroups.count, parentGroups) == 0)

        let target: UInt32 = 65534
        // `id -G` lists the primary and the supplementary groups.
        var command = Command("/bin/sh", arguments: ["-c", "test \"$(id -G)\" = \"\(target)\""])
        command.attrs.uid = target
        command.attrs.gid = target
        try command.start()
        #expect(try await command.waitAsync() == 0)
    }

    /// The groups are cleared when only the uid is set too, or the child would keep root's.
    @Test(.enabled(if: geteuid() == 0, "needs root to set supplementary groups and change ids"))
    func childDroppedFromRootByUIDAloneLosesTheParentsSupplementaryGroups() async throws {
        let count = getgroups(0, nil)
        var saved = [gid_t](repeating: 0, count: Int(max(count, 0)))
        _ = getgroups(count, &saved)
        defer { _ = setgroups(saved.count, saved) }

        let parentGroups: [gid_t] = [1, 2, 3]
        try #require(setgroups(parentGroups.count, parentGroups) == 0)

        // The primary group is the parent's own, so the only ids left are that one.
        let primary = getgid()
        var command = Command("/bin/sh", arguments: ["-c", "test \"$(id -G)\" = \"\(primary)\""])
        command.attrs.uid = 65534
        try command.start()
        #expect(try await command.waitAsync() == 0)
    }
    #endif
}
