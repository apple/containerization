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

@testable import CoreSystem

struct CapabilityNameTests {
    @Test func parsesPrefixedName() throws {
        #expect(try CapabilityName(rawValue: "CAP_SYS_ADMIN") == .sysAdmin)
    }

    @Test func parsesLowercaseName() throws {
        #expect(try CapabilityName(rawValue: "cap_net_raw") == .netRaw)
    }

    @Test func parsesNameWithoutPrefix() throws {
        #expect(try CapabilityName(rawValue: "CHOWN") == .chown)
    }

    @Test func rejectsUnknownName() {
        #expect(throws: CapabilityParsingError.self) {
            try CapabilityName(rawValue: "CAP_NOT_A_CAPABILITY")
        }
    }

    @Test func describesAsKernelName() {
        #expect(CapabilityName.sysAdmin.description == "CAP_SYS_ADMIN")
    }

    @Test func capValueMatchesKernelNumber() {
        #expect(CapabilityName.sysAdmin.capValue == 21)
    }

    @Test func allCasesContainsChownAndSetfcap() {
        let all = CapabilityName.allCases
        #expect(all.contains(.chown))
        #expect(all.contains(.setfcap))
    }

    #if os(Linux)
    @Test func lastSupportedParsesKernelValue() throws {
        #expect(try LinuxCapabilities.lastSupported(capLastCap: "40\n") == .checkpointRestore)
    }

    @Test func lastSupportedRejectsNonNumber() {
        #expect(throws: LinuxCapabilities.Error.self) {
            try LinuxCapabilities.lastSupported(capLastCap: "x\n")
        }
    }
    #endif

    @Test func parsesCapabilitySetCaseInsensitively() throws {
        #expect(try CapabilitySet(rawValue: "Bounding") == .bounding)
    }

    @Test func rejectsUnknownCapabilitySet() {
        #expect(throws: CapabilityParsingError.self) {
            try CapabilitySet(rawValue: "everything")
        }
    }
}
