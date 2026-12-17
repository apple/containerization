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

import Foundation
import GRPCCore
import Logging

/// Logs the current errno under `msg` and returns it as a POSIXError.
package func swiftErrno(_ msg: Logger.Message, log: Logger) -> POSIXError {
    let error = POSIXError(.init(rawValue: errno)!)
    log.error(
        msg,
        metadata: [
            "error": "\(error)"
        ])
    return error
}

/// Opens the directory `root` and returns its file descriptor.
package func openRootDirectory(_ root: String, log: Logger) throws -> Int32 {
    guard !root.isEmpty else {
        throw RPCError(code: .invalidArgument, message: "missing root filesystem")
    }
    let fd = unsafe open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd != -1 else {
        throw RPCError(code: .internalError, message: "failed to open root filesystem '\(root)': \(swiftErrno("open", log: log))")
    }
    return fd
}

#endif
