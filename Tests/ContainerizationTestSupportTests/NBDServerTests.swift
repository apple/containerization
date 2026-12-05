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

#if os(macOS)
import ContainerizationTestSupport
import Foundation
import Testing

struct NBDServerTests {
    private static let diskSize = 1024 * 1024

    private func makeDisk() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(component: "nbd-\(UUID().uuidString).img")
        try Data(count: Self.diskSize).write(to: url)
        return url
    }

    @Test
    func unixSocketURL() throws {
        let disk = try makeDisk()
        defer { try? FileManager.default.removeItem(at: disk) }
        let socketPath = "/tmp/nbd-\(UUID().uuidString.prefix(8)).sock"

        let server = try NBDServer(filePath: disk.path, socketPath: socketPath)
        defer { server.stop() }

        #expect(server.url == "nbd+unix:///?socket=\(socketPath)")
        #expect(FileManager.default.fileExists(atPath: socketPath))
    }

    @Test
    func tcpURLUsesBoundPort() throws {
        let disk = try makeDisk()
        defer { try? FileManager.default.removeItem(at: disk) }

        let server = try NBDServer(filePath: disk.path, port: 0)
        defer { server.stop() }

        let prefix = "nbd://127.0.0.1:"
        #expect(server.url.hasPrefix(prefix))
        let port = Int(server.url.dropFirst(prefix.count)) ?? 0
        #expect(port > 0)
    }
}
#endif
