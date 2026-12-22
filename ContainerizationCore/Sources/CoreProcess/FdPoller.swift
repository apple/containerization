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

import CoreSystem
import Synchronization

/// Watches file descriptors with epoll and calls each one's handler on a dedicated thread.
public final class FdPoller: Sendable {
    private let poller: Epoll
    private struct Registration: Sendable {
        let generation: UInt32
        let handler: @Sendable (Epoll.Mask) -> Void
    }

    private let handlers = Mutex<[Int32: Registration]>([:])
    private let nextGeneration = Atomic<UInt32>(1)

    public static let `default` = FdPoller()

    private init() {
        do {
            self.poller = try Epoll()
        } catch {
            preconditionFailure("FdPoller: failed to create epoll: \(error)")
        }
        do {
            try startThread {
                while true {
                    guard let events = self.poller.wait() else {
                        return
                    }
                    if events.isEmpty {
                        return
                    }
                    for event in events {
                        let registration = self.handlers.withLock { $0[event.fd] }
                        // A queued event may belong to a closed fd whose number has been reused.
                        guard let registration, registration.generation == event.generation else {
                            continue
                        }
                        registration.handler(event.mask)
                    }
                }
            }
        } catch {
            preconditionFailure("FdPoller: failed to start the epoll thread: \(error)")
        }
    }

    /// Register a file descriptor for epoll monitoring with a handler.
    ///
    /// The handler is stored before the fd is added to epoll, ensuring no
    /// events are missed.
    public func registerFd(
        _ fd: Int32,
        mask: Epoll.Mask = [.input, .output],
        handler: @escaping @Sendable (Epoll.Mask) -> Void
    ) throws {
        let generation = self.nextGeneration.wrappingAdd(1, ordering: .relaxed).oldValue
        self.handlers.withLock { $0[fd] = Registration(generation: generation, handler: handler) }
        do {
            try self.poller.add(fd, mask: mask, generation: generation)
        } catch {
            self.handlers.withLock { _ = $0.removeValue(forKey: fd) }
            throw error
        }
    }

    /// Remove a file descriptor from epoll monitoring and discard its handler.
    public func unregisterFd(_ fd: Int32) throws {
        self.handlers.withLock { _ = $0.removeValue(forKey: fd) }
        try self.poller.delete(fd)
    }

    deinit {
        poller.shutdown()
    }
}

#endif
