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

import ContainerizationError
import ContainerizationOS
import Foundation
import Synchronization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Scoped `flock(2)` locks on lock files.
///
/// Each call opens the file again, and `flock(2)` locks belong to the open file, so an exclusive call
/// on a file that this process already locks exclusively waits until that lock is released, even
/// from the task that holds it.
enum LockFile {
    /// Runs `body` while holding the lock, and waits for the lock first if needed. It polls with
    /// `LOCK_NB` instead of blocking in `flock(2)`, so a long wait does not hold a thread and stays
    /// cancellable. Holders of a shared lock do not exclude each other, and an exclusive holder
    /// excludes all.
    ///
    /// Exclusive callers in this process take turns on `path` before they poll, so only one of them
    /// polls, and a release starts the next caller at once instead of after its backoff.
    nonisolated(nonsending) static func withLock<T>(at path: String, shared: Bool = false, _ body: () async throws -> T) async throws -> T {
        guard shared else {
            return try await Turns.take(path) {
                try await poll(path, LOCK_EX, body)
            }
        }
        return try await poll(path, LOCK_SH, body)
    }

    nonisolated(nonsending) private static func poll<T>(_ path: String, _ operation: Int32, _ body: () async throws -> T) async throws -> T {
        let fd = try openLockFile(path)
        defer { unlock(fd) }
        var delay: Duration = .milliseconds(10)
        while try !tryLock(fd, operation, path) {
            try await Task.sleep(for: delay)
            delay = min(delay * 2, .milliseconds(100))
        }
        return try await body()
    }

    /// Runs `body` while holding the exclusive lock, if the lock is free. Does nothing if another
    /// holder has it.
    static func withLockIfFree(at path: String, _ body: () throws -> Void) throws {
        let fd = try openLockFile(path)
        defer { unlock(fd) }
        if try tryLock(fd, LOCK_EX, path) {
            try body()
        }
    }

    /// Returns `false` if another holder has a conflicting lock.
    private static func tryLock(_ fd: Int32, _ operation: Int32, _ path: String) throws -> Bool {
        guard flock(fd, operation | LOCK_NB) == 0 else {
            let code = errno
            guard code == EWOULDBLOCK else {
                throw ContainerizationError.posix("lock \(path)", code)
            }
            return false
        }
        return true
    }

    private static func unlock(_ fd: Int32) {
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    private static func openLockFile(_ path: String) throws -> Int32 {
        // `flock(2)` needs no write access, so every user who can read the store can lock it.
        let fd = open(path, O_RDONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o666)
        guard fd >= 0 else {
            let code = errno
            throw ContainerizationError.posix("open \(path)", code)
        }
        return fd
    }
}

/// Turns per key for callers in this process, in the order they ask.
enum Turns {
    /// Runs `body` when it is the caller's turn on `key`. Waiting is cancellable.
    nonisolated(nonsending) static func take<T>(_ key: String, _ body: () async throws -> T) async throws -> T {
        try await enter(key, cancellable: true)
        defer { leave(key) }
        return try await body()
    }

    /// Returns when every caller that has or waits for a turn on `key` is done. Cancelling the
    /// task does not end the wait.
    static func waitForIdle(_ key: String) async {
        try? await enter(key, cancellable: false)
        leave(key)
    }

    /// A key has an entry while a caller has its turn; the entry holds the callers that wait.
    private static let waiting = Mutex<[String: [(id: UInt64, turn: CheckedContinuation<Void, any Error>)]]>([:])
    private static let nextID = Atomic<UInt64>(0)

    private static func enter(_ key: String, cancellable: Bool) async throws {
        let id = nextID.add(1, ordering: .relaxed).newValue
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (turn: CheckedContinuation<Void, any Error>) in
                waiting.withLock { waiting in
                    // A cancelled caller still gets a free turn, so a cleanup in a cancelled task
                    // runs. A cancel sets the flag before its handler takes this lock, so a waiter is
                    // either rejected here or removed by the handler.
                    if waiting[key] == nil {
                        waiting[key] = []
                        turn.resume()
                    } else if cancellable && Task.isCancelled {
                        turn.resume(throwing: CancellationError())
                    } else {
                        waiting[key]?.append((id, turn))
                    }
                }
            }
        } onCancel: {
            guard cancellable else {
                return
            }
            waiting.withLock { waiting in
                if let index = waiting[key]?.firstIndex(where: { $0.id == id }) {
                    waiting[key]?.remove(at: index).turn.resume(throwing: CancellationError())
                }
            }
        }
    }

    private static func leave(_ key: String) {
        waiting.withLock { waiting in
            if let next = waiting[key]?.first {
                waiting[key]?.removeFirst()
                next.turn.resume()
            } else {
                waiting[key] = nil
            }
        }
    }
}
