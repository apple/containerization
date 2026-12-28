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

import CoreSystem
import Testing

#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// onSignal callbacks last for the life of the process, so each test uses a signal no other test catches.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct OnSignalTests {
    @Test func theCallbackRunsForACaughtSignal() async throws {
        let (calls, continuation) = AsyncStream.makeStream(of: Void.self)
        try onSignal(SIGWINCH) {
            continuation.yield()
        }
        var iterator = calls.makeAsyncIterator()

        #expect(kill(getpid(), SIGWINCH) == 0)

        #expect(await iterator.next() != nil)
    }

    @Test func cancellingAHandlerKeepsTheCallbackCatching() async throws {
        let (calls, continuation) = AsyncStream.makeStream(of: Void.self)
        try onSignal(SIGURG) {
            continuation.yield()
        }
        var iterator = calls.makeAsyncIterator()
        let handler = AsyncSignalHandler.create(notify: [SIGURG])

        handler.cancel()
        #expect(kill(getpid(), SIGURG) == 0)

        #expect(await iterator.next() != nil)
    }

    @Test func aSignalThatCannotBeCaughtThrows() {
        #expect(throws: (any Error).self) {
            try onSignal(SIGKILL) {}
        }
    }
}
