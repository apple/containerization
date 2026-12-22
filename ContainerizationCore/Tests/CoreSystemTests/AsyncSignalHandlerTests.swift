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

@Suite(.serialized, .timeLimit(.minutes(1)))
struct AsyncSignalHandlerTests {
    @Test func deliversACaughtSignal() async {
        let handler = AsyncSignalHandler.create(notify: [SIGUSR1])
        var signals = handler.signals.makeAsyncIterator()

        #expect(kill(getpid(), SIGUSR1) == 0)

        #expect(await signals.next() == SIGUSR1)
        handler.cancel()
    }

    @Test func cancelFinishesTheStream() async {
        let handler = AsyncSignalHandler.create(notify: [SIGUSR1])
        var signals = handler.signals.makeAsyncIterator()

        handler.cancel()

        #expect(await signals.next() == nil)
    }

    @Test func streamsRequestedAfterCancellationAreFinished() async {
        let handler = AsyncSignalHandler.create(notify: [])
        handler.cancel()

        var signals = handler.signals.makeAsyncIterator()
        #expect(await signals.next() == nil)
        handler.cancel()
    }

    @Test func everyHandlerForASignalReceivesIt() async {
        let first = AsyncSignalHandler.create(notify: [SIGUSR2])
        let second = AsyncSignalHandler.create(notify: [SIGUSR2])
        var firstSignals = first.signals.makeAsyncIterator()
        var secondSignals = second.signals.makeAsyncIterator()

        #expect(kill(getpid(), SIGUSR2) == 0)

        #expect(await firstSignals.next() == SIGUSR2)
        #expect(await secondSignals.next() == SIGUSR2)
        first.cancel()
        second.cancel()
    }

    @Test func cancellingOneHandlerKeepsTheOtherCatching() async {
        let cancelled = AsyncSignalHandler.create(notify: [SIGUSR1])
        let kept = AsyncSignalHandler.create(notify: [SIGUSR1])
        var cancelledSignals = cancelled.signals.makeAsyncIterator()
        var keptSignals = kept.signals.makeAsyncIterator()

        cancelled.cancel()
        #expect(kill(getpid(), SIGUSR1) == 0)

        #expect(await cancelledSignals.next() == nil)
        #expect(await keptSignals.next() == SIGUSR1)
        kept.cancel()
    }

    // SIGUSR2's default action terminates the process, so the test only finishes if it is ignored.
    @Test func aSignalIsIgnoredAfterItsLastHandlerIsCancelled() async {
        let handler = AsyncSignalHandler.create(notify: [SIGUSR2])
        var signals = handler.signals.makeAsyncIterator()

        handler.cancel()
        #expect(kill(getpid(), SIGUSR2) == 0)

        #expect(await signals.next() == nil)
    }
}
