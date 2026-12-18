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

import Testing

@testable import ContainerizationOS

@Suite("Async signal handler tests")
struct AsyncSignalHandlerTests {
    @Test
    func cancelFinishesStreamsWithoutRecursivelyLocking() async {
        // Stream cancellation exercises the recursive callback without installing
        // a process-wide signal disposition in the shared test runner.
        let handler = AsyncSignalHandler.create(notify: [])
        let firstStream = handler.signals
        let secondStream = handler.signals

        handler.cancel()

        var firstIterator = firstStream.makeAsyncIterator()
        var secondIterator = secondStream.makeAsyncIterator()
        #expect(await firstIterator.next() == nil)
        #expect(await secondIterator.next() == nil)

        // Cancellation remains safe after all resources have been drained.
        handler.cancel()
    }

    @Test(.timeLimit(.minutes(1)))
    func streamsRequestedAfterCancellationFinish() async {
        let handler = AsyncSignalHandler.create(notify: [])
        handler.cancel()

        var iterator = handler.signals.makeAsyncIterator()
        #expect(await iterator.next() == nil)
    }
}
