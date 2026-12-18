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

import CoreError
import CoreSystem
import CoreSandboxContext
import Foundation
import GRPCCore
import CoreShim
import Logging
import SystemPackage
import VminitdServer

#if canImport(Musl)
import Musl
private let _umount = unsafe Musl.umount2
private typealias _stat_struct = Musl.stat
private let _stat = unsafe stat
#elseif canImport(Glibc)
import Glibc
private let _umount = unsafe Glibc.umount2
private typealias _stat_struct = Glibc.stat
private let _stat = unsafe stat
#endif

/// Finds the init process of a container.
public protocol ContainerPIDLookup: Sendable {
    /// Returns the pid of container `id`'s init process, or nil if it has none.
    /// Throws if there is no container `id`.
    func pid(ofContainer id: String) async throws -> Int32?
}

/// Serves the SandboxContext methods for the guest filesystem:
/// Mount, Umount, Mkdir, WriteFile, Stat and FilesystemOperation.
public struct FilesystemService: RegistrableRPCService {
    let log: Logger
    let containers: any ContainerPIDLookup

    /// `containers` finds the container whose mount namespace FilesystemOperation enters.
    public init(log: Logger, containers: any ContainerPIDLookup) {
        self.log = log
        self.containers = containers
    }

    public func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        typealias Method = Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method
        router.registerUnary(Method.Mount.self) { try await self.mount(request: $0, context: $1) }
        router.registerUnary(Method.Umount.self) { try await self.umount(request: $0, context: $1) }
        router.registerUnary(Method.Mkdir.self) { try await self.mkdir(request: $0, context: $1) }
        router.registerUnary(Method.WriteFile.self) { try await self.writeFile(request: $0, context: $1) }
        router.registerUnary(Method.Stat.self) { try await self.stat(request: $0, context: $1) }
        router.registerUnary(Method.FilesystemOperation.self) { try await self.filesystemOperation(request: $0, context: $1) }
    }

    func mkdir(request: Com_Apple_Containerization_Sandbox_V3_MkdirRequest, context: GRPCCore.ServerContext)
        async throws -> Com_Apple_Containerization_Sandbox_V3_MkdirResponse
    {
        log.debug(
            "mkdir",
            metadata: [
                "path": "\(request.path)",
                "all": "\(request.all)",
            ])

        do {
            try FileManager.default.createDirectory(
                atPath: request.path,
                withIntermediateDirectories: request.all
            )
        } catch {
            log.error(
                "mkdir",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(code: .internalError, message: "mkdir", cause: error)
        }

        return .init()
    }

    func writeFile(request: Com_Apple_Containerization_Sandbox_V3_WriteFileRequest, context: GRPCCore.ServerContext)
        async throws -> Com_Apple_Containerization_Sandbox_V3_WriteFileResponse
    {
        log.debug(
            "writeFile",
            metadata: [
                "path": "\(request.path)",
                "mode": "\(request.mode)",
                "dataSize": "\(request.data.count)",
            ])

        do {
            if request.flags.createParentDirs {
                let fileURL = URL(fileURLWithPath: request.path)
                let parentDir = fileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(
                    at: parentDir,
                    withIntermediateDirectories: true
                )
            }

            var flags = O_WRONLY
            if request.flags.createIfMissing {
                flags |= O_CREAT
            }
            if request.flags.append {
                flags |= O_APPEND
            } else {
                flags |= O_TRUNC
            }

            let mode = request.mode > 0 ? mode_t(request.mode) : mode_t(0o644)
            let fd = unsafe open(request.path, flags, mode)
            guard fd != -1 else {
                let error = swiftErrno("open", log: log)
                throw RPCError(
                    code: .internalError,
                    message: "writeFile: failed to open file",
                    cause: error
                )
            }

            let fh = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try fh.write(contentsOf: request.data)
        } catch {
            log.error(
                "writeFile",
                metadata: [
                    "error": "\(error)"
                ])
            if error is RPCError {
                throw error
            }
            throw RPCError(
                code: .internalError,
                message: "writeFile",
                cause: error
            )
        }

        return .init()
    }

    func stat(
        request: Com_Apple_Containerization_Sandbox_V3_StatRequest,
        context: GRPCCore.ServerContext,
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_StatResponse {
        log.debug(
            "stat",
            metadata: [
                "root": "\(request.root)",
                "path": "\(request.path)",
            ]
        )

        #if os(Linux)
        let rootFd = try openRootDirectory(request.root, log: log)
        defer { close(rootFd) }

        // O_PATH avoids blocking on FIFOs/devices while preserving confined symlink following.
        let fd = RootfsResolver.openInRoot(dirFd: rootFd, path: request.path, flags: RootfsResolver.oPath | O_CLOEXEC)
        if fd == -1 {
            let error = swiftErrno("openat2", log: log)
            if error.code == .ENOENT {
                throw RPCError(
                    code: .notFound,
                    message: "stat: path not found '\(request.path)'",
                    cause: error
                )
            }
            return .with { $0.error = "\(error)" }
        }
        defer { close(fd) }

        var s = _stat_struct()
        guard unsafe fstat(fd, &s) == 0 else {
            return .with { $0.error = "\(swiftErrno("fstat", log: log))" }
        }
        return .with {
            $0.stat = .with {
                $0.dev = UInt64(s.st_dev)
                $0.ino = UInt64(s.st_ino)
                $0.mode = s.st_mode
                $0.nlink = UInt64(s.st_nlink)
                $0.uid = s.st_uid
                $0.gid = s.st_gid
                $0.rdev = UInt64(s.st_rdev)
                $0.size = Int64(s.st_size)
                $0.blksize = Int64(s.st_blksize)
                $0.blocks = Int64(s.st_blocks)
                $0.atime = .with {
                    $0.seconds = Int64(s.st_atim.tv_sec)
                    $0.nanos = Int32(s.st_atim.tv_nsec)
                }
                $0.mtime = .with {
                    $0.seconds = Int64(s.st_mtim.tv_sec)
                    $0.nanos = Int32(s.st_mtim.tv_nsec)
                }
                $0.ctime = .with {
                    $0.seconds = Int64(s.st_ctim.tv_sec)
                    $0.nanos = Int32(s.st_ctim.tv_nsec)
                }
            }
        }
        #else
        fatalError("stat not supported on platform")
        #endif
    }

    func mount(request: Com_Apple_Containerization_Sandbox_V3_MountRequest, context: GRPCCore.ServerContext)
        async throws -> Com_Apple_Containerization_Sandbox_V3_MountResponse
    {
        log.debug(
            "mount",
            metadata: [
                "type": "\(request.type)",
                "source": "\(request.source)",
                "destination": "\(request.destination)",
            ])

        do {
            let mnt = Mount(
                type: request.type,
                source: request.source,
                target: request.destination,
                options: request.options
            )

            #if os(Linux)
            do {
                try mnt.mount(createWithPerms: 0o755)
            } catch {
                // A hot-plugged virtio device (virtio-blk / virtio-fs) may not
                // be enumerated by the guest yet when the host issues this
                // mount immediately after vm.add-disk / vm.add-fs: cloud-
                // hypervisor places the device on the PCI bus but the guest
                // does not always auto-probe it. Force a PCI rescan and retry
                // with a bounded wait. Scoped to hot-plug-candidate sources so
                // an ordinary mount failure isn't delayed.
                let hotplugCandidate = request.type == "virtiofs" || request.source.hasPrefix("/dev/vd")
                guard hotplugCandidate else { throw error }

                if let rescan = FileHandle(forWritingAtPath: "/sys/bus/pci/rescan") {
                    defer { try? rescan.close() }
                    do {
                        try rescan.write(contentsOf: Data("1".utf8))
                        log.info("mount: triggered PCI bus rescan for hot-plugged device")
                    } catch {
                        log.error("mount: PCI rescan write failed", metadata: ["error": "\(error)"])
                    }
                } else {
                    log.error("mount: cannot open /sys/bus/pci/rescan")
                }

                var mounted = false
                for attempt in 1...20 {  // up to ~2s for the device to enumerate
                    try? await Task.sleep(for: .milliseconds(100))
                    do {
                        try mnt.mount(createWithPerms: 0o755)
                        log.info("mount: succeeded after PCI rescan", metadata: ["attempt": "\(attempt)"])
                        mounted = true
                        break
                    } catch {
                        continue
                    }
                }
                if !mounted {
                    throw error
                }
            }
            return .init()
            #else
            fatalError("mount not supported on platform")
            #endif
        } catch {
            log.error(
                "mount",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(code: .internalError, message: "mount", cause: error)
        }
    }

    func filesystemOperation(request: Com_Apple_Containerization_Sandbox_V3_FilesystemOperationRequest, context: GRPCCore.ServerContext)
        async throws -> Com_Apple_Containerization_Sandbox_V3_FilesystemOperationResponse
    {
        let path = FilePath(request.path)
        guard let operation = request.operation else {
            throw ContainerizationError(
                .invalidArgument,
                message: "operation is required"
            )
        }

        // Without a container, the path is resolved in vminitd's own mount namespace.
        guard request.hasContainerID else {
            log.debug(
                "filesystemOperation",
                metadata: [
                    "operation": "\(operation)",
                    "path": "\(path)",
                ])
            if !path.isAbsolute {
                throw RPCError(code: .invalidArgument, message: "path must be absolute")
            }
            try doFilesystemOperation(path: path, operation: operation)
            return .init()
        }

        guard let containerPid = try await containers.pid(ofContainer: request.containerID) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "container PID is not present"
            )
        }

        log.debug(
            "filesystemOperation",
            metadata: [
                "containerID": "\(request.containerID)",
                "containerPid": "\(containerPid)",
                "operation": "\(operation)",
                "path": "\(path)",
            ])

        if !path.isAbsolute {
            throw RPCError(code: .invalidArgument, message: "path must be absolute")
        }

        let selfMountFd = unsafe open("/proc/self/ns/mnt", O_RDONLY | O_CLOEXEC)
        if selfMountFd < 0 {
            let error = swiftErrno("open", log: log)
            throw RPCError(code: .internalError, message: "failed to open self mount namespace", cause: error)
        }

        defer { close(selfMountFd) }

        let containerMountFd = unsafe open("/proc/\(containerPid)/ns/mnt", O_RDONLY | O_CLOEXEC)
        if containerMountFd < 0 {
            let error = swiftErrno("open", log: log)
            throw RPCError(code: .internalError, message: "failed to open container mount namespace", cause: error)
        }

        defer { close(containerMountFd) }

        var finfo = _stat_struct()
        let selfMountStat = unsafe fstat(selfMountFd, &finfo)
        if selfMountStat != 0 {
            let error = swiftErrno("fstat", log: log)
            throw RPCError(code: .internalError, message: "failed to stat self mount namespace", cause: error)
        }
        let selfInode = finfo.st_ino

        let containerMountStat = unsafe fstat(containerMountFd, &finfo)
        if containerMountStat != 0 {
            let error = swiftErrno("fstat", log: log)
            throw RPCError(code: .internalError, message: "failed to stat container mount namespace", cause: error)
        }
        let containerInode = finfo.st_ino

        if selfInode == containerInode {
            try doFilesystemOperation(path: path, operation: operation)
        } else {
            try await self.runOnDedicatedThread {
                if unshare(CLONE_FS) != 0 {
                    let error = swiftErrno("unshare(CLONE_FS)", log: self.log)
                    throw RPCError(code: .internalError, message: "failed to unshare filesystem namespace", cause: error)
                }
                if setns(containerMountFd, CLONE_NEWNS) != 0 {
                    let error = swiftErrno("setns(CLONE_NEWNS)", log: self.log)
                    throw RPCError(code: .internalError, message: "failed to enter container mount namespace", cause: error)
                }
                try self.doFilesystemOperation(path: path, operation: operation)
            }
        }

        return .init()
    }

    private func doFilesystemOperation(
        path: FilePath,
        operation: Com_Apple_Containerization_Sandbox_V3_FilesystemOperationRequest.OneOf_Operation
    ) throws {
        var finfo = _stat_struct()
        let rc = unsafe _stat(path.string, &finfo)
        if rc != 0 {
            let error = swiftErrno("stat", log: log)
            throw RPCError(code: .notFound, message: "failed to stat path", cause: error)
        }

        let fd = unsafe open(path.string, O_RDONLY | O_NOFOLLOW)
        if fd < 0 {
            if errno == ELOOP {
                throw RPCError(code: .internalError, message: "path cannot be a symlink")
            }
            let error = swiftErrno("open", log: log)
            throw RPCError(code: .internalError, message: "failed to open path", cause: error)
        }

        defer { close(fd) }

        do {
            switch operation {
            case .freeze(_):
                try freezeFilesystem(fd: fd)
            case .thaw(_):
                try thawFilesystem(fd: fd)
            case .trim(let params):
                switch params.schedule {
                case .oneShot(_):
                    try trimFilesystem(fd: fd)
                case .none:
                    throw RPCError(code: .invalidArgument, message: "trim schedule must be specified")
                }
            }
        } catch {
            log.error(
                "filesystemOperation",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(code: .internalError, message: "filesystemOperation", cause: error)
        }
    }

    private func freezeFilesystem(fd: Int32) throws {
        let FIFREEZE: UInt = 0xC004_5877
        let rc: CInt = ioctl(fd, FIFREEZE, 0)
        if rc != 0 {
            let error = swiftErrno("ioctl(FIFREEZE)", log: log)
            throw RPCError(code: .internalError, message: "freeze failed", cause: error)
        }
    }

    private func thawFilesystem(fd: Int32) throws {
        let FITHAW: UInt = 0xC004_5878
        let rc: CInt = ioctl(fd, FITHAW, 0)
        if rc != 0 {
            let error = swiftErrno("ioctl(FITHAW)", log: log)
            throw RPCError(code: .internalError, message: "thaw failed", cause: error)
        }
    }

    private struct fitrim_range {
        var start: UInt64
        var len: UInt64
        var min_len: UInt64
    }

    private func trimFilesystem(fd: Int32) throws {
        let FITRIM: UInt = 0xC018_5879
        var trange = fitrim_range(start: 0, len: UInt64.max, min_len: 0)
        let rc: CInt = unsafe ioctl(fd, FITRIM, &trange)
        if rc != 0 {
            let error = swiftErrno("ioctl(FITRIM)", log: log)
            throw RPCError(code: .internalError, message: "trim failed", cause: error)
        }
    }

    func umount(request: Com_Apple_Containerization_Sandbox_V3_UmountRequest, context: GRPCCore.ServerContext)
        async throws -> Com_Apple_Containerization_Sandbox_V3_UmountResponse
    {
        log.debug(
            "umount",
            metadata: [
                "path": "\(request.path)",
                "flags": "\(request.flags)",
            ])

        #if os(Linux)
        // Best effort EBUSY handle.
        for _ in 0...50 {
            let result = unsafe _umount(request.path, request.flags)
            if result == -1 {
                if errno == EBUSY {
                    try await Task.sleep(for: .milliseconds(10))
                    continue
                }
                let error = swiftErrno("umount", log: log)

                log.error(
                    "umount",
                    metadata: [
                        "error": "\(error)"
                    ])
                throw RPCError(code: .invalidArgument, message: "umount", cause: error)
            }
            break
        }
        return .init()
        #else
        fatalError("umount not supported on platform")
        #endif
    }

    private func runOnDedicatedThread<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread {
                do {
                    let result = try work()
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            thread.start()
        }
    }
}

#endif
