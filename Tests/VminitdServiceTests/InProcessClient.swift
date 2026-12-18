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

import CoreSandboxContext
import Foundation
import GRPCCore
import GRPCInProcessTransport
import VminitdServer

typealias SandboxContext = Com_Apple_Containerization_Sandbox_V3_SandboxContext

/// Serves `services` in process and runs `body` with a SandboxContext client.
func withClient<Result: Sendable>(
    services: [any RegistrableRPCService],
    body: (SandboxContext.Client<InProcessTransport.Client>) async throws -> Result
) async throws -> Result {
    let transport = InProcessTransport()
    let router: RPCRouter<InProcessTransport.Server> = try makeRouter(services: services)
    let server = GRPCServer(transport: transport.server, router: router)
    return try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await server.serve() }
        let result = try await withGRPCClient(transport: transport.client) { grpc in
            try await body(SandboxContext.Client(wrapping: grpc))
        }
        server.beginGracefulShutdown()
        try await group.waitForAll()
        return result
    }
}

/// Creates an empty directory and returns its path.
func makeTemporaryDirectory() throws -> String {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
}
