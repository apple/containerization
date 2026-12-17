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
import VminitdSystem

/// Serves SystemService in process and runs `body` with a SandboxContext client.
private func withSystemClient<Result: Sendable>(
    body: (SandboxContext.Client<InProcessTransport.Client>) async throws -> Result
) async throws -> Result {
    try await withClient(services: [SystemService(log: Logger(label: "test"))], body: body)
}

private func uniqueKey() -> String {
    "VMINITD_TEST_\(UUID().uuidString.replacingOccurrences(of: "-", with: "_"))"
}

// Serialized so setenv here does not race this suite's environment reads; other suites still run in parallel.
@Suite(.serialized)
struct SystemServiceTests {
    @Test
    func setenvSetsTheProcessEnvironment() async throws {
        let key = uniqueKey()
        try await withSystemClient { client in
            _ = try await client.setenv(
                .with {
                    $0.key = key
                    $0.value = "on"
                })
        }
        #expect(ProcessInfo.processInfo.environment[key] == "on")
    }

    @Test
    func getenvReadsTheProcessEnvironment() async throws {
        let key = uniqueKey()
        unsafe setenv(key, "on", 1)
        let response = try await withSystemClient { client in
            try await client.getenv(.with { $0.key = key })
        }
        #expect(response.value == "on")
    }

    @Test
    func getenvOfAnUnsetVariableHasNoValue() async throws {
        let response = try await withSystemClient { client in
            try await client.getenv(.with { $0.key = uniqueKey() })
        }
        #expect(!response.hasValue)
    }

    @Test
    func killWithSignalZeroOfALiveProcessReturnsZero() async throws {
        let response = try await withSystemClient { client in
            try await client.kill(
                .with {
                    $0.pid = getpid()
                    $0.signal = 0
                })
        }
        #expect(response.result == 0)
    }

    @Test
    func killOfAMissingProcessReturnsMinusOne() async throws {
        let response = try await withSystemClient { client in
            try await client.kill(
                .with {
                    $0.pid = Int32.max
                    $0.signal = 0
                })
        }
        #expect(response.result == -1)
    }

    @Test
    func sysctlOfAMissingKeyFails() async throws {
        let error = try await withSystemClient { client in
            await #expect(throws: RPCError.self) {
                _ = try await client.sysctl(.with { $0.settings = ["vminitd.test.missing": "1"] })
            }
        }
        #expect(error?.code == .internalError)
    }
}

#endif
