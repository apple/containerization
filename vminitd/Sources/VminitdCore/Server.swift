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

import CoreProcess
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import Logging
import NIOCore
import NIOPosix
import VminitdCopy
import VminitdFilesystem
import VminitdNetwork
import VminitdProcess
import VminitdServer
import VminitdSystem
import VminitdVsockProxy

extension ContainerState: ContainerPIDLookup {}

/// vminitd's guest agent: builds the services that serve SandboxContext and serves them on vsock.
public final class Initd: Sendable {
    public typealias State = ContainerState

    public let log: Logger
    public let state: State
    let group: MultiThreadedEventLoopGroup
    let blockingPool: NIOThreadPool
    let vsockProxyService: VsockProxyService

    public init(log: Logger, group: MultiThreadedEventLoopGroup, blockingPool: NIOThreadPool) {
        self.log = log
        self.group = group
        self.blockingPool = blockingPool
        self.state = State()
        self.vsockProxyService = VsockProxyService(log: log)
    }

    /// The services that together serve every SandboxContext method.
    public var services: [any RegistrableRPCService] {
        [
            SystemService(log: log),
            NetworkService(log: log),
            vsockProxyService,
            FilesystemService(log: log, containers: state),
            CopyService(log: log, blockingPool: blockingPool),
            ProcessService(log: log, state: state),
        ]
    }

    /// Serves `services` and `additionalServices` on the vsock `port`.
    /// Throws `DuplicateMethodError` if an additional service registers a method that `services` already serves.
    public func serve(port: Int, additionalServices: [any RegistrableRPCService] = []) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            log.debug("starting process reaper")

            ProcessReaper.default.setLog(self.log)
            try ProcessReaper.default.ready { pid, status in
                ReaperCommandRunner.shared.notifyExit(pid: pid, status: status)
            }

            log.info(
                "booting gRPC server on vsock",
                metadata: [
                    "port": "\(port)"
                ])

            let transport: HTTP2ServerTransport.Posix = .http2NIOPosix(
                address: .vsock(contextID: .any, port: .init(port)),
                transportSecurity: .plaintext,
                eventLoopGroup: self.group
            )
            let router: RPCRouter<HTTP2ServerTransport.Posix> = try makeRouter(services: services + additionalServices)
            let server = GRPCServer(transport: transport, router: router)

            log.info(
                "gRPC API serving on vsock",
                metadata: [
                    "port": "\(port)"
                ])

            group.addTask { try await server.serve() }

            try await group.next()
            log.info("closing gRPC server")
            group.cancelAll()
        }
    }
}

#endif
