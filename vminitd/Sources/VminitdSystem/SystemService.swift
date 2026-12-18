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

import ContainerizationOS
import CoreSandboxContext
import Foundation
import GRPCCore
import Logging
import VminitdServer

private let _setenv = unsafe Foundation.setenv

#if canImport(Musl)
import Musl
private let _kill = Musl.kill
private let _sync = Musl.sync
#elseif canImport(Glibc)
import Glibc
private let _kill = Glibc.kill
private let _sync = Glibc.sync
#endif

/// Serves the SandboxContext methods for guest-wide settings:
/// SetTime, SetupEmulator, Sysctl, Setenv, Getenv, Sync and Kill.
public struct SystemService: RegistrableRPCService {
    let log: Logger

    public init(log: Logger) {
        self.log = log
    }

    public func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        typealias Method = Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method
        router.registerUnary(Method.SetTime.self) { try await self.setTime(request: $0, context: $1) }
        router.registerUnary(Method.SetupEmulator.self) { try await self.setupEmulator(request: $0, context: $1) }
        router.registerUnary(Method.Sysctl.self) { try await self.sysctl(request: $0, context: $1) }
        router.registerUnary(Method.Setenv.self) { try await self.setenv(request: $0, context: $1) }
        router.registerUnary(Method.Getenv.self) { try await self.getenv(request: $0, context: $1) }
        router.registerUnary(Method.Sync.self) { try await self.sync(request: $0, context: $1) }
        router.registerUnary(Method.Kill.self) { try await self.kill(request: $0, context: $1) }
    }

    func setTime(
        request: Com_Apple_Containerization_Sandbox_V3_SetTimeRequest,
        context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_SetTimeResponse {
        log.trace(
            "setTime",
            metadata: [
                "sec": "\(request.sec)",
                "usec": "\(request.usec)",
            ])

        var tv = timeval(tv_sec: time_t(request.sec), tv_usec: suseconds_t(request.usec))
        guard unsafe settimeofday(&tv, nil) == 0 else {
            let error = swiftErrno("settimeofday", log: log)
            log.error(
                "setTime",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(code: .internalError, message: "failed to settimeofday", cause: error)
        }

        return .init()
    }

    func setupEmulator(
        request: Com_Apple_Containerization_Sandbox_V3_SetupEmulatorRequest,
        context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_SetupEmulatorResponse {
        log.debug(
            "setupEmulator",
            metadata: [
                "request": "\(request)"
            ])

        if !Binfmt.mounted() {
            throw RPCError(
                code: .internalError,
                message: "\(Binfmt.path) is not mounted"
            )
        }

        do {
            let bfmt = Binfmt.Entry(
                name: request.name,
                type: request.type,
                offset: request.offset,
                magic: request.magic,
                mask: request.mask,
                flags: request.flags
            )
            try bfmt.register(binaryPath: request.binaryPath)
        } catch {
            log.error(
                "setupEmulator",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(
                code: .internalError,
                message: "setupEmulator: failed to register binfmt_misc entry",
                cause: error
            )
        }

        return .init()
    }

    func sysctl(
        request: Com_Apple_Containerization_Sandbox_V3_SysctlRequest,
        context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_SysctlResponse {
        log.debug(
            "sysctl",
            metadata: [
                "settings": "\(request.settings)"
            ])

        do {
            let sysctlPath = URL(fileURLWithPath: "/proc/sys/")
            for (k, v) in request.settings {
                guard let data = v.data(using: .ascii) else {
                    throw RPCError(code: .internalError, message: "failed to convert \(v) to data buffer for sysctl write")
                }

                let setting =
                    sysctlPath
                    .appendingPathComponent(k.replacingOccurrences(of: ".", with: "/"))
                let fh = try FileHandle(forWritingTo: setting)
                defer { try? fh.close() }

                try fh.write(contentsOf: data)
            }
        } catch {
            log.error(
                "sysctl",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(
                code: .internalError,
                message: "sysctl: failed to set sysctl",
                cause: error
            )
        }

        return .init()
    }

    func setenv(request: Com_Apple_Containerization_Sandbox_V3_SetenvRequest, context: GRPCCore.ServerContext)
        async throws -> Com_Apple_Containerization_Sandbox_V3_SetenvResponse
    {
        log.debug(
            "setenv",
            metadata: [
                "key": "\(request.key)",
                "value": "\(request.value)",
            ])

        guard unsafe _setenv(request.key, request.value, 1) == 0 else {
            let error = swiftErrno("setenv", log: log)

            log.error(
                "setEnv",
                metadata: [
                    "error": "\(error)"
                ])

            throw RPCError(code: .invalidArgument, message: "setenv", cause: error)
        }
        return .init()
    }

    func getenv(request: Com_Apple_Containerization_Sandbox_V3_GetenvRequest, context: GRPCCore.ServerContext)
        async throws -> Com_Apple_Containerization_Sandbox_V3_GetenvResponse
    {
        log.debug(
            "getenv",
            metadata: [
                "key": "\(request.key)"
            ])

        let env = ProcessInfo.processInfo.environment[request.key]
        return .with {
            if let env {
                $0.value = env
            }
        }
    }

    func sync(
        request: Com_Apple_Containerization_Sandbox_V3_SyncRequest,
        context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_SyncResponse {
        log.debug("sync")

        _sync()
        return .init()
    }

    func kill(
        request: Com_Apple_Containerization_Sandbox_V3_KillRequest,
        context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_KillResponse {
        log.debug(
            "kill",
            metadata: [
                "pid": "\(request.pid)",
                "signal": "\(request.signal)",
            ])

        let r = _kill(request.pid, request.signal)
        return .with {
            $0.result = r
        }
    }
}

#endif
