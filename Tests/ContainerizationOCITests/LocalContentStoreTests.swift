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

    @Test func copyFailsOverToAbsentWhenAnotherStoreDeletesTheContent() async throws {
        let dir = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let copier = try LocalContentStore(path: dir)
        let deleter = try LocalContentStore(path: dir)
        let payload = Data((0..<256 * 1024).map { UInt8($0 % 251) })
        let blob = dir.appending(path: "blobs/sha256/\(Self.digestA)")
        let staging = dir.appending(path: "staging")

        // Another store, as another process would, deletes and adds the content again while it is copied.
        let deadline = ContinuousClock.now + .milliseconds(500)
        let churn = Task {
            while ContinuousClock.now < deadline {
                try payload.write(to: staging)
                _ = rename(staging.path, blob.path)
                try await deleter.delete(digests: [Self.digestA])
            }
        }
        var copies = 0
        while ContinuousClock.now < deadline {
            let destination = dir.appending(path: "copy-\(UUID().uuidString)")
            if try await copier.copy(digest: Self.digestA, to: destination) {
                #expect(try Data(contentsOf: destination) == payload)
                copies += 1
            }
            try? FileManager.default.removeItem(at: destination)
        }
        try await churn.value
        #expect(copies > 0)
    }

    @Test func copyRejectsAnExistingDestination() async throws {
        let dir = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LocalContentStore(path: dir)
        try await store.ingest { tempDir in
            try Data("content".utf8).write(to: tempDir.appendingPathComponent(Self.digestA))
        }
        let destination = dir.appending(path: "existing")
        try Data("existing".utf8).write(to: destination)

        await #expect(throws: (any Error).self) {
            try await store.copy(digest: Self.digestA, to: destination)
        }
        #expect(try Data(contentsOf: destination) == Data("existing".utf8))
        #expect(try await !store.copy(digest: Self.digestB, to: dir.appending(path: "absent")))
    }
}
