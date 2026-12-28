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

#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

import CoreSystem
import CoreShim
import Logging
import SystemPackage

package enum Cgroup2Controller: String {
    case pids
    case memory
    case cpuset
    case cpu
    case io
    case hugetlb
}

/// A value for a cgroup v2 `*.max` file.
package enum CgroupLimit: Sendable, Equatable {
    case unlimited
    case value(Int64)

    /// The text written to the file: `max` or the number.
    var fileValue: String {
        switch self {
        case .unlimited:
            return "max"
        case .value(let value):
            return String(value)
        }
    }
}

/// The two fields of `cpu.max`.
package struct CPUMax: Sendable, Equatable {
    package var quota: Int64
    package var period: UInt64

    package init(quota: Int64, period: UInt64) {
        self.quota = quota
        self.period = period
    }
}

/// The limits ``Cgroup2Manager/apply(_:)`` writes to a cgroup.
package struct CgroupResources: Sendable, Equatable {
    package var memoryMax: CgroupLimit?
    package var cpuMax: CPUMax?
    package var pidsMax: CgroupLimit?
    /// Files in the cgroup directory and the values written to them as is, after the fields above.
    package var unified: [String: String]

    package init(
        memoryMax: CgroupLimit? = nil,
        cpuMax: CPUMax? = nil,
        pidsMax: CgroupLimit? = nil,
        unified: [String: String] = [:]
    ) {
        self.memoryMax = memoryMax
        self.cpuMax = cpuMax
        self.pidsMax = pidsMax
        self.unified = unified
    }
}

// Extremely simple cgroup manager. Our needs are simple for now, and this is
// reflected in the type.
public struct Cgroup2Manager: Sendable {
    public static let defaultMountPoint = FilePath("/sys/fs/cgroup")

    private static let killFile = "cgroup.kill"
    private static let procsFile = "cgroup.procs"
    private static let subtreeControlFile = "cgroup.subtree_control"

    private static let cg2Magic = 0x6367_7270

    private let mountPoint: FilePath
    private let path: FilePath
    private let logger: Logger?

    package init(
        mountPoint: FilePath = Self.defaultMountPoint,
        group: FilePath,
        logger: Logger? = nil
    ) {
        self.mountPoint = mountPoint
        self.path = mountPoint.appending(group.components)
        self.logger = logger
    }

    public static func load(
        mountPoint: FilePath = Self.defaultMountPoint,
        group: FilePath,
        logger: Logger? = nil
    ) throws -> Cgroup2Manager {
        let path = mountPoint.appending(group.components)
        var s = statfs()
        let res = unsafe statfs(path.string, &s)
        if res != 0 {
            throw Error.errno(errno: errno, message: "failed to statfs \(path)")
        }
        if Int64(s.f_type) != Self.cg2Magic {
            throw Error.notCgroup
        }
        return Cgroup2Manager(
            mountPoint: mountPoint,
            group: group,
            logger: logger
        )
    }

    package static func loadFromPid(pid: Int32, logger: Logger? = nil) throws -> Cgroup2Manager {
        let procCgPath = FilePath("/proc/\(pid)/cgroup")
        let content = try Self.readFile(procCgPath)

        let parts = content.split(separator: ":")
        guard parts.count >= 2, parts[0] == "0" else {
            throw Error.cgroup1
        }

        // We should really read /proc/pid/mountinfo, but for now just assume
        // it's always at /sys/fs/cgroup.
        let path = trimmed(parts[1])
        return Cgroup2Manager(group: FilePath(path), logger: logger)
    }

    package func create(perms: Int16 = 0o755) throws {
        self.logger?.info(
            "creating cgroup manager",
            metadata: [
                "mountpoint": "\(self.mountPoint)",
                "path": "\(self.path)",
            ])

        try makeDirectories(self.path, permissions: mode_t(perms))
    }

    /// Reads the whole file at `path` as UTF-8.
    private static func readFile(_ path: FilePath) throws -> String {
        let fd = unsafe open(path.string, O_RDONLY | O_CLOEXEC)
        let openErrno = errno
        if fd == -1 {
            throw Error.errno(errno: openErrno, message: "failed to open \(path)")
        }
        defer { close(fd) }

        var content: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Syscall.retrying {
                buffer.withUnsafeMutableBytes { unsafe read(fd, $0.baseAddress, $0.count) }
            }
            let readErrno = errno
            if count == -1 {
                throw Error.errno(errno: readErrno, message: "failed to read \(path)")
            }
            if count == 0 {
                return String(decoding: content, as: UTF8.self)
            }
            content.append(contentsOf: buffer[0..<count])
        }
    }

    private static func writeValue(path: FilePath, value: String, fileName: String) throws {
        let file = path.appending(fileName)
        // errno is read immediately: callers match on ENOENT, so it decides
        // control flow, and `file.string` allocates a temporary that can clobber it.
        let fd = unsafe open(file.string, O_WRONLY, 0)
        let openErrno = errno
        if fd == -1 {
            throw Error.errno(errno: openErrno, message: "failed to open \(file)")
        }
        defer { close(fd) }

        let bytes = Array(value.utf8)
        let res = Syscall.retrying {
            bytes.withUnsafeBytes { unsafe write(fd, $0.baseAddress, bytes.count) }
        }
        let writeErrno = errno
        if res == -1 {
            throw Error.errno(errno: writeErrno, message: "failed to write to \(file)")
        }
    }

    package func toggleSubtreeControllers(controllers: [Cgroup2Controller], enable: Bool) throws {
        let value = controllers.map { (enable ? "+" : "-") + $0.rawValue }.joined(separator: " ")
        let mountComponents = Array(self.mountPoint.components)
        let pathComponents = Array(self.path.components)

        // First ensure it's set on the root.
        var current = self.mountPoint
        try Self.writeValue(
            path: current,
            value: value,
            fileName: Self.subtreeControlFile
        )

        // Toggle everything except the leaf, as otherwise we won't be able to write
        // to cgroup.procs, and what fun is that :)
        if mountComponents.count < pathComponents.count - 1 {
            for i in mountComponents.count...pathComponents.count - 2 {
                current.append(pathComponents[i])
                try Self.writeValue(
                    path: current,
                    value: value,
                    fileName: Self.subtreeControlFile
                )
            }
        }
    }

    package func toggleAllAvailableControllers(enable: Bool) throws {
        // Read available controllers from cgroup.controllers
        let controllersFile = self.mountPoint.appending("cgroup.controllers")
        let controllersContent = trimmed(try Self.readFile(controllersFile))

        // Parse controller names and convert to our enum
        let availableControllers =
            controllersContent
            .split(separator: " ")
            .compactMap { Cgroup2Controller(rawValue: String($0)) }

        if !availableControllers.isEmpty {
            try toggleSubtreeControllers(controllers: availableControllers, enable: enable)
        }
    }

    public func addProcess(pid: Int32) throws {
        self.logger?.debug(
            "adding new proc to cgroup",
            metadata: [
                "mountpoint": "\(self.mountPoint)",
                "path": "\(self.path)",
            ])

        let pidStr = String(pid)
        try Self.writeValue(
            path: self.path,
            value: pidStr,
            fileName: Self.procsFile
        )
    }

    package func apply(_ resources: CgroupResources) throws {
        self.logger?.debug(
            "applying cgroup resources",
            metadata: [
                "path": "\(self.path)"
            ])

        // Checked before any write, so a bad key leaves the cgroup as it was.
        let unified = resources.unified.sorted { $0.key < $1.key }
        for (key, _) in unified where !Self.isUnifiedFileName(key) {
            throw Error.invalidUnifiedKey(key: key)
        }

        if let memoryMax = resources.memoryMax {
            try Self.writeValue(
                path: self.path,
                value: memoryMax.fileValue,
                fileName: "memory.max"
            )
        }

        if let cpuMax = resources.cpuMax {
            // cpu.max format is "quota period"
            try Self.writeValue(
                path: self.path,
                value: "\(cpuMax.quota) \(cpuMax.period)",
                fileName: "cpu.max"
            )
        }

        if let pidsMax = resources.pidsMax {
            try Self.writeValue(
                path: self.path,
                value: pidsMax.fileValue,
                fileName: "pids.max"
            )
        }

        // `unified` goes last, so a key in it wins over the typed fields above, as in runc.
        // Each key is a file in the cgroup directory and its value is written as is.
        // For example `memory.oom.group: "1"` makes an OOM kill take every process of the
        // container, so the container exits as a whole instead of losing one process.
        // Sorted, so the write order (and the first failure) does not depend on hashing.
        for (key, value) in unified {
            try Self.writeValue(
                path: self.path,
                value: value,
                fileName: key
            )
        }
    }

    /// Whether `key` names a file directly in the cgroup directory: not empty, not `.`
    /// or `..`, and without a `/`, so a spec cannot write outside the container's cgroup.
    package static func isUnifiedFileName(_ key: String) -> Bool {
        !key.isEmpty && key != "." && key != ".." && !key.contains("/")
    }

    package func setMemoryHigh(bytes: UInt64) throws {
        self.logger?.debug(
            "setting memory.high",
            metadata: [
                "path": "\(self.path)",
                "bytes": "\(bytes)",
            ])

        try Self.writeValue(
            path: self.path,
            value: String(bytes),
            fileName: "memory.high"
        )
    }

    package func setMemoryLow(bytes: UInt64) throws {
        self.logger?.debug(
            "setting memory.low",
            metadata: [
                "path": "\(self.path)",
                "bytes": "\(bytes)",
            ]
        )

        try Self.writeValue(
            path: self.path,
            value: String(bytes),
            fileName: "memory.low")
    }

    package func getMemoryEvents() throws -> MemoryEvents {
        let content = try readFileContent(fileName: "memory.events")
        let values = parseKeyValuePairs(content)

        return MemoryEvents(
            low: values["low"] ?? 0,
            high: values["high"] ?? 0,
            max: values["max"] ?? 0,
            oom: values["oom"] ?? 0,
            oomKill: values["oom_kill"] ?? 0
        )
    }

    package func getMemoryEventsPath() -> String {
        self.path.appending("memory.events").string
    }

    package func kill() throws {
        try Self.writeValue(
            path: self.path,
            value: "1",
            fileName: Self.killFile
        )
    }

    package func delete(force: Bool = false) throws {
        self.logger?.info(
            "deleting cgroup manager",
            metadata: [
                "mountpoint": "\(self.mountPoint)",
                "path": "\(self.path)",
            ])

        // ENOENT counts as success at every step below: an already-absent
        // cgroup is the end state asked for, which makes delete() idempotent.
        if force {
            do {
                try self.kill()
            } catch Error.errno(let code, _) where code == ENOENT {
                // Cgroup already gone, or a kernel predating cgroup.kill. The
                // removal below is still worth attempting.
                self.logger?.debug(
                    "cgroup.kill absent, skipping kill",
                    metadata: [
                        "path": "\(self.path)"
                    ])
            }
        }

        // Recursively remove child cgroups first. This already no-ops on a
        // missing directory.
        try removeChildCgroups(at: self.path, force: force)

        // errno read immediately; `self.path.string` allocates a temporary that
        // can clobber it.
        let result = unsafe rmdir(self.path.string)
        let err = errno
        if result != 0 && err != ENOENT {
            throw Error.errno(errno: err, message: "failed to remove cgroup directory \(self.path)")
        }
    }

    /// Names of the entries in the directory at `path` other than `.` and `..`,
    /// or nil if the directory cannot be opened.
    private static func directoryEntries(_ path: FilePath) -> [String]? {
        guard let dir = unsafe opendir(path.string) else {
            return nil
        }
        defer { unsafe closedir(dir) }

        var names: [String] = []
        while let entry = unsafe readdir(dir) {
            let name = unsafe withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                unsafe String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name != "." && name != ".." {
                names.append(name)
            }
        }
        return names
    }

    /// Whether `path` is a directory, following symlinks.
    private static func isDirectory(_ path: FilePath) -> Bool {
        var status = stat()
        guard unsafe stat(path.string, &status) == 0 else {
            return false
        }
        return status.st_mode & S_IFMT == S_IFDIR
    }

    private func removeChildCgroups(at path: FilePath, force: Bool) throws {
        guard let contents = Self.directoryEntries(path) else {
            return
        }

        // Remove child directories (potential nested cgroups) first
        for item in contents {
            let childPath = path.appending(item)

            if Self.isDirectory(childPath) {
                if force {
                    do {
                        try Self.writeValue(
                            path: childPath,
                            value: "1",
                            fileName: Self.killFile
                        )
                    } catch Error.errno(let code, _) where code == ENOENT {
                        // Child already gone (runc removes its own subtree, and
                        // the listing above is a snapshot), or a kernel
                        // predating cgroup.kill.
                        self.logger?.debug(
                            "cgroup.kill absent for child, skipping kill",
                            metadata: [
                                "path": "\(childPath)"
                            ])
                    }
                }

                try removeChildCgroups(at: childPath, force: force)
                let result = unsafe rmdir(childPath.string)
                let err = errno
                if result != 0 && err != ENOENT {
                    throw Error.errno(errno: err, message: "failed to remove child cgroup \(childPath)")
                }
            }
        }
    }

    package func stats(_ categories: Cgroup2StatsCategory = .all) throws -> Cgroup2Stats {
        Cgroup2Stats(
            pids: categories.contains(.pids) ? try self.readPidsStats() : nil,
            memory: categories.contains(.memory) ? try self.readMemoryStats() : nil,
            cpu: categories.contains(.cpu) ? try self.readCPUStats() : nil,
            io: categories.contains(.io) ? try self.readIOStats() : nil
        )
    }

    /// The trimmed content of `fileName` in the cgroup directory, or nil if the file does not exist.
    private func readFileContent(fileName: String) throws -> String? {
        do {
            return trimmed(try Self.readFile(self.path.appending(fileName)))
        } catch Error.errno(let code, _) where code == ENOENT {
            return nil
        }
    }

    private func parseSingleValue(_ content: String?) -> UInt64? {
        guard let content = content, !content.isEmpty else { return nil }
        if content == "max" {
            return UInt64.max
        }
        return UInt64(content)
    }

    private func parseKeyValuePairs(_ content: String?) -> [String: UInt64] {
        guard let content = content else { return [:] }
        var result: [String: UInt64] = [:]

        for line in content.split(separator: "\n", omittingEmptySubsequences: false) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: false)
            if parts.count == 2, let value = UInt64(parts[1]) {
                result[String(parts[0])] = value
            }
        }
        return result
    }

    private func readPidsStats() throws -> PidsStats? {
        guard let currentContent = try readFileContent(fileName: "pids.current"),
            let current = parseSingleValue(currentContent)
        else {
            return nil
        }

        let maxContent = try readFileContent(fileName: "pids.max")
        let max = parseSingleValue(maxContent)

        return PidsStats(current: current, max: max)
    }

    private func readMemoryStats() throws -> MemoryStats? {
        guard let usageContent = try readFileContent(fileName: "memory.current"),
            let usage = parseSingleValue(usageContent)
        else {
            return nil
        }

        let usageLimit = parseSingleValue(try readFileContent(fileName: "memory.max"))
        let swapUsage = parseSingleValue(try readFileContent(fileName: "memory.swap.current"))
        let swapLimit = parseSingleValue(try readFileContent(fileName: "memory.swap.max"))

        let statContent = try readFileContent(fileName: "memory.stat")
        let statValues = parseKeyValuePairs(statContent)

        return MemoryStats(
            usage: usage,
            usageLimit: usageLimit,
            swapUsage: swapUsage,
            swapLimit: swapLimit,
            anon: statValues["anon"] ?? 0,
            file: statValues["file"] ?? 0,
            kernelStack: statValues["kernel_stack"] ?? 0,
            slab: statValues["slab"] ?? 0,
            sock: statValues["sock"] ?? 0,
            shmem: statValues["shmem"] ?? 0,
            fileMapped: statValues["file_mapped"] ?? 0,
            fileDirty: statValues["file_dirty"] ?? 0,
            fileWriteback: statValues["file_writeback"] ?? 0,
            pgfault: statValues["pgfault"] ?? 0,
            pgmajfault: statValues["pgmajfault"] ?? 0,
            workingsetRefaultAnon: statValues["workingset_refault_anon"] ?? 0,
            workingsetRefaultFile: statValues["workingset_refault_file"] ?? 0,
            workingsetActivate: statValues["workingset_activate"] ?? 0,
            workingsetNodereclaim: statValues["workingset_nodereclaim"] ?? 0,
            pgstealKswapd: statValues["pgsteal_kswapd"] ?? 0,
            pgstealDirect: statValues["pgsteal_direct"] ?? 0,
            pgstealKhugepaged: statValues["pgsteal_khugepaged"] ?? 0,
            inactiveAnon: statValues["inactive_anon"] ?? 0,
            activeAnon: statValues["active_anon"] ?? 0,
            inactiveFile: statValues["inactive_file"] ?? 0,
            activeFile: statValues["active_file"] ?? 0
        )
    }

    private func readCPUStats() throws -> CPUStats? {
        let statContent = try readFileContent(fileName: "cpu.stat")
        let statValues = parseKeyValuePairs(statContent)

        guard !statValues.isEmpty else {
            return nil
        }

        return CPUStats(
            usageUsec: statValues["usage_usec"] ?? 0,
            userUsec: statValues["user_usec"] ?? 0,
            systemUsec: statValues["system_usec"] ?? 0,
            nrPeriods: statValues["nr_periods"] ?? 0,
            nrThrottled: statValues["nr_throttled"] ?? 0,
            throttledUsec: statValues["throttled_usec"] ?? 0
        )
    }

    private func readIOStats() throws -> IOStats? {
        guard let statContent = try readFileContent(fileName: "io.stat") else {
            return IOStats(entries: [])
        }

        var entries: [IOEntry] = []

        for line in statContent.split(separator: "\n", omittingEmptySubsequences: false) {
            guard !line.isEmpty else { continue }

            let parts = line.split(separator: " ", omittingEmptySubsequences: false)
            guard parts.count >= 2 else { continue }

            let deviceParts = parts[0].split(separator: ":", omittingEmptySubsequences: false)
            guard deviceParts.count == 2,
                let major = UInt64(deviceParts[0]),
                let minor = UInt64(deviceParts[1])
            else {
                continue
            }

            var rbytes: UInt64 = 0
            var wbytes: UInt64 = 0
            var rios: UInt64 = 0
            var wios: UInt64 = 0
            var dbytes: UInt64 = 0
            var dios: UInt64 = 0

            for i in 1..<parts.count {
                let keyValue = parts[i].split(separator: "=", omittingEmptySubsequences: false)
                guard keyValue.count == 2, let value = UInt64(keyValue[1]) else { continue }

                switch keyValue[0] {
                case "rbytes":
                    rbytes = value
                case "wbytes":
                    wbytes = value
                case "rios":
                    rios = value
                case "wios":
                    wios = value
                case "dbytes":
                    dbytes = value
                case "dios":
                    dios = value
                default:
                    break
                }
            }

            entries.append(
                IOEntry(
                    major: major,
                    minor: minor,
                    rbytes: rbytes,
                    wbytes: wbytes,
                    rios: rios,
                    wios: wios,
                    dbytes: dbytes,
                    dios: dios
                ))
        }

        return IOStats(entries: entries)
    }
}

/// `text` without leading and trailing whitespace, newlines included.
private func trimmed<S: StringProtocol>(_ text: S) -> String {
    var start = text.startIndex
    var end = text.endIndex
    while start < end && text[start].isWhitespace {
        start = text.index(after: start)
    }
    while end > start && text[text.index(before: end)].isWhitespace {
        end = text.index(before: end)
    }
    return String(text[start..<end])
}

// Selects which cgroup stat groups to read.
package struct Cgroup2StatsCategory: OptionSet, Sendable {
    package let rawValue: UInt8

    package init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    package static let pids = Cgroup2StatsCategory(rawValue: 1 << 0)
    package static let memory = Cgroup2StatsCategory(rawValue: 1 << 1)
    package static let cpu = Cgroup2StatsCategory(rawValue: 1 << 2)
    package static let io = Cgroup2StatsCategory(rawValue: 1 << 3)

    package static let all: Cgroup2StatsCategory = [.pids, .memory, .cpu, .io]
}

package struct Cgroup2Stats: Sendable {
    package var pids: PidsStats?
    package var memory: MemoryStats?
    package var cpu: CPUStats?
    package var io: IOStats?

    package init(
        pids: PidsStats? = nil,
        memory: MemoryStats? = nil,
        cpu: CPUStats? = nil,
        io: IOStats? = nil
    ) {
        self.pids = pids
        self.memory = memory
        self.cpu = cpu
        self.io = io
    }
}

package struct PidsStats: Sendable {
    package var current: UInt64
    package var max: UInt64?

    package init(current: UInt64, max: UInt64? = nil) {
        self.current = current
        self.max = max
    }
}

package struct MemoryStats: Sendable {
    package var usage: UInt64
    package var usageLimit: UInt64?
    package var swapUsage: UInt64?
    package var swapLimit: UInt64?

    package var anon: UInt64
    package var file: UInt64
    package var kernelStack: UInt64
    package var slab: UInt64
    package var sock: UInt64
    package var shmem: UInt64
    package var fileMapped: UInt64
    package var fileDirty: UInt64
    package var fileWriteback: UInt64

    package var pgfault: UInt64
    package var pgmajfault: UInt64

    package var workingsetRefaultAnon: UInt64
    package var workingsetRefaultFile: UInt64
    package var workingsetActivate: UInt64
    package var workingsetNodereclaim: UInt64

    package var pgstealKswapd: UInt64
    package var pgstealDirect: UInt64
    package var pgstealKhugepaged: UInt64

    package var inactiveAnon: UInt64
    package var activeAnon: UInt64
    package var inactiveFile: UInt64
    package var activeFile: UInt64

    package init(
        usage: UInt64,
        usageLimit: UInt64? = nil,
        swapUsage: UInt64? = nil,
        swapLimit: UInt64? = nil,
        anon: UInt64 = 0,
        file: UInt64 = 0,
        kernelStack: UInt64 = 0,
        slab: UInt64 = 0,
        sock: UInt64 = 0,
        shmem: UInt64 = 0,
        fileMapped: UInt64 = 0,
        fileDirty: UInt64 = 0,
        fileWriteback: UInt64 = 0,
        pgfault: UInt64 = 0,
        pgmajfault: UInt64 = 0,
        workingsetRefaultAnon: UInt64 = 0,
        workingsetRefaultFile: UInt64 = 0,
        workingsetActivate: UInt64 = 0,
        workingsetNodereclaim: UInt64 = 0,
        pgstealKswapd: UInt64 = 0,
        pgstealDirect: UInt64 = 0,
        pgstealKhugepaged: UInt64 = 0,
        inactiveAnon: UInt64 = 0,
        activeAnon: UInt64 = 0,
        inactiveFile: UInt64 = 0,
        activeFile: UInt64 = 0
    ) {
        self.usage = usage
        self.usageLimit = usageLimit
        self.swapUsage = swapUsage
        self.swapLimit = swapLimit
        self.anon = anon
        self.file = file
        self.kernelStack = kernelStack
        self.slab = slab
        self.sock = sock
        self.shmem = shmem
        self.fileMapped = fileMapped
        self.fileDirty = fileDirty
        self.fileWriteback = fileWriteback
        self.pgfault = pgfault
        self.pgmajfault = pgmajfault
        self.workingsetRefaultAnon = workingsetRefaultAnon
        self.workingsetRefaultFile = workingsetRefaultFile
        self.workingsetActivate = workingsetActivate
        self.workingsetNodereclaim = workingsetNodereclaim
        self.pgstealKswapd = pgstealKswapd
        self.pgstealDirect = pgstealDirect
        self.pgstealKhugepaged = pgstealKhugepaged
        self.inactiveAnon = inactiveAnon
        self.activeAnon = activeAnon
        self.inactiveFile = inactiveFile
        self.activeFile = activeFile
    }
}

package struct CPUStats: Sendable {
    package var usageUsec: UInt64
    package var userUsec: UInt64
    package var systemUsec: UInt64
    package var nrPeriods: UInt64
    package var nrThrottled: UInt64
    package var throttledUsec: UInt64

    package init(
        usageUsec: UInt64 = 0,
        userUsec: UInt64 = 0,
        systemUsec: UInt64 = 0,
        nrPeriods: UInt64 = 0,
        nrThrottled: UInt64 = 0,
        throttledUsec: UInt64 = 0
    ) {
        self.usageUsec = usageUsec
        self.userUsec = userUsec
        self.systemUsec = systemUsec
        self.nrPeriods = nrPeriods
        self.nrThrottled = nrThrottled
        self.throttledUsec = throttledUsec
    }
}

package struct IOStats: Sendable {
    package var entries: [IOEntry]

    package init(entries: [IOEntry] = []) {
        self.entries = entries
    }
}

package struct IOEntry: Sendable {
    package var major: UInt64
    package var minor: UInt64
    package var rbytes: UInt64
    package var wbytes: UInt64
    package var rios: UInt64
    package var wios: UInt64
    package var dbytes: UInt64
    package var dios: UInt64

    package init(
        major: UInt64,
        minor: UInt64,
        rbytes: UInt64 = 0,
        wbytes: UInt64 = 0,
        rios: UInt64 = 0,
        wios: UInt64 = 0,
        dbytes: UInt64 = 0,
        dios: UInt64 = 0
    ) {
        self.major = major
        self.minor = minor
        self.rbytes = rbytes
        self.wbytes = wbytes
        self.rios = rios
        self.wios = wios
        self.dbytes = dbytes
        self.dios = dios
    }
}

package struct MemoryEvents: Sendable {
    package var low: UInt64
    package var high: UInt64
    package var max: UInt64
    package var oom: UInt64
    package var oomKill: UInt64

    package init(
        low: UInt64 = 0,
        high: UInt64 = 0,
        max: UInt64 = 0,
        oom: UInt64 = 0,
        oomKill: UInt64 = 0
    ) {
        self.low = low
        self.high = high
        self.max = max
        self.oom = oom
        self.oomKill = oomKill
    }
}

extension Cgroup2Manager {
    package enum Error: Swift.Error, CustomStringConvertible {
        case notCgroup
        case cgroup1
        case errno(errno: Int32, message: String)
        case notExist(path: String)
        case invalidUnifiedKey(key: String)

        package var description: String {
            switch self {
            case .invalidUnifiedKey(let key):
                return "linux.resources.unified key '\(key)' is not a cgroup file name (empty, '.', '..' or contains '/')"
            case .errno(let errno, let message):
                return "failed with errno \(errno): \(message)"
            case .notExist(let path):
                return "cgroup at path \(path) does not exist"
            case .cgroup1:
                return "tried to load a cgroup v1 path"
            case .notCgroup:
                return "path is not a cgroup mountpoint"
            }
        }
    }
}

#endif
