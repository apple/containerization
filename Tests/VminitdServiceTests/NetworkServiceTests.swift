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
import VminitdNetwork

/// Serves NetworkService in process and runs `body` with a SandboxContext client.
private func withNetworkClient<Result: Sendable>(
    body: (SandboxContext.Client<InProcessTransport.Client>) async throws -> Result
) async throws -> Result {
    try await withClient(services: [NetworkService(log: Logger(label: "test"))], body: body)
}

@Suite
struct NetworkServiceTests {
    @Test
    func configureDnsWritesResolvConf() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }

        try await withNetworkClient { client in
            _ = try await client.configureDns(
                .with {
                    $0.location = root
                    $0.nameservers = ["10.0.0.1"]
                    $0.domain = "example.com"
                    $0.searchDomains = ["a.example.com"]
                    $0.options = ["ndots:2"]
                })
        }

        let text = try String(contentsOfFile: root + "/etc/resolv.conf", encoding: .utf8)
        #expect(text == "nameserver 10.0.0.1\ndomain example.com\nsearch a.example.com\noptions ndots:2\n")
    }

    @Test
    func configureHostsWritesTheHostsFile() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }

        try await withNetworkClient { client in
            _ = try await client.configureHosts(
                .with {
                    $0.location = root
                    $0.comment = "managed"
                    $0.entries = [
                        .with {
                            $0.ipAddress = "127.0.0.1"
                            $0.hostnames = ["localhost"]
                        }
                    ]
                })
        }

        let text = try String(contentsOfFile: root + "/etc/hosts", encoding: .utf8)
        #expect(text == "# managed\n127.0.0.1 localhost\n")
    }

    @Test
    func ipRouteAddLinkWithoutADestinationIsInvalid() async throws {
        let error = try await withNetworkClient { client in
            await #expect(throws: RPCError.self) {
                _ = try await client.ipRouteAddLink(.with { $0.interface = "eth0" })
            }
        }
        #expect(error?.code == .invalidArgument)
    }

    @Test
    func ipLinkSetOfAMissingInterfaceFails() async throws {
        let error = try await withNetworkClient { client in
            await #expect(throws: RPCError.self) {
                _ = try await client.ipLinkSet(.with { $0.interface = "czmissing0" })
            }
        }
        #expect(error?.code == .internalError)
    }
}

#endif
