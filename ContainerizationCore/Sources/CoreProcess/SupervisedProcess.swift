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

/// A child process whose exit `ProcessReaper` delivers.
///
/// Class-bound so the reaper can track a process by identity: `pid` is `nil` before
/// start and, for some implementations, `nil` again after exit.
public protocol SupervisedProcess: AnyObject, Sendable {
    /// Process ID of the running process (nil if not started)
    var pid: Int32? { get }

    /// Start the process
    /// - Returns: The process ID of the started process
    /// - Throws: If the process fails to start
    func start() async throws -> Int32

    /// Record the exit status reaped for the process.
    func setExit(_ status: Int32)
}
