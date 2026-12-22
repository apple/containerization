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

@testable import ContainerizationError

struct ErrorCodeTests {
    private static let knownCodes: [(String, ContainerizationError.Code)] = [
        ("unknown", .unknown),
        ("invalidArgument", .invalidArgument),
        ("internalError", .internalError),
        ("exists", .exists),
        ("notFound", .notFound),
        ("cancelled", .cancelled),
        ("invalidState", .invalidState),
        ("empty", .empty),
        ("timeout", .timeout),
        ("unsupported", .unsupported),
        ("interrupted", .interrupted),
        ("notExecutable", .notExecutable),
    ]

    /// The names are what goes over the wire and into storage, so they can't change.
    @Test(arguments: knownCodes)
    func knownCodeKeepsItsName(name: String, code: ContainerizationError.Code) {
        #expect(code.description == name)
        #expect(ContainerizationError(name, message: "m").code == code)
    }

    @Test func everyKnownCodeIsListed() {
        #expect(Self.knownCodes.count == 12)
    }

    @Test func codeThatThisVersionDoesNotKnowIsUnknown() {
        let error = ContainerizationError("aCodeFromTheFuture", message: "boom")
        #expect(error.code == .unknown)
        #expect(error.message == "boom")
    }

    @Test func emptyCodeIsUnknown() {
        #expect(ContainerizationError("", message: "m").code == .unknown)
    }

    @Test func codeNamesAreCaseSensitive() {
        #expect(ContainerizationError("NotFound", message: "m").code == .unknown)
    }
}
