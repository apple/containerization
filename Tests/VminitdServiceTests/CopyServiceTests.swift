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
import NIOPosix
import Testing
import VminitdCopy

private typealias CopyRequest = Com_Apple_Containerization_Sandbox_V3_CopyRequest

/// Serves CopyService in process, sends `request`, and returns the error the copy fails with.
private func copyError(_ request: CopyRequest) async throws -> RPCError? {
    // The pool is never started: every request here fails before any blocking I/O.
    let service = CopyService(log: Logger(label: "test"), blockingPool: NIOThreadPool(numberOfThreads: 1))
    return try await withClient(services: [service]) { client in
        await #expect(throws: RPCError.self) {
            try await client.copy(request: ClientRequest(message: request)) { response in
                for try await _ in response.messages {}
            }
        }
    }
}

@Suite
struct CopyServiceTests {
    @Test
    func copyOutWithoutARootIsInvalid() async throws {
        let error = try await copyError(
            .with {
                $0.direction = .copyOut
                $0.path = "/file"
            })
        #expect(error?.code == .invalidArgument)
    }

    @Test
    func copyOutOfAMissingPathIsNotFound() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let error = try await copyError(
            .with {
                $0.direction = .copyOut
                $0.root = root
                $0.path = "/missing"
            })
        #expect(error?.code == .notFound)
    }

    @Test
    func anUnrecognizedDirectionIsInvalid() async throws {
        let error = try await copyError(.with { $0.direction = .UNRECOGNIZED(7) })
        #expect(error?.code == .invalidArgument)
    }
}

#endif
