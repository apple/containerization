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

private let signalOffset: Int32 = 128

private let shift: Int32 = 8
private let mask: Int32 = 0x7F
private let stopped: Int32 = 0x7F
private let exited: Int32 = 0x00

/// Converts a wait(2) status to an exit code: the exit status of a process that exited,
/// 128 plus the signal number of a process killed by a signal, and the raw status otherwise.
public func exitCode(waitStatus ws: Int32) -> Int32 {
    if ws & mask != stopped && ws & mask != exited {
        // We use the offset as that is how existing container
        // runtimes minic bash for the status when signaled.
        return Int32(signalOffset + ws & mask)
    }
    if ws & mask == exited {
        #if os(Linux)
        return ws >> shift & 0xFF
        #else
        return ws >> shift
        #endif
    }
    return ws
}
