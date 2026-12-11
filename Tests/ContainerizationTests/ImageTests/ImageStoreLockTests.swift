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

import ContainerizationArchive
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import Testing

@testable import Containerization

// A lock bug shows up as a hang, so every test fails after a minute instead of stalling the run.
@Suite(.timeLimit(.minutes(1)))
final class ImageStoreLockTests {
    let dir = FileManager.default.uniqueTemporaryDirectory(create: true)

    deinit {
        try? FileManager.default.removeItem(at: self.dir)
    }

    @Test func changesWaitForTheStoreLock() async throws {
        let store = try ImageStore(path: dir)
        let layout = try ImageStoreTests.extractScratch()
        defer { try? FileManager.default.removeItem(at: layout) }
        let orphan = dir.appendingPathComponent("content/blobs/sha256/" + String(repeating: "a", count: 64))
        try Data("orphan".utf8).write(to: orphan)

        let fd = try ExternalLock.lock(store.lockPath)
        // The load has its own task, so that it reaches its commit while the other holder has the lock.
        // The cleanup runs before the create, whose image has no content for a cleanup to read.
        let cleanupAndCreate = Task {
            try await store.cleanUpOrphanedBlobs()
            try await store.create(description: Self.description("example.com/created:latest"))
        }
        let load = Task { try await store.load(from: layout) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await store.list().isEmpty, "a change went through while another holder had the lock")
        #expect(FileManager.default.fileExists(atPath: orphan.path), "a cleanup went through while another holder had the lock")
        let blobs = try FileManager.default.contentsOfDirectory(atPath: orphan.deletingLastPathComponent().path)
        #expect(blobs == [orphan.lastPathComponent], "a load moved its blobs into the store while another holder had the lock")

        ExternalLock.unlock(fd)
        _ = try await cleanupAndCreate.value
        let loaded = try await load.value
        #expect(!loaded.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(try await store.list().count == 1 + loaded.count)
    }

    @Test func aCleanupDuringALoadLeavesTheLoadedImageComplete() async throws {
        let store = try ImageStore(path: dir)
        let other = try ImageStore(path: dir)
        let layout = try ImageStoreTests.extractScratch()
        defer { try? FileManager.default.removeItem(at: layout) }

        for image in try await store.load(from: layout) {
            try await store.delete(reference: image.reference)
        }

        // Another store deletes the unreferenced blobs while the load imports, after it has taken some
        // of them from the store and before it commits.
        let cleanup = CleanupOnce(store: other)
        let loaded = try await store.load(from: layout) { events in await cleanup.run(after: events) }

        #expect(try await cleanup.deleted > 0, "the cleanup ran before the load took any blob from the store")
        for image in loaded {
            for digest in try await image.referencedDigests() {
                #expect(try await store.contentStore.get(digest: digest) != nil, "\(image.reference) lost \(digest)")
            }
        }
    }

    @Test func cancellingAWaitForTheStoreLockThrowsCancellationError() async throws {
        let store = try ImageStore(path: dir)
        let fd = try ExternalLock.lock(store.lockPath)
        defer { ExternalLock.unlock(fd) }

        let create = Task { try await store.create(description: Self.description("example.com/cancelled:latest")) }
        try await Task.sleep(for: .milliseconds(100))
        create.cancel()
        await #expect(throws: CancellationError.self) { try await create.value }
        #expect(try await store.list().isEmpty)
    }

    @Test func aCancelledTaskStillChangesTheStoreWhenTheLockIsFree() async throws {
        let store = try ImageStore(path: dir)
        try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await store.create(description: Self.description("example.com/cleanup:latest"))
        }.value
        #expect(try await store.list().map(\.reference) == ["example.com/cleanup:latest"])
    }

    @Test func cancellingAWaitBehindACallerInThisProcessLetsTheNextCallerIn() async throws {
        let store = try ImageStore(path: dir)
        let (held, signalHeld) = AsyncStream<Void>.makeStream()
        let (release, signalRelease) = AsyncStream<Void>.makeStream()
        let holder = Task {
            try await store.withLock {
                signalHeld.finish()
                for await _ in release {}
            }
        }
        for await _ in held {}

        let waiter = Task { try await store.create(description: Self.description("example.com/cancelled:latest")) }
        try await Task.sleep(for: .milliseconds(100))
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }

        signalRelease.finish()
        try await holder.value
        try await store.create(description: Self.description("example.com/next:latest"))
        #expect(try await store.list().map(\.reference) == ["example.com/next:latest"])
    }

    @Test func concurrentChangesInsideWithLockTakeTurns() async throws {
        let store = try ImageStore(path: dir)
        let other = try ImageStore(path: dir)
        try await store.withLock {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for i in 0..<100 {
                    let target = i.isMultiple(of: 2) ? store : other
                    group.addTask {
                        try await target.create(description: Self.description("example.com/turn-\(i):latest"))
                    }
                }
                try await group.waitForAll()
            }
        }
        #expect(try await store.list().count == 100)
    }

    @Test func aTaskThatOutlivesWithLockTakesTheLockItself() async throws {
        let store = try ImageStore(path: dir)
        let late = try await store.withLock {
            Task {
                try await Task.sleep(for: .milliseconds(200))
                try await store.create(description: Self.description("example.com/late:latest"))
            }
        }

        let fd = try ExternalLock.lock(store.lockPath)
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await store.list().isEmpty, "a change went through on a hold that had ended")
        ExternalLock.unlock(fd)
        try await late.value
        #expect(try await store.list().map(\.reference) == ["example.com/late:latest"])
    }

    @Test func withLockReleasesTheLockAfterAChangeInProgress() async throws {
        let store = try ImageStore(path: dir)
        let (started, signalStarted) = AsyncStream<Void>.makeStream()
        try await store.withLock {
            _ = Task {
                try await store.change {
                    signalStarted.finish()
                    try await Task.sleep(for: .milliseconds(300))
                    try await store.create(description: Self.description("example.com/in-progress:latest"))
                }
            }
            for await _ in started {}
        }
        #expect(try await store.list().map(\.reference) == ["example.com/in-progress:latest"])
    }

    @Test func aWithLockInATaskThatOutlivesItsHoldStillRunsAsOneChange() async throws {
        let store = try ImageStore(path: dir)
        let (started, signalStarted) = AsyncStream<Void>.makeStream()
        try await store.withLock {
            _ = Task {
                try await store.withLock {
                    try await store.create(description: Self.description("example.com/first:latest"))
                    signalStarted.finish()
                    try await Task.sleep(for: .milliseconds(300))
                    try await store.create(description: Self.description("example.com/second:latest"))
                }
            }
            for await _ in started {}
        }
        #expect(try await store.list().map(\.reference).sorted() == ["example.com/first:latest", "example.com/second:latest"])
    }

    @Test func aTaskThatOutlivesANestedWithLockUsesTheOuterHold() async throws {
        let store = try ImageStore(path: dir)
        try await store.withLock {
            let late = try await store.withLock {
                Task {
                    try await Task.sleep(for: .milliseconds(100))
                    try await store.create(description: Self.description("example.com/late:latest"))
                }
            }
            try await late.value
        }
        #expect(try await store.list().map(\.reference) == ["example.com/late:latest"])
    }

    @Test func withLockHoldsTheLockAcrossCallsFromAnyStoreOnThePath() async throws {
        let store = try ImageStore(path: dir)
        let other = try ImageStore(path: dir)

        try await store.withLock {
            try await store.create(description: Self.description("example.com/first:latest"))
            try await other.create(description: Self.description("example.com/second:latest"))
            try await other.delete(reference: "example.com/first:latest")
            let fd = try ExternalLock.tryLock(store.lockPath)
            #expect(fd == nil, "another holder took the lock inside withLock")
            fd.map(ExternalLock.unlock)
        }
        #expect(try await store.list().map(\.reference) == ["example.com/second:latest"])
    }

    @Test func concurrentCreatesFromTwoStoresKeepEveryReference() async throws {
        let stores = [try ImageStore(path: dir), try ImageStore(path: dir)]
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<40 {
                let store = stores[i % 2]
                group.addTask {
                    try await store.create(description: Self.description("example.com/image-\(i):latest"))
                }
            }
            try await group.waitForAll()
        }
        #expect(try await stores[0].list().count == 40)
    }

    private static func description(_ reference: String) -> Containerization.Image.Description {
        let digest = "sha256:" + String(repeating: "0", count: 64)
        return Containerization.Image.Description(reference: reference, descriptor: Descriptor(mediaType: MediaTypes.index, digest: digest, size: 1))
    }
}

/// Runs one orphan cleanup, after the first blob that a load fetches.
private actor CleanupOnce {
    let store: ImageStore
    private var result: Result<Int, any Error>?

    init(store: ImageStore) {
        self.store = store
    }

    var deleted: Int {
        get throws { try result?.get() ?? 0 }
    }

    func run(after events: [ProgressEvent]) async {
        // A load reports its totals before it fetches anything, and `addItems` after each fetch.
        let fetched = events.contains {
            if case .addItems = $0 { true } else { false }
        }
        guard fetched, result == nil else {
            return
        }
        // Marks the cleanup as started, since the actor can take another event while it runs.
        result = .success(0)
        do {
            result = .success(try await store.cleanUpOrphanedBlobs().deleted.count)
        } catch {
            result = .failure(error)
        }
    }
}
