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
import CoreSandboxContext
import Foundation
import GRPCCore
import Logging
import Synchronization
import VminitdServer

/// Serves the SandboxContext methods that relay vsock ports to guest Unix sockets:
/// ProxyVsock and StopVsockProxy. It owns the running proxies.
public final class VsockProxyService: RegistrableRPCService, Sendable {
    let log: Logger
    private let proxies = Mutex<[String: VsockProxy]>([:])

    public init(log: Logger) {
        self.log = log
    }

    public func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        typealias Method = Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method
        router.registerUnary(Method.ProxyVsock.self) { try await self.proxyVsock(request: $0, context: $1) }
        router.registerUnary(Method.StopVsockProxy.self) { try await self.stopVsockProxy(request: $0, context: $1) }
    }

    func proxyVsock(
        request: Com_Apple_Containerization_Sandbox_V3_ProxyVsockRequest,
        context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_ProxyVsockResponse {
        log.debug(
            "proxyVsock",
            metadata: [
                "id": "\(request.id)",
                "port": "\(request.vsockPort)",
                "guestPath": "\(request.guestPath)",
                "action": "\(request.action)",
            ])

        let proxy = VsockProxy(
            id: request.id,
            action: request.action == .into ? .dial : .listen,
            port: request.vsockPort,
            path: URL(fileURLWithPath: request.guestPath),
            udsPerms: request.guestSocketPermissions,
            log: log
        )

        do {
            try await proxy.start()
            try add(proxy: proxy)
        } catch {
            try? await proxy.close()
            log.error(
                "proxyVsock",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(
                code: .internalError,
                message: "proxyVsock: failed to setup vsock proxy",
                cause: error
            )
        }

        log.info(
            "proxyVsock started",
            metadata: [
                "id": "\(request.id)",
                "port": "\(request.vsockPort)",
                "guestPath": "\(request.guestPath)",
            ])

        return .init()
    }

    func stopVsockProxy(
        request: Com_Apple_Containerization_Sandbox_V3_StopVsockProxyRequest,
        context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_StopVsockProxyResponse {
        log.debug(
            "stopVsockProxy",
            metadata: [
                "id": "\(request.id)"
            ])

        do {
            let proxy = try remove(proxy: request.id)
            try await proxy.close()
        } catch {
            log.error(
                "stopVsockProxy",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(
                code: .internalError,
                message: "stopVsockProxy: failed to stop vsock proxy",
                cause: error
            )
        }

        log.info(
            "stopVsockProxy completed",
            metadata: [
                "id": "\(request.id)"
            ])

        return .init()
    }

    private func add(proxy: VsockProxy) throws {
        try proxies.withLock { proxies in
            guard proxies[proxy.id] == nil else {
                throw ContainerizationError(
                    .exists,
                    message: "proxy \(proxy.id) already exists"
                )
            }
            proxies[proxy.id] = proxy
        }
    }

    private func remove(proxy id: String) throws -> VsockProxy {
        try proxies.withLock { proxies in
            guard let proxy = proxies.removeValue(forKey: id) else {
                throw ContainerizationError(
                    .notFound,
                    message: "proxy \(id) does not exist"
                )
            }
            return proxy
        }
    }
}

#endif
