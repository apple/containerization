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

import ContainerizationOCI
import Foundation
import Testing

@testable import Containerization

struct SystemPlatformTests {
    private static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    // MARK: Encoded form of the values that existed before these were structs

    @Test func knownValuesEncodeAsPlainStrings() throws {
        #expect(try Self.encode(SystemPlatform.OS.linux) == #""linux""#)
        #expect(try Self.encode(SystemPlatform.OS.darwin) == #""darwin""#)
        #expect(try Self.encode(SystemPlatform.Architecture.arm64) == #""arm64""#)
        #expect(try Self.encode(SystemPlatform.Architecture.amd64) == #""amd64""#)
    }

    @Test func platformEncodesWithTheSameKeysAndValuesAsBefore() throws {
        #expect(try Self.encode(SystemPlatform.linuxArm) == #"{"architecture":"arm64","os":"linux"}"#)
        #expect(try Self.encode(SystemPlatform.linuxAmd) == #"{"architecture":"amd64","os":"linux"}"#)
    }

    @Test func platformWrittenBeforeTheyWereStructsStillDecodes() throws {
        let data = Data(#"{"os":"linux","architecture":"arm64"}"#.utf8)
        let platform = try JSONDecoder().decode(SystemPlatform.self, from: data)
        #expect(platform.os == .linux)
        #expect(platform.architecture == .arm64)
    }

    // MARK: Values this version doesn't know

    @Test func unknownValuesDecodeAndKeepTheirRawValue() throws {
        let data = Data(#"{"os":"freebsd","architecture":"riscv64"}"#.utf8)
        let platform = try JSONDecoder().decode(SystemPlatform.self, from: data)
        #expect(platform.os.rawValue == "freebsd")
        #expect(platform.architecture.rawValue == "riscv64")
        #expect(platform.os != .linux)
        #expect(!SystemPlatform.OS.allCases.contains(platform.os))
    }

    @Test func unknownValuesSurviveARoundTripUnchanged() throws {
        let data = Data(#"{"os":"freebsd","architecture":"riscv64"}"#.utf8)
        let platform = try JSONDecoder().decode(SystemPlatform.self, from: data)
        #expect(try Self.encode(platform) == #"{"architecture":"riscv64","os":"freebsd"}"#)
    }

    @Test func unknownValueInsideAKernelSurvivesARoundTrip() throws {
        let platform = try JSONDecoder().decode(SystemPlatform.self, from: Data(#"{"os":"freebsd","architecture":"riscv64"}"#.utf8))
        let kernel = Kernel(path: URL(fileURLWithPath: "/kernel"), platform: platform)

        let decoded = try JSONDecoder().decode(Kernel.self, from: try JSONEncoder().encode(kernel))
        #expect(decoded.platform.os.rawValue == "freebsd")
        #expect(decoded.platform.architecture.rawValue == "riscv64")
    }

    // MARK: Known values

    @Test func allCasesListsTheKnownValues() {
        #expect(SystemPlatform.OS.allCases == [.linux, .darwin])
        #expect(SystemPlatform.Architecture.allCases == [.arm64, .amd64])
    }

    @Test func rawValuesMatchTheStaticMembers() {
        #expect(SystemPlatform.OS(rawValue: "linux") == .linux)
        #expect(SystemPlatform.Architecture(rawValue: "arm64") == .arm64)
        #expect(SystemPlatform.OS.linux.rawValue == "linux")
        #expect(SystemPlatform.Architecture.amd64.rawValue == "amd64")
    }

    @Test func ociPlatformUsesTheRawValues() {
        let platform = SystemPlatform.linuxArm.ociPlatform()
        #expect(platform.os == "linux")
        #expect(platform.architecture == "arm64")
    }

    @Test func staticPlatformsAreUnchanged() {
        #expect(SystemPlatform.linuxArm.os == .linux)
        #expect(SystemPlatform.linuxArm.architecture == .arm64)
        #expect(SystemPlatform.linuxAmd.architecture == .amd64)
    }

    // MARK: How they print

    /// When these were enums they printed as the name of the case, so a name that was built by interpolating one, such as a
    /// file name or an image reference, depends on that.
    @Test func printAsTheirRawValues() {
        #expect("\(SystemPlatform.OS.linux)" == "linux")
        #expect("\(SystemPlatform.OS.darwin)" == "darwin")
        #expect("\(SystemPlatform.Architecture.arm64)" == "arm64")
        #expect("\(SystemPlatform.Architecture.amd64)" == "amd64")
        #expect(String(describing: SystemPlatform.Architecture.arm64) == "arm64")
    }

    @Test func aValueThisVersionDoesNotKnowPrintsAsItsRawValue() {
        #expect("\(SystemPlatform.OS(rawValue: "freebsd"))" == "freebsd")
        #expect("\(SystemPlatform.Architecture(rawValue: "riscv64"))" == "riscv64")
    }

    @Test func platformPrintsWithItsMembersAsTheirRawValues() {
        #expect(String(describing: SystemPlatform.linuxArm) == "SystemPlatform(os: linux, architecture: arm64)")
        #expect(String(describing: SystemPlatform.linuxAmd) == "SystemPlatform(os: linux, architecture: amd64)")
    }
}
