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

struct ExitCodeTests {
    @Test func anExitedProcessReturnsItsExitStatus() {
        #expect(exitCode(waitStatus: 3 << 8) == 3)
    }

    @Test func aSignaledProcessReturns128PlusTheSignal() {
        #expect(exitCode(waitStatus: 9) == 137)
    }

    @Test func aStoppedProcessReturnsTheRawStatus() {
        let stopped: Int32 = (19 << 8) | 0x7F
        #expect(exitCode(waitStatus: stopped) == stopped)
    }
}
