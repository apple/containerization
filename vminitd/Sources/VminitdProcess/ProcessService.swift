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
import ContainerizationError
import ContainerizationOS
import CoreNetlink
import CoreOCI
import CoreSandboxContext
import Foundation
import GRPCCore
import GRPCProtobuf
import CoreShim
import Logging
import SwiftProtobuf
import SystemPackage
import VminitdServer

extension ContainerizationError {
    func toRPCError(operation: String) -> RPCError {
        let message = "\(operation): \(self)"
        let code: RPCError.Code = {
            switch self.code {
            case .invalidArgument:
                return .invalidArgument
            case .notFound:
                return .notFound
            case .exists:
                return .alreadyExists
            case .cancelled:
                return .cancelled
            case .unsupported:
                return .unimplemented
            case .unknown:
                return .unknown
            case .internalError:
                return .internalError
            case .interrupted:
                return .unavailable
            case .invalidState:
                return .failedPrecondition
            case .timeout:
                return .deadlineExceeded
            default:
                return .internalError
            }
        }()
        return RPCError(code: code, message: message, cause: self)
    }
}

/// Serves the SandboxContext methods for container and root processes: CreateProcess,
/// StartProcess, KillProcess, WaitProcess, DeleteProcess, ResizeProcess,
/// CloseProcessStdin and ContainerStatistics.
public struct ProcessService: RegistrableRPCService {
    let log: Logger
    let state: ContainerState

    /// `state` holds the containers and root processes the methods act on.
    public init(log: Logger, state: ContainerState) {
        self.log = log
        self.state = state
    }

    public func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        typealias Method = Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method
        router.registerUnary(Method.CreateProcess.self) { try await self.createProcess(request: $0, context: $1) }
        router.registerUnary(Method.DeleteProcess.self) { try await self.deleteProcess(request: $0, context: $1) }
        router.registerUnary(Method.StartProcess.self) { try await self.startProcess(request: $0, context: $1) }
        router.registerUnary(Method.KillProcess.self) { try await self.killProcess(request: $0, context: $1) }
        router.registerUnary(Method.WaitProcess.self) { try await self.waitProcess(request: $0, context: $1) }
        router.registerUnary(Method.ResizeProcess.self) { try await self.resizeProcess(request: $0, context: $1) }
        router.registerUnary(Method.CloseProcessStdin.self) { try await self.closeProcessStdin(request: $0, context: $1) }
        router.registerUnary(Method.ContainerStatistics.self) { try await self.containerStatistics(request: $0, context: $1) }
    }
}

extension ProcessService {
    func createProcess(
        request: Com_Apple_Containerization_Sandbox_V3_CreateProcessRequest, context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_CreateProcessResponse {
        log.debug(
            "createProcess",
            metadata: [
                "id": "\(request.id)",
                "containerID": "\(request.containerID)",
                "stdin": "Port: \(request.stdin)",
                "stdout": "Port: \(request.stdout)",
                "stderr": "Port: \(request.stderr)",
            ])

        do {
            var ociSpec = try JSONDecoder().decode(
                CoreOCI.Spec.self,
                from: request.configuration
            )

            if !request.hasContainerID {

                guard let process = ociSpec.process else {
                    throw ContainerizationError(
                        .invalidArgument,
                        message: "oci runtime spec missing process configuration"
                    )
                }

                let stdioPorts = HostStdio(
                    stdin: request.hasStdin ? request.stdin : nil,
                    stdout: request.hasStdout ? request.stdout : nil,
                    stderr: request.hasStderr ? request.stderr : nil,
                    terminal: process.terminal
                )

                try await self.state.createRootProcess(
                    id: request.id,
                    stdio: stdioPorts,
                    process: process,
                    resources: ociSpec.linux?.resources,
                    log: self.log
                )
                return .init()
            }

            try ociAlterations(id: request.id, ociSpec: &ociSpec)

            guard let process = ociSpec.process else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "oci runtime spec missing process configuration"
                )
            }

            let stdioPorts = HostStdio(
                stdin: request.hasStdin ? request.stdin : nil,
                stdout: request.hasStdout ? request.stdout : nil,
                stderr: request.hasStderr ? request.stderr : nil,
                terminal: process.terminal
            )

            // This is an exec.
            if let container = await self.state.containers[request.containerID] {
                try await container.createExec(
                    id: request.id,
                    stdio: stdioPorts,
                    process: process
                )
            } else {
                // We need to make our new fangled container.
                // The process ID must match the container ID for this.
                guard request.id == request.containerID else {
                    throw ContainerizationError(
                        .invalidArgument,
                        message: "init process id must match container id"
                    )
                }

                // Write the etc/hostname file in the container rootfs since some init-systems
                // depend on it.
                let hostname = ociSpec.hostname
                if let root = ociSpec.root, !hostname.isEmpty {
                    let etc = URL(fileURLWithPath: root.path).appendingPathComponent("etc")
                    try FileManager.default.createDirectory(atPath: etc.path, withIntermediateDirectories: true)
                    let hostnamePath = etc.appendingPathComponent("hostname")
                    try hostname.write(toFile: hostnamePath.path, atomically: true, encoding: .utf8)
                }

                let ctr = try await ManagedContainer(
                    id: request.id,
                    stdio: stdioPorts,
                    spec: ociSpec,
                    ociRuntimePath: request.hasOciRuntimePath ? request.ociRuntimePath : nil,
                    log: self.log
                )
                try await self.state.add(container: ctr)
            }

            return .init()
        } catch let err as ContainerizationError {
            log.error(
                "createProcess",
                metadata: [
                    "id": "\(request.id)",
                    "containerID": "\(request.containerID)",
                    "error": "\(err)",
                ])
            throw err.toRPCError(operation: "createProcess: failed to create process")
        } catch {
            log.error(
                "createProcess",
                metadata: [
                    "id": "\(request.id)",
                    "containerID": "\(request.containerID)",
                    "error": "\(error)",
                ])
            if error is RPCError {
                throw error
            }
            throw RPCError(code: .internalError, message: "createProcess: \(error)", cause: error)
        }
    }

    func killProcess(
        request: Com_Apple_Containerization_Sandbox_V3_KillProcessRequest,
        context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_KillProcessResponse {
        log.debug(
            "killProcess",
            metadata: [
                "id": "\(request.id)",
                "containerID": "\(request.containerID)",
                "signal": "\(request.signal)",
            ])

        do {
            if !request.hasContainerID {
                try await self.state.killRootProcess(id: request.id, signal: request.signal)
                return .init()
            }

            let ctr = try await self.state.get(container: request.containerID)
            try await ctr.kill(execID: request.id, request.signal)

            return .init()
        } catch let err as ContainerizationError {
            log.error(
                "killProcess",
                metadata: [
                    "id": "\(request.id)",
                    "containerID": "\(request.containerID)",
                    "error": "\(err)",
                ])
            throw err.toRPCError(operation: "killProcess: failed to kill process")
        } catch {
            log.error(
                "killProcess",
                metadata: [
                    "id": "\(request.id)",
                    "containerID": "\(request.containerID)",
                    "error": "\(error)",
                ])
            throw RPCError(code: .internalError, message: "killProcess: failed to kill process: \(error)")
        }
    }

    func deleteProcess(
        request: Com_Apple_Containerization_Sandbox_V3_DeleteProcessRequest, context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_DeleteProcessResponse {
        log.debug(
            "deleteProcess",
            metadata: [
                "id": "\(request.id)",
                "containerID": "\(request.containerID)",
            ])

        do {
            if !request.hasContainerID {
                try await self.state.deleteRootProcess(id: request.id)
                return .init()
            }

            let ctr = try await self.state.get(container: request.containerID)

            // Are we trying to delete the container itself?
            if request.id == request.containerID {
                try await ctr.delete()
                try await state.remove(container: request.id)
            } else {
                // Or just a single exec.
                try await ctr.deleteExec(id: request.id)
            }

            return .init()
        } catch let err as ContainerizationError {
            log.error(
                "deleteProcess",
                metadata: [
                    "id": "\(request.id)",
                    "containerID": "\(request.containerID)",
                    "error": "\(err)",
                ])
            throw err.toRPCError(operation: "deleteProcess: failed to delete process")
        } catch {
            log.error(
                "deleteProcess",
                metadata: [
                    "id": "\(request.id)",
                    "containerID": "\(request.containerID)",
                    "error": "\(error)",
                ])
            throw RPCError(
                code: .internalError,
                message: "deleteProcess: \(error)"
            )
        }
    }

    func startProcess(
        request: Com_Apple_Containerization_Sandbox_V3_StartProcessRequest, context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_StartProcessResponse {
        log.debug(
            "startProcess",
            metadata: [
                "id": "\(request.id)",
                "containerID": "\(request.containerID)",
            ])

        do {
            if !request.hasContainerID {
                let pid = try await self.state.startRootProcess(id: request.id)
                return .with { $0.pid = pid }
            }

            let ctr = try await self.state.get(container: request.containerID)
            let pid = try await ctr.start(execID: request.id)

            return .with {
                $0.pid = pid
            }
        } catch let err as ContainerizationError {
            log.error(
                "startProcess",
                metadata: [
                    "id": "\(request.id)",
                    "containerID": "\(request.containerID)",
                    "error": "\(err)",
                ])
            throw err.toRPCError(operation: "startProcess: failed to start process")
        } catch {
            log.error(
                "startProcess",
                metadata: [
                    "id": "\(request.id)",
                    "containerID": "\(request.containerID)",
                    "error": "\(error)",
                ])
            throw RPCError(
                code: .internalError,
                message: "startProcess: failed to start process",
                cause: error
            )
        }
    }

    func resizeProcess(
        request: Com_Apple_Containerization_Sandbox_V3_ResizeProcessRequest, context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_ResizeProcessResponse {
        log.debug(
            "resizeProcess",
            metadata: [
                "id": "\(request.id)",
                "containerID": "\(request.containerID)",
            ])

        do {
            if !request.hasContainerID {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "processes in the root of the vm not implemented"
                )
            }

            let ctr = try await self.state.get(container: request.containerID)
            let size = Terminal.Size(
                width: UInt16(request.columns),
                height: UInt16(request.rows)
            )
            try await ctr.resize(execID: request.id, size: size)
        } catch let err as ContainerizationError {
            log.error(
                "resizeProcess",
                metadata: [
                    "id": "\(request.id)",
                    "containerID": "\(request.containerID)",
                    "error": "\(err)",
                ])
            throw err.toRPCError(operation: "resizeProcess: failed to resize process")
        } catch {
            log.error(
                "resizeProcess",
                metadata: [
                    "id": "\(request.id)",
                    "containerID": "\(request.containerID)",
                    "error": "\(error)",
                ])
            throw RPCError(
                code: .internalError,
                message: "resizeProcess: failed to resize process",
                cause: error
            )
        }

        return .init()
    }

    func waitProcess(
        request: Com_Apple_Containerization_Sandbox_V3_WaitProcessRequest, context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_WaitProcessResponse {
        log.debug(
            "waitProcess",
            metadata: [
                "id": "\(request.id)",
                "containerID": "\(request.containerID)",
            ])

        do {
            let exitStatus =
                request.hasContainerID
                ? try await self.state.get(container: request.containerID).wait(execID: request.id)
                : try await self.state.waitRootProcess(id: request.id)

            return .with {
                $0.exitCode = exitStatus.exitCode
                $0.exitedAt = Google_Protobuf_Timestamp(date: exitStatus.exitedAt)
            }
        } catch let err as ContainerizationError {
            log.error(
                "waitProcess",
                metadata: [
                    "id": "\(request.id)",
                    "containerID": "\(request.containerID)",
                    "error": "\(err)",
                ])
            throw err.toRPCError(operation: "waitProcess: failed to wait on process")
        } catch {
            log.error(
                "waitProcess",
                metadata: [
                    "id": "\(request.id)",
                    "containerID": "\(request.containerID)",
                    "error": "\(error)",
                ])
            throw RPCError(
                code: .internalError,
                message: "waitProcess: failed to wait on process",
                cause: error
            )
        }
    }

    func closeProcessStdin(
        request: Com_Apple_Containerization_Sandbox_V3_CloseProcessStdinRequest, context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_CloseProcessStdinResponse {
        log.debug(
            "closeProcessStdin",
            metadata: [
                "id": "\(request.id)",
                "containerID": "\(request.containerID)",
            ])

        do {
            if !request.hasContainerID {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "processes in the root of the vm not implemented"
                )
            }

            let ctr = try await self.state.get(container: request.containerID)

            try await ctr.closeStdin(execID: request.id)

            return .init()
        } catch let err as ContainerizationError {
            log.error(
                "closeProcessStdin",
                metadata: [
                    "id": "\(request.id)",
                    "containerID": "\(request.containerID)",
                    "error": "\(err)",
                ])
            throw err.toRPCError(operation: "closeProcessStdin: failed to close process stdin")
        } catch {
            log.error(
                "closeProcessStdin",
                metadata: [
                    "id": "\(request.id)",
                    "containerID": "\(request.containerID)",
                    "error": "\(error)",
                ])
            throw RPCError(
                code: .internalError,
                message: "closeProcessStdin: failed to close process stdin",
                cause: error
            )
        }
    }

    func containerStatistics(
        request: Com_Apple_Containerization_Sandbox_V3_ContainerStatisticsRequest,
        context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_ContainerStatisticsResponse {
        log.debug(
            "containerStatistics",
            metadata: [
                "container_ids": "\(request.containerIds)",
                "categories": "\(request.categories)",
            ])

        do {
            // Parse requested categories (empty = all)
            let categories = Set(request.categories)
            let wantAll = categories.isEmpty
            let wantProcess = wantAll || categories.contains(.process)
            let wantMemory = wantAll || categories.contains(.memory)
            let wantCPU = wantAll || categories.contains(.cpu)
            let wantBlockIO = wantAll || categories.contains(.blockIo)
            let wantNetwork = wantAll || categories.contains(.network)
            let wantMemoryEvents = wantAll || categories.contains(.memoryEvents)
            let wantFilesystem = wantAll || categories.contains(.filesystem)

            // Get all network interfaces (skip loopback) only if needed
            let interfaces = wantNetwork ? try getNetworkInterfaces() : []

            // Get containers to query
            let containerIDs: [String]
            if request.containerIds.isEmpty {
                containerIDs = await Array(state.containers.keys)
            } else {
                containerIDs = request.containerIds
            }

            var containerStats: [Com_Apple_Containerization_Sandbox_V3_ContainerStats] = []

            for containerID in containerIDs {
                let container = try await state.get(container: containerID)

                // Only read the cgroup stat groups that were requested.
                var cgCategories: Cgroup2StatsCategory = []
                if wantProcess { cgCategories.insert(.pids) }
                if wantMemory { cgCategories.insert(.memory) }
                if wantCPU { cgCategories.insert(.cpu) }
                if wantBlockIO { cgCategories.insert(.io) }

                let cgStats: Cgroup2Stats? = cgCategories.isEmpty ? nil : try await container.stats(cgCategories)

                // Get network stats only if requested
                var networkStats: [Com_Apple_Containerization_Sandbox_V3_NetworkStats] = []
                if wantNetwork {
                    let socket = try DefaultNetlinkSocket()
                    let session = NetlinkSession(socket: socket, log: log)
                    for interface in interfaces {
                        let responses = try session.linkGet(interface: interface, includeStats: true)
                        if responses.count == 1, let stats = try responses[0].getStatistics() {
                            networkStats.append(
                                .with {
                                    $0.interface = interface
                                    $0.receivedPackets = stats.rxPackets
                                    $0.transmittedPackets = stats.txPackets
                                    $0.receivedBytes = stats.rxBytes
                                    $0.transmittedBytes = stats.txBytes
                                    $0.receivedErrors = stats.rxErrors
                                    $0.transmittedErrors = stats.txErrors
                                    $0.receivedDropped = stats.rxDropped
                                    $0.transmittedDropped = stats.txDropped
                                })
                        }
                    }
                }

                // Protocol counters are per network namespace, so read them from the
                // container's own (the VM's, unless the container has a private one).
                var protocolStats: Com_Apple_Containerization_Sandbox_V3_NetworkProtocolStats?
                if wantNetwork {
                    do {
                        protocolStats = Self.mapProtocolStats(try ProcNetSnmp.read(pid: await container.pid))
                    } catch {
                        log.warning("failed to read protocol stats", metadata: ["error": "\(error)"])
                    }
                }

                // Get memory events only if requested
                var memoryEvents: MemoryEvents?
                if wantMemoryEvents {
                    memoryEvents = try await container.getMemoryEvents()
                }

                // Get filesystem usage only if requested
                var filesystemStats: [(mountPoint: String, stat: CZ_Statfs)] = []
                if wantFilesystem {
                    let mountPoint = await container.rootfsPath
                    let stat = try await container.filesystemStats(of: mountPoint)
                    filesystemStats = [(mountPoint, stat)]
                }

                containerStats.append(
                    mapStatsToProto(
                        containerID: containerID,
                        cgStats: cgStats,
                        networkStats: networkStats,
                        protocolStats: protocolStats,
                        memoryEvents: memoryEvents,
                        filesystemStats: filesystemStats,
                        wantProcess: wantProcess,
                        wantMemory: wantMemory,
                        wantCPU: wantCPU,
                        wantBlockIO: wantBlockIO,
                        wantNetwork: wantNetwork,
                        wantMemoryEvents: wantMemoryEvents,
                        wantFilesystem: wantFilesystem
                    )
                )
            }

            return .with {
                $0.containers = containerStats
            }
        } catch {
            log.error(
                "containerStatistics",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(code: .internalError, message: "containerStatistics", cause: error)
        }
    }

    // NOTE: This is just crummy. It works because today the assumption is
    // every NIC in the root net namespace is for the container(s), but if we
    // ever supported individual containers having their own NICs/IPs then this
    // logic needs to change. We only create ethernet devices today too, so that's
    // what this filters for as well.
    private func getNetworkInterfaces() throws -> [String] {
        let netPath = URL(filePath: "/sys/class/net")
        let interfaces = try FileManager.default.contentsOfDirectory(
            at: netPath,
            includingPropertiesForKeys: nil
        )
        return
            interfaces
            .map { $0.lastPathComponent }
            .filter { $0.hasPrefix("eth") }
    }

    private static func mapProtocolStats(_ snmp: ProcNetSnmp) -> Com_Apple_Containerization_Sandbox_V3_NetworkProtocolStats {
        func counters(_ c: ProcNetSnmp.Counters) -> Com_Apple_Containerization_Sandbox_V3_NetworkProtocolCounters {
            .with {
                $0.receivedPackets = c.receivedPackets
                $0.transmittedPackets = c.transmittedPackets
                if let v = c.receivedBytes { $0.receivedBytes = v }
                if let v = c.transmittedBytes { $0.transmittedBytes = v }
                if let v = c.receivedDrops { $0.receivedDrops = v }
                if let v = c.transmittedDrops { $0.transmittedDrops = v }
                if let v = c.receivedErrors { $0.receivedErrors = v }
                if let v = c.transmittedErrors { $0.transmittedErrors = v }
            }
        }
        return .with {
            $0.tcp = counters(snmp.tcp)
            $0.udp = counters(snmp.udp)
            $0.icmp = counters(snmp.icmp)
            $0.ip = counters(snmp.ip)
            if let udp6 = snmp.udp6 { $0.udp6 = counters(udp6) }
            if let icmp6 = snmp.icmp6 { $0.icmp6 = counters(icmp6) }
            if let ip6 = snmp.ip6 { $0.ip6 = counters(ip6) }
        }
    }

    private func mapStatsToProto(
        containerID: String,
        cgStats: Cgroup2Stats?,
        networkStats: [Com_Apple_Containerization_Sandbox_V3_NetworkStats],
        protocolStats: Com_Apple_Containerization_Sandbox_V3_NetworkProtocolStats?,
        memoryEvents: MemoryEvents?,
        filesystemStats: [(mountPoint: String, stat: CZ_Statfs)],
        wantProcess: Bool,
        wantMemory: Bool,
        wantCPU: Bool,
        wantBlockIO: Bool,
        wantNetwork: Bool,
        wantMemoryEvents: Bool,
        wantFilesystem: Bool
    ) -> Com_Apple_Containerization_Sandbox_V3_ContainerStats {
        .with {
            $0.containerID = containerID

            if wantProcess, let pids = cgStats?.pids {
                $0.process = .with {
                    $0.current = pids.current
                    $0.limit = pids.max ?? 0
                }
            }

            if wantMemory, let memory = cgStats?.memory {
                $0.memory = .with {
                    $0.usageBytes = memory.usage
                    $0.limitBytes = memory.usageLimit ?? 0
                    $0.swapUsageBytes = memory.swapUsage ?? 0
                    $0.swapLimitBytes = memory.swapLimit ?? 0
                    $0.cacheBytes = memory.file
                    $0.kernelStackBytes = memory.kernelStack
                    $0.slabBytes = memory.slab
                    $0.pageFaults = memory.pgfault
                    $0.majorPageFaults = memory.pgmajfault
                    $0.inactiveFile = memory.inactiveFile
                    $0.anon = memory.anon
                    $0.workingsetRefaultAnon = memory.workingsetRefaultAnon
                    $0.workingsetRefaultFile = memory.workingsetRefaultFile
                    $0.pgstealKswapd = memory.pgstealKswapd
                    $0.pgstealDirect = memory.pgstealDirect
                    $0.pgstealKhugepaged = memory.pgstealKhugepaged
                }
            }

            if wantCPU, let cpu = cgStats?.cpu {
                $0.cpu = .with {
                    $0.usageUsec = cpu.usageUsec
                    $0.userUsec = cpu.userUsec
                    $0.systemUsec = cpu.systemUsec
                    $0.throttlingPeriods = cpu.nrPeriods
                    $0.throttledPeriods = cpu.nrThrottled
                    $0.throttledTimeUsec = cpu.throttledUsec
                }
            }

            if wantBlockIO, let io = cgStats?.io {
                $0.blockIo = .with {
                    $0.devices = io.entries.map { entry in
                        .with {
                            $0.major = entry.major
                            $0.minor = entry.minor
                            $0.readBytes = entry.rbytes
                            $0.writeBytes = entry.wbytes
                            $0.readOperations = entry.rios
                            $0.writeOperations = entry.wios
                        }
                    }
                }
            }

            if wantNetwork {
                $0.networks = networkStats
                if let protocolStats {
                    $0.networkProtocols = protocolStats
                }
            }

            if wantMemoryEvents, let events = memoryEvents {
                $0.memoryEvents = .with {
                    $0.low = events.low
                    $0.high = events.high
                    $0.max = events.max
                    $0.oom = events.oom
                    $0.oomKill = events.oomKill
                }
            }

            if wantFilesystem {
                $0.filesystem = filesystemStats.map { entry in
                    .with {
                        $0.mountPoint = entry.mountPoint
                        $0.blockSize = entry.stat.f_bsize
                        $0.blocks = entry.stat.f_blocks
                        $0.freeBlocks = entry.stat.f_bfree
                        $0.inodes = entry.stat.f_files
                        $0.freeInodes = entry.stat.f_ffree
                    }
                }
            }
        }
    }
}

extension ProcessService {
    func ociAlterations(id: String, ociSpec: inout CoreOCI.Spec) throws {
        guard var process = ociSpec.process else {
            throw ContainerizationError(
                .invalidArgument,
                message: "runtime spec without process field present"
            )
        }
        guard let root = ociSpec.root else {
            throw ContainerizationError(
                .invalidArgument,
                message: "runtime spec without root field present"
            )
        }
        // A `!` here would crash PID 1 and take the VM with it.
        guard var linux = ociSpec.linux else {
            throw ContainerizationError(
                .invalidArgument,
                message: "runtime spec without linux field present"
            )
        }

        if linux.cgroupsPath.isEmpty {
            linux.cgroupsPath = "/container/\(id)"
            ociSpec.linux = linux
        }

        if process.cwd.isEmpty {
            process.cwd = "/"
        }

        // NOTE: The OCI runtime specs Username field is truthfully Windows exclusive, but we use this as a way
        // to pass through the exact string representation of a username (or username:group, uid:group etc.) a client
        // may have given us.
        let username = process.user.username.isEmpty ? "\(process.user.uid):\(process.user.gid)" : process.user.username
        let parsedUser = try ContainerizationOS.User.getExecUser(
            userString: username,
            passwdPath: URL(filePath: root.path).appending(path: "etc/passwd"),
            groupPath: URL(filePath: root.path).appending(path: "etc/group")
        )
        process.user.uid = parsedUser.uid
        process.user.gid = parsedUser.gid
        process.user.additionalGids.append(contentsOf: parsedUser.sgids)
        process.user.additionalGids.append(process.user.gid)

        var seenSuppGids = Set<UInt32>()
        process.user.additionalGids = process.user.additionalGids.filter {
            seenSuppGids.insert($0).inserted
        }

        if !process.env.contains(where: { $0.hasPrefix("PATH=") }) {
            process.env.append("PATH=\(CoreOCI.Process.defaultPath)")
        }

        if !process.env.contains(where: { $0.hasPrefix("HOME=") }) {
            process.env.append("HOME=\(parsedUser.home)")
        }

        // Defensive programming a tad, but ensure we have TERM set if
        // the client requested a pty.
        if process.terminal {
            let termEnv = "TERM="
            if !process.env.contains(where: { $0.hasPrefix(termEnv) }) {
                process.env.append("TERM=xterm")
            }
        }

        ociSpec.process = process
    }
}

#endif
