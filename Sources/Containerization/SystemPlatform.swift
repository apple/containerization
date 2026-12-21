//===----------------------------------------------------------------------===//
// Copyright © 2025-2026 Apple Inc. and the Containerization project authors.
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

/// `SystemPlatform` describes an operating system and architecture pair.
/// This is primarily used to choose what kind of OCI image to pull from a
/// registry.
public struct SystemPlatform: Sendable, Codable {
    /// An operating system.
    ///
    /// This is a struct and not an enum, so that a value that this version doesn't know, such as an
    /// operating system that a newer version added, decodes and keeps its raw value instead of failing. It
    /// encodes as the same string that an enum with the same raw values did.
    ///
    /// A `switch` over an `OS` needs a `default` case. Code that takes a value from user input checks it
    /// against ``allCases``, because any string makes a valid `OS`.
    public struct OS: RawRepresentable, Hashable, Sendable, Codable, CaseIterable, CustomStringConvertible {
        public let rawValue: String

        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        /// The raw value, such as `linux`, which is how this printed when it was an enum.
        public var description: String { rawValue }

        public static let linux = OS(rawValue: "linux")
        public static let darwin = OS(rawValue: "darwin")

        /// The operating systems that this version knows.
        public static let allCases: [OS] = [.linux, .darwin]
    }
    public let os: OS

    /// A CPU architecture.
    ///
    /// This is a struct and not an enum, for the same reason as ``OS``. It encodes as the same string that
    /// an enum with the same raw values did.
    public struct Architecture: RawRepresentable, Hashable, Sendable, Codable, CaseIterable, CustomStringConvertible {
        public let rawValue: String

        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        /// The raw value, such as `arm64`, which is how this printed when it was an enum.
        public var description: String { rawValue }

        public static let arm64 = Architecture(rawValue: "arm64")
        public static let amd64 = Architecture(rawValue: "amd64")

        /// The architectures that this version knows.
        public static let allCases: [Architecture] = [.arm64, .amd64]
    }
    public let architecture: Architecture

    public func ociPlatform() -> ContainerizationOCI.Platform {
        ContainerizationOCI.Platform(arch: architecture.rawValue, os: os.rawValue)
    }

    public static var linuxArm: SystemPlatform { .init(os: .linux, architecture: .arm64) }
    public static var linuxAmd: SystemPlatform { .init(os: .linux, architecture: .amd64) }

    /// The Linux platform matching the host architecture. Guests run the host
    /// architecture; there is no cross-architecture emulation.
    public static var linuxHost: SystemPlatform {
        #if arch(arm64)
        return .linuxArm
        #elseif arch(x86_64)
        return .linuxAmd
        #else
        #error("unsupported host architecture (expected arm64 or x86_64)")
        #endif
    }
}
