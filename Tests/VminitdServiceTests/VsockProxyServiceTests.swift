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

import CoreSandboxContext
import Foundation
import GRPCCore
import GRPCInProcessTransport
import Logging
import Testing
import VminitdVsockProxy

/// Returns a socket path in a new empty directory.
private func makeSocketPath() throws -> String {
    try makeTemporaryDirectory() + "/proxy.sock"
}

/// A request to relay connections on the guest socket `path` to the host's vsock port.
private func proxyIntoRequest(id: String, path: String) -> Com_Apple_Containerization_Sandbox_V3_ProxyVsockRequest {
    .with {
        $0.id = id
        $0.vsockPort = 4000
        $0.guestPath = path
        $0.action = .into
    }
}

@Suite
struct VsockProxyServiceTests {
    @Test
    func proxyIntoTheGuestListensOnTheGuestPath() async throws {
        let path = try makeSocketPath()
        let service = VsockProxyService(log: Logger(label: "test"))

        let exists = try await withClient(services: [service]) { client in
            _ = try await client.proxyVsock(proxyIntoRequest(id: "p1", path: path))
            let exists = FileManager.default.fileExists(atPath: path)
            _ = try await client.stopVsockProxy(.with { $0.id = "p1" })
            return exists
        }
        #expect(exists)
    }

    @Test
    func stopRemovesTheGuestSocket() async throws {
        let path = try makeSocketPath()
        let service = VsockProxyService(log: Logger(label: "test"))

        try await withClient(services: [service]) { client in
            _ = try await client.proxyVsock(proxyIntoRequest(id: "p1", path: path))
            _ = try await client.stopVsockProxy(.with { $0.id = "p1" })
        }
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test
    func aSecondProxyWithTheSameIdFails() async throws {
        let service = VsockProxyService(log: Logger(label: "test"))
        let first = try makeSocketPath()
        let second = try makeSocketPath()

        let error = try await withClient(services: [service]) { client in
            _ = try await client.proxyVsock(proxyIntoRequest(id: "p1", path: first))
            let error = await #expect(throws: RPCError.self) {
                _ = try await client.proxyVsock(proxyIntoRequest(id: "p1", path: second))
            }
            _ = try await client.stopVsockProxy(.with { $0.id = "p1" })
            return error
        }
        #expect(error?.code == .internalError)
    }

    @Test
    func stoppingAnUnknownProxyFails() async throws {
        let error = try await withClient(services: [VsockProxyService(log: Logger(label: "test"))]) { client in
            await #expect(throws: RPCError.self) {
                _ = try await client.stopVsockProxy(.with { $0.id = "missing" })
            }
        }
        #expect(error?.code == .internalError)
    }
}

#endif
