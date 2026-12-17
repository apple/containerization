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
import VminitdFilesystem

/// A lookup where every container exists and has no init process.
private struct NoPIDLookup: ContainerPIDLookup {
    func pid(ofContainer id: String) async throws -> Int32? {
        nil
    }
}

/// Serves FilesystemService in process and runs `body` with a SandboxContext client.
private func withFilesystemClient<Result: Sendable>(
    body: (SandboxContext.Client<InProcessTransport.Client>) async throws -> Result
) async throws -> Result {
    try await withClient(services: [FilesystemService(log: Logger(label: "test"), containers: NoPIDLookup())], body: body)
}

@Suite
struct FilesystemServiceTests {
    @Test
    func mkdirCreatesMissingParents() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }

        try await withFilesystemClient { client in
            _ = try await client.mkdir(
                .with {
                    $0.path = root + "/a/b"
                    $0.all = true
                })
        }

        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: root + "/a/b", isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
    }

    @Test
    func writeFileWritesTheData() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }

        try await withFilesystemClient { client in
            _ = try await client.writeFile(
                .with {
                    $0.path = root + "/dir/file"
                    $0.data = Data("hello".utf8)
                    $0.flags = .with {
                        $0.createParentDirs = true
                        $0.createIfMissing = true
                    }
                })
        }

        #expect(try String(contentsOfFile: root + "/dir/file", encoding: .utf8) == "hello")
    }

    @Test
    func statReportsTheSizeOfAFile() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try Data("hello".utf8).write(to: URL(fileURLWithPath: root + "/file"))

        let response = try await withFilesystemClient { client in
            try await client.stat(
                .with {
                    $0.root = root
                    $0.path = "/file"
                })
        }

        #expect(response.stat.size == 5)
    }

    @Test
    func statOfAMissingPathIsNotFound() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let error = try await withFilesystemClient { client in
            await #expect(throws: RPCError.self) {
                _ = try await client.stat(
                    .with {
                        $0.root = root
                        $0.path = "/missing"
                    })
            }
        }
        #expect(error?.code == .notFound)
    }

    @Test
    func umountOfAPathThatIsNotMountedIsInvalid() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let error = try await withFilesystemClient { client in
            await #expect(throws: RPCError.self) {
                _ = try await client.umount(.with { $0.path = root })
            }
        }
        #expect(error?.code == .invalidArgument)
    }

    @Test
    func filesystemOperationOnAContainerWithoutAPidFails() async throws {
        _ = try await withFilesystemClient { client in
            await #expect(throws: RPCError.self) {
                _ = try await client.filesystemOperation(
                    .with {
                        $0.containerID = "c1"
                        $0.path = "/"
                        $0.freeze = .init()
                    })
            }
        }
    }
}

#endif
