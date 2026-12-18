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

import ContainerizationArchive
import ContainerizationOS
import CoreSystem
import CoreSandboxContext
import Foundation
import GRPCCore
import Logging
import NIOPosix
import SystemPackage
import VminitdServer

#if canImport(Musl)
import Musl
private typealias _stat_struct = Musl.stat
#elseif canImport(Glibc)
import Glibc
private typealias _stat_struct = Glibc.stat
#endif

/// Serves the SandboxContext Copy method: files and tar archives between the host
/// and the guest filesystem over a vsock connection. Depends on libarchive.
public struct CopyService: RegistrableRPCService {
    let log: Logger
    let blockingPool: NIOThreadPool

    /// Copies run their blocking I/O on `blockingPool`.
    public init(log: Logger, blockingPool: NIOThreadPool) {
        self.log = log
        self.blockingPool = blockingPool
    }

    public func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        typealias Method = Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method
        router.registerServerStreaming(Method.Copy.self) { try await self.copy(request: $0, response: $1, context: $2) }
    }

    // Chunk size for streaming file transfers (1MB).
    private static let copyChunkSize = 1024 * 1024

    func copy(
        request: Com_Apple_Containerization_Sandbox_V3_CopyRequest,
        response: GRPCCore.RPCWriter<Com_Apple_Containerization_Sandbox_V3_CopyResponse>,
        context: GRPCCore.ServerContext
    ) async throws {
        let path = request.path
        let vsockPort = request.vsockPort

        log.debug(
            "copy",
            metadata: [
                "direction": "\(request.direction)",
                "root": "\(request.root)",
                "path": "\(path)",
                "vsockPort": "\(vsockPort)",
                "isArchive": "\(request.isArchive)",
                "mode": "\(request.mode)",
                "createParents": "\(request.createParents)",
            ])

        do {
            switch request.direction {
            case .copyIn:
                try await handleCopyIn(request: request, response: response)
            case .copyOut:
                try await handleCopyOut(request: request, response: response)
            case .UNRECOGNIZED(let value):
                throw RPCError(code: .invalidArgument, message: "copy: unrecognized direction \(value)")
            }
        } catch {
            log.error(
                "copy failed",
                metadata: [
                    "direction": "\(request.direction)",
                    "path": "\(path)",
                    "error": "\(error)",
                ])
            if error is RPCError {
                throw error
            }
            throw RPCError(code: .internalError, message: "copy failed", cause: error)
        }
    }

    /// Handle a COPY_IN request: connect to host vsock port, read data, write to guest filesystem.
    private func handleCopyIn(
        request: Com_Apple_Containerization_Sandbox_V3_CopyRequest,
        response: GRPCCore.RPCWriter<Com_Apple_Containerization_Sandbox_V3_CopyResponse>
    ) async throws {
        let root = request.root
        let path = request.path
        let isArchive = request.isArchive

        // Connect to the host's vsock port for data transfer.
        let vsockType = VsockType(port: request.vsockPort, cid: VsockType.hostCID)
        let sock = try Socket(type: vsockType, closeOnDeinit: false)
        try sock.connect()
        let sockFd = sock.fileDescriptor

        // Dispatch blocking I/O onto the thread pool.
        let rejected: [String] = try await blockingPool.runIfActive { [self] in
            defer { try? sock.close() }

            let rootFd = try openRootDirectory(root, log: log)
            defer { close(rootFd) }

            guard isArchive else {
                if request.createParents {
                    try RootfsResolver.createDirectoryInRoot(dirFd: rootFd, path: FilePath(path).removingLastComponent().string)
                }

                let mode = request.mode > 0 ? UInt64(request.mode) : 0o644
                let fd = RootfsResolver.openInRoot(dirFd: rootFd, path: path, flags: O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, mode: mode)
                guard fd != -1 else {
                    throw RPCError(
                        code: .internalError,
                        message: "copy: failed to open file '\(path)': \(swiftErrno("openat2", log: log))"
                    )
                }
                defer { close(fd) }

                var buf = [UInt8](repeating: 0, count: Self.copyChunkSize)
                while true {
                    let n = unsafe read(sockFd, &buf, buf.count)
                    if n == 0 { break }
                    guard n > 0 else {
                        throw RPCError(
                            code: .internalError,
                            message: "copy: vsock read error: \(swiftErrno("read", log: log))"
                        )
                    }
                    var written = 0
                    while written < n {
                        let w = buf.withUnsafeBytes { ptr in
                            unsafe write(fd, ptr.baseAddress! + written, n - written)
                        }
                        guard w > 0 else {
                            throw RPCError(
                                code: .internalError,
                                message: "copy: write error: \(swiftErrno("write", log: log))"
                            )
                        }
                        written += w
                    }
                }
                return []
            }

            // /proc/self/fd pins the resolved directory against path swaps during extraction.
            return try RootfsResolver.withDirectoryInRoot(dirFd: rootFd, path: path) { destFd in
                let fileHandle = FileHandle(fileDescriptor: sockFd, closeOnDealloc: false)
                let reader = try ArchiveReader(format: .pax, filter: .gzip, fileHandle: fileHandle)
                return try reader.extractContents(to: URL(fileURLWithPath: "/proc/self/fd/\(destFd)"))
            }
        }

        if !rejected.isEmpty {
            log.info("copy: archive extracted", metadata: ["path": "\(path)", "rejectedCount": "\(rejected.count)"])
            for rejectedPath in rejected {
                log.error("copy: rejected archive path", metadata: ["path": "\(rejectedPath)"])
            }
        }

        log.debug("copy: copyIn complete", metadata: ["path": "\(path)", "isArchive": "\(isArchive)"])

        // Send completion response.
        try await response.write(.with { $0.status = .complete })
    }

    /// Handle a COPY_OUT request: stat path, send metadata, connect to host vsock port, write data.
    private func handleCopyOut(
        request: Com_Apple_Containerization_Sandbox_V3_CopyRequest,
        response: GRPCCore.RPCWriter<Com_Apple_Containerization_Sandbox_V3_CopyResponse>
    ) async throws {
        let root = request.root
        let path = request.path

        // O_PATH avoids blocking on special files before we validate the resolved type.
        let rootFd = try openRootDirectory(root, log: log)
        defer { close(rootFd) }

        let fd = RootfsResolver.openInRoot(dirFd: rootFd, path: path, flags: RootfsResolver.oPath | O_CLOEXEC)
        guard fd != -1 else {
            let error = swiftErrno("openat2", log: log)
            if error.code == .ENOENT {
                throw RPCError(code: .notFound, message: "copy: path not found '\(path)'", cause: error)
            }
            throw RPCError(code: .internalError, message: "copy: failed to open '\(path)'", cause: error)
        }
        defer { close(fd) }

        var s = _stat_struct()
        guard unsafe fstat(fd, &s) == 0 else {
            throw RPCError(code: .internalError, message: "copy: failed to stat '\(path)': \(swiftErrno("fstat", log: log))")
        }
        let fileType = s.st_mode & UInt32(S_IFMT)
        let isArchive = fileType == UInt32(S_IFDIR)
        guard isArchive || fileType == UInt32(S_IFREG) else {
            throw RPCError(code: .invalidArgument, message: "copy: cannot copy out '\(path)': unsupported file type")
        }
        let totalSize: UInt64 = isArchive ? 0 : UInt64(s.st_size)

        // Send metadata response BEFORE connecting to vsock, so host knows what to expect.
        try await response.write(
            .with {
                $0.status = .metadata
                $0.isArchive = isArchive
                $0.totalSize = totalSize
            })

        // Connect to the host's vsock port and dispatch blocking I/O onto the thread pool.
        let vsockType = VsockType(port: request.vsockPort, cid: VsockType.hostCID)
        let sock = try Socket(type: vsockType, closeOnDeinit: false)
        try sock.connect()

        try await blockingPool.runIfActive { [self] in
            defer { try? sock.close() }

            if isArchive {
                // TODO: archiveDirectory is path-based; running containers can still
                // race directory copyOut. Close this with an fd-relative archive writer.
                let source = try FileDescriptorOps.getCanonicalPath(FileDescriptor(rawValue: fd)).string
                let writer = try ArchiveWriter(configuration: .init(format: .pax, filter: .gzip))
                try writer.open(fileDescriptor: sock.fileDescriptor)
                try writer.archiveDirectory(URL(fileURLWithPath: source))
                try writer.finishEncoding()
            } else {
                // Reopen through the pinned fd after confirming this is a regular file.
                let srcFd = unsafe open("/proc/self/fd/\(fd)", O_RDONLY | O_CLOEXEC)
                guard srcFd != -1 else {
                    throw RPCError(code: .internalError, message: "copy: failed to open '\(path)': \(swiftErrno("open", log: log))")
                }
                defer { close(srcFd) }

                var buf = [UInt8](repeating: 0, count: Self.copyChunkSize)
                while true {
                    let n = unsafe read(srcFd, &buf, buf.count)
                    if n == 0 { break }
                    guard n > 0 else {
                        throw RPCError(
                            code: .internalError,
                            message: "copy: read error: \(swiftErrno("read", log: log))"
                        )
                    }
                    var written = 0
                    while written < n {
                        let w = buf.withUnsafeBytes { ptr in
                            unsafe write(sock.fileDescriptor, ptr.baseAddress! + written, n - written)
                        }
                        guard w > 0 else {
                            throw RPCError(
                                code: .internalError,
                                message: "copy: vsock write error: \(swiftErrno("write", log: log))"
                            )
                        }
                        written += w
                    }
                }
            }
        }

        log.debug(
            "copy: copyOut complete",
            metadata: [
                "path": "\(path)",
                "isArchive": "\(isArchive)",
            ])

        // Send completion response after vsock data transfer is done.
        try await response.write(.with { $0.status = .complete })
    }
}

#endif
