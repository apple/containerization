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

import Foundation
import Testing

@testable import ContainerizationOCI

@Suite
struct LocalContentStoreTests {
    private static let digestA = String(repeating: "a", count: 64)
    private static let digestB = String(repeating: "b", count: 64)

    @Test func totalAllocatedSizeReportsZeroForEmptyStore() async throws {
        let dir = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try LocalContentStore(path: dir)
        let size = try await store.totalAllocatedSize()
        #expect(size == 0)
    }

    @Test func totalAllocatedSizeReflectsCommittedBlobs() async throws {
        let dir = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try LocalContentStore(path: dir)
        let payload = Data(repeating: 0xAB, count: 64 * 1024)

        try await store.ingest { tempDir in
            try payload.write(to: tempDir.appendingPathComponent(Self.digestA))
        }

        let size = try await store.totalAllocatedSize()
        #expect(size >= UInt64(payload.count))
    }

    @Test func totalAllocatedSizeIncludesInFlightIngest() async throws {
        let dir = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try LocalContentStore(path: dir)
        let payload = Data(repeating: 0xCD, count: 32 * 1024)

        let session = try await store.newIngestSession()
        try payload.write(to: session.ingestDir.appendingPathComponent(Self.digestB))

        let size = try await store.totalAllocatedSize()
        #expect(size >= UInt64(payload.count))

        try await store.cancelIngestSession(session.id)
    }

    @Test func completeIngestSessionRejectsSymlinkedEntry() async throws {
        let dir = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try LocalContentStore(path: dir)
        let outsideTarget = dir.appendingPathComponent("outside-\(UUID().uuidString)")
        try Data("outside contents".utf8).write(to: outsideTarget)

        let session = try await store.newIngestSession()
        let link = session.ingestDir.appendingPathComponent(Self.digestA)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outsideTarget)

        await #expect(throws: (any Error).self) {
            try await store.completeIngestSession(session.id)
        }

        let blobPath = dir.appendingPathComponent("blobs/sha256").appendingPathComponent(Self.digestA)
        #expect(!FileManager.default.fileExists(atPath: blobPath.path))
    }

    /// Two processes can ingest the same blob into one store at the same time, and each store has its own lock.
    /// A blob is named by its digest, so the second one to arrive finds the same content and has nothing to do.
    @Test func concurrentIngestOfTheSameBlobSucceeds() async throws {
        let dir = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let stores = [try LocalContentStore(path: dir), try LocalContentStore(path: dir)]
        let payload = Data(repeating: 0xEE, count: 4 * 1024)

        for round in 0..<300 {
            let digest = String(format: "%064x", round)
            try await withThrowingTaskGroup(of: Void.self) { group in
                for store in stores {
                    group.addTask {
                        try await store.ingest { tempDir in
                            try payload.write(to: tempDir.appendingPathComponent(digest))
                        }
                    }
                }
                try await group.waitForAll()
            }
        }

        let size = try await stores[0].totalAllocatedSize()
        #expect(size >= UInt64(300 * payload.count))
    }
}
