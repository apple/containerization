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

/// NOTE: This binary implements a very small subset of the OCI runtime spec, mostly just
/// the process configurations. Mounts, masked paths, and read-only paths are enforced.
/// The `network` namespace is currently ignored and we always spawn a new pid and mount
/// namespace.

import CoreSystem
import CoreError
import CoreOCI
import CoreShim
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import SystemPackage

#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

enum App {
    static let ackPid = "AckPid"
    static let ackConsole = "AckConsole"
}

extension App {
    /// Reads `expected` from `ackPipe` and throws if anything else arrives.
    static func waitForAck(_ expected: String, on ackPipe: FileDescriptor) throws {
        var buffer = [UInt8](repeating: 0, count: expected.count)
        let bytesRead = try buffer.withUnsafeMutableBytes { bytes in
            unsafe try ackPipe.read(into: bytes)
        }
        guard bytesRead > 0 else {
            throw App.Failure(message: "read ack pipe")
        }
        let ack = String(decoding: buffer[..<bytesRead], as: UTF8.self)
        guard ack == expected else {
            throw App.Failure(message: "received invalid acknowledgement string: \(ack)")
        }
    }

    /// Writes the bytes of `value` to `pipe`.
    static func send(_ value: Int32, on pipe: FileDescriptor) throws {
        var value = value
        try withUnsafeBytes(of: &value) { bytes in
            _ = unsafe try pipe.write(bytes)
        }
    }

    /// Makes a new pty the controlling terminal on stdio, sends its master fd on `syncPipe` and waits for the ack.
    static func setupConsole(syncPipe: FileDescriptor, ackPipe: FileDescriptor) throws -> Console {
        let pty = try Console()
        try pty.configureStdIO()
        try send(pty.master, on: syncPipe)
        try waitForAck(ackConsole, on: ackPipe)
        guard ioctl(0, UInt(TIOCSCTTY), 0) != -1 else {
            throw App.Errno(stage: "setctty(0)")
        }
        return pty
    }

    /// Switches to the process's user, limits and capabilities, then execs it.
    static func dropPrivilegesAndExec(_ process: CoreOCI.Process) throws {
        // Inherited fds other than stdio are marked close-on-exec so they stay out of the container.
        try applyCloseExecOnFDs()
        try setRLimits(rlimits: process.rlimits)
        // The bounding set is applied before the user change, the other sets after it.
        let caps = try prepareCapabilities(capabilities: process.capabilities ?? CoreOCI.LinuxCapabilities())
        try fixStdioPerms(user: process.user)
        try setPermissions(user: process.user)
        try finishCapabilities(caps)
        try setNoNewPrivileges(process: process)
        try exec(process: process)
    }

    /// Applies O_CLOEXEC to all file descriptors currently open for
    /// the process except the stdio fd values
    static func applyCloseExecOnFDs() throws {
        let minFD = 2  // stdin, stdout, stderr should be preserved

        let fdList = try FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")

        for fdStr in fdList {
            guard let fd = Int(fdStr) else {
                continue
            }
            if fd <= minFD {
                continue
            }

            _ = fcntl(Int32(fd), F_SETFD, FD_CLOEXEC)
        }
    }

    static func exec(process: CoreOCI.Process) throws {
        guard !process.args.isEmpty else {
            throw App.Errno(stage: "exec", info: "process args cannot be empty")
        }

        let executableArg = process.args[0]
        let resolvedExecutable: URL

        if executableArg.contains("/") {
            if executableArg.hasPrefix("/") {
                resolvedExecutable = URL(fileURLWithPath: executableArg)
            } else {
                resolvedExecutable = URL(fileURLWithPath: process.cwd).appendingPathComponent(executableArg).standardized
            }

            guard FileManager.default.fileExists(atPath: resolvedExecutable.path) else {
                throw App.Failure(message: "failed to find target executable \(executableArg)")
            }
        } else {
            let path = Path.findPath(process.env) ?? Path.getCurrentPath()
            guard let found = Path.lookPath(executableArg, path: path) else {
                throw App.Failure(message: "failed to find target executable \(executableArg)")
            }
            resolvedExecutable = found
        }

        let executable = unsafe strdup(resolvedExecutable.path)
        var argv = unsafe process.args.map { unsafe strdup($0) }
        unsafe argv += [nil]
        let env = unsafe process.env.map { unsafe strdup($0) } + [nil]
        let cwd = process.cwd

        // Create the working directory if it doesn't exist, this seems like the expected
        // OCI runtime spec behavior.
        if !FileManager.default.fileExists(atPath: cwd) {
            try FileManager.default.createDirectory(
                atPath: cwd,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o755]
            )
        }

        guard unsafe chdir(cwd) == 0 else {
            throw App.Errno(stage: "chdir(cwd)", info: "failed to change directory to '\(cwd)'")
        }

        guard unsafe execvpe(executable, argv, env) != -1 else {
            throw App.Errno(stage: unsafe "execvpe(\(String(describing: executable)))", info: "failed to exec [\(process.args.joined(separator: " "))]")
        }
        fatalError("execvpe failed")
    }

    static func setPermissions(user: CoreOCI.User) throws {
        if user.additionalGids.count > 0 {
            guard unsafe setgroups(user.additionalGids.count, user.additionalGids) == 0 else {
                throw App.Errno(stage: "setgroups()")
            }
        }
        guard setgid(user.gid) == 0 else {
            throw App.Errno(stage: "setgid()")
        }
        // NOTE: setuid has to be done last because once the uid has been
        // changed, then the process will lose privilege to set the group
        // and supplementary groups
        guard setuid(user.uid) == 0 else {
            throw App.Errno(stage: "setuid()")
        }
    }

    static func fixStdioPerms(user: CoreOCI.User) throws {
        for i in 0...2 {
            var fdStat = stat()
            try withUnsafeMutablePointer(to: &fdStat) { pointer in
                guard unsafe fstat(Int32(i), pointer) == 0 else {
                    throw App.Errno(stage: "fstat(fd)")
                }
            }

            let desired = uid_t(user.uid)
            if fdStat.st_uid != desired {
                guard fchown(Int32(i), desired, fdStat.st_gid) != -1 else {
                    throw App.Errno(stage: "fchown(\(i))")
                }
            }
        }
    }

    static func setRLimits(rlimits: [CoreOCI.POSIXRlimit]) throws {
        for rl in rlimits {
            let resource: Int32
            switch rl.type {
            case "RLIMIT_AS":
                resource = CZ_RLIMIT_AS
            case "RLIMIT_CORE":
                resource = CZ_RLIMIT_CORE
            case "RLIMIT_CPU":
                resource = CZ_RLIMIT_CPU
            case "RLIMIT_DATA":
                resource = CZ_RLIMIT_DATA
            case "RLIMIT_FSIZE":
                resource = CZ_RLIMIT_FSIZE
            case "RLIMIT_LOCKS":
                resource = CZ_RLIMIT_LOCKS
            case "RLIMIT_MEMLOCK":
                resource = CZ_RLIMIT_MEMLOCK
            case "RLIMIT_MSGQUEUE":
                resource = CZ_RLIMIT_MSGQUEUE
            case "RLIMIT_NICE":
                resource = CZ_RLIMIT_NICE
            case "RLIMIT_NOFILE":
                resource = CZ_RLIMIT_NOFILE
            case "RLIMIT_NPROC":
                resource = CZ_RLIMIT_NPROC
            case "RLIMIT_RSS":
                resource = CZ_RLIMIT_RSS
            case "RLIMIT_RTPRIO":
                resource = CZ_RLIMIT_RTPRIO
            case "RLIMIT_RTTIME":
                resource = CZ_RLIMIT_RTTIME
            case "RLIMIT_SIGPENDING":
                resource = CZ_RLIMIT_SIGPENDING
            case "RLIMIT_STACK":
                resource = CZ_RLIMIT_STACK
            default:
                errno = EINVAL
                throw App.Errno(stage: "rlimit key unknown")
            }
            guard CZ_setrlimit(resource, rl.soft, rl.hard) == 0 else {
                throw App.Errno(stage: "setrlimit()")
            }
        }
    }

    static func prepareCapabilities(capabilities: CoreOCI.LinuxCapabilities) throws -> CoreSystem.LinuxCapabilities {
        // Create capabilities instance from OCI config
        var caps = CoreSystem.LinuxCapabilities()

        caps.set(which: [.effective], caps: (capabilities.effective ?? []).compactMap { try? CapabilityName(rawValue: $0) })
        caps.set(which: [.permitted], caps: (capabilities.permitted ?? []).compactMap { try? CapabilityName(rawValue: $0) })
        caps.set(which: [.inheritable], caps: (capabilities.inheritable ?? []).compactMap { try? CapabilityName(rawValue: $0) })
        caps.set(which: [.bounding], caps: (capabilities.bounding ?? []).compactMap { try? CapabilityName(rawValue: $0) })
        caps.set(which: [.ambient], caps: (capabilities.ambient ?? []).compactMap { try? CapabilityName(rawValue: $0) })

        // Apply bounding set BEFORE user change (drop capabilities early)
        do {
            try caps.apply(kind: .bounds)
        } catch {
            throw App.Failure(message: "failed to apply bounding set capabilities: \(error)")
        }

        // Set keep caps to preserve capabilities across setuid()
        do {
            try CoreSystem.LinuxCapabilities.setKeepCaps()
        } catch {
            throw App.Failure(message: "failed to set keep caps: \(error)")
        }

        return caps
    }

    static func finishCapabilities(_ caps: CoreSystem.LinuxCapabilities) throws {
        do {
            try CoreSystem.LinuxCapabilities.clearKeepCaps()
        } catch {
            throw App.Failure(message: "failed to clear keep caps: \(error)")
        }

        do {
            try caps.apply(kind: [.caps])
        } catch {
            throw App.Failure(message: "failed to apply final capabilities: \(error)")
        }

        try? caps.apply(kind: [.ambs])
    }

    static func setNoNewPrivileges(process: CoreOCI.Process) throws {
        guard process.noNewPrivileges else { return }
        guard CZ_prctl_set_no_new_privs() == 0 else {
            throw App.Errno(stage: "prctl(PR_SET_NO_NEW_PRIVS)")
        }
    }

    static func Errno(stage: String, info: String = "") -> ContainerizationError {
        let code = errno
        let reason = unsafe String(cString: strerror(code))
        return ContainerizationError(.internalError, message: "\(info) \(stage): \(reason) (errno \(code))")
    }

    static func Failure(message: String) -> ContainerizationError {
        ContainerizationError(.internalError, message: message)
    }

    /// Writes the error to the error pipe (fd 5) and closes it.
    static func writeError(_ error: Error) {
        let errorPipe = FileDescriptor(rawValue: 5)
        let bytes = Array("\(error)".utf8)
        _ = try? bytes.withUnsafeBytes { buffer in
            unsafe try errorPipe.write(buffer)
        }
        try? errorPipe.close()
    }

    /// Writes "Error: <message>" to stderr.
    static func writeStandardError(_ error: Error) {
        let bytes = Array("Error: \(error)\n".utf8)
        _ = try? bytes.withUnsafeBytes { buffer in
            unsafe try FileDescriptor.standardError.writeAll(buffer)
        }
    }
}

#endif
