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

import ArgumentParser
import Containerization
import ContainerizationOCI
import Foundation

extension IntegrationSuite {
    /// Several processes create references in one image store at the same time. Each create loads,
    /// changes and saves the store's references, so without a lock across processes some are lost.
    func testImageStoreKeepsEveryReferenceFromConcurrentProcesses() async throws {
        let root = Self.testDir.appending(path: "image-store-processes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        guard let executable = Bundle.main.executableURL else {
            throw IntegrationError.assert(msg: "cannot find the integration binary to start writers")
        }

        let processes = 4
        let referencesPerProcess = 50
        let start = root.appending(path: ImageStoreWriter.startFileName)
        var writers: [Foundation.Process] = []
        do {
            for index in 0..<processes {
                let writer = Foundation.Process()
                writer.executableURL = executable
                writer.arguments = [ImageStoreWriter.commandName, root.path, "writer-\(index)", "\(referencesPerProcess)"]
                try writer.run()
                writers.append(writer)
            }
            // The writers wait for this file, so their creates overlap instead of following their start-up.
            guard FileManager.default.createFile(atPath: start.path, contents: nil) else {
                throw IntegrationError.assert(msg: "cannot create \(start.path)")
            }
            // Polled, so that a writer that hangs fails the test instead of wedging the suite.
            let deadline = ContinuousClock.now + .seconds(60)
            for writer in writers {
                while writer.isRunning {
                    guard ContinuousClock.now < deadline else {
                        throw IntegrationError.assert(msg: "an image store writer did not exit within 60s")
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                guard writer.terminationStatus == 0 else {
                    throw IntegrationError.assert(msg: "an image store writer exited with \(writer.terminationStatus)")
                }
            }
        } catch {
            writers.filter(\.isRunning).forEach { $0.terminate() }
            throw error
        }

        let references = try await ImageStore(path: root).list().count
        guard references == processes * referencesPerProcess else {
            throw IntegrationError.assert(msg: "the store kept \(references) of \(processes * referencesPerProcess) references")
        }
    }
}

/// Creates references in an image store, for ``IntegrationSuite/testImageStoreKeepsEveryReferenceFromConcurrentProcesses()``.
struct ImageStoreWriter: AsyncParsableCommand {
    static let commandName = "image-store-writer"
    static let configuration = CommandConfiguration(commandName: commandName, shouldDisplay: false)
    static let startFileName = "start"

    @Argument var root: String
    @Argument var name: String
    @Argument var count: Int

    func run() async throws {
        let root = URL(fileURLWithPath: self.root)
        let store = try ImageStore(path: root)
        while !FileManager.default.fileExists(atPath: root.appending(path: Self.startFileName).path) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let index = Descriptor(mediaType: MediaTypes.index, digest: "sha256:" + String(repeating: "0", count: 64), size: 1)
        for i in 0..<count {
            try await store.create(description: .init(reference: "example.com/\(name)-\(i):latest", descriptor: index))
        }
    }
}
