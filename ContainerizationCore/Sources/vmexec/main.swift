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

#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

enum VMExecCommand {
    case run(RunCommand)
    case exec(ExecCommand)
}

let usage = """
    usage: vmexec run --bundle-path <dir>
           vmexec exec --parent-pid <pid> --process-path <file>
    """

/// Parses the arguments after the program name: the two command lines vminitd builds.
func parseCommand(_ arguments: [String]) throws -> VMExecCommand {
    if arguments.count == 3 && arguments[0] == "run" && arguments[1] == "--bundle-path" {
        return .run(RunCommand(bundlePath: arguments[2]))
    }
    if arguments.count == 5 && arguments[0] == "exec" && arguments[1] == "--parent-pid" && arguments[3] == "--process-path" {
        if let parentPid = Int(arguments[2]) {
            return .exec(ExecCommand(processPath: arguments[4], parentPid: parentPid))
        }
    }
    throw App.Failure(message: usage)
}

let command: VMExecCommand
do {
    command = try parseCommand(Array(CommandLine.arguments.dropFirst()))
} catch {
    App.writeError(error)
    App.writeStandardError(error)
    exit(1)
}

// run() and exec's run() write their error to the error pipe before throwing.
do {
    switch command {
    case .run(let run):
        try run.run()
    case .exec(let exec):
        try exec.run()
    }
} catch {
    App.writeStandardError(error)
    exit(1)
}

#else

#if canImport(Darwin)
import Darwin
#endif

print("vmexec runs only on Linux")
exit(1)

#endif
