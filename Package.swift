// swift-tools-version: 6.2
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

// The swift-tools-version declares the minimum version of Swift required to build this package.

import CompilerPluginSupport
import Foundation
import PackageDescription

let package = Package(
    name: "containerization",
    platforms: [.macOS("15.0")],
    products: [
        .library(name: "Containerization", targets: ["Containerization", "ContainerizationError"]),
        .library(name: "ContainerizationEXT4", targets: ["ContainerizationEXT4"]),
        .library(name: "ContainerizationOCI", targets: ["ContainerizationOCI"]),
        .library(name: "ContainerizationNetlink", targets: ["ContainerizationNetlink"]),
        .library(name: "ContainerizationIO", targets: ["ContainerizationIO"]),
        .library(name: "ContainerizationOS", targets: ["ContainerizationOS"]),
        .library(name: "ContainerizationExtras", targets: ["ContainerizationExtras"]),
        .library(name: "ContainerizationArchive", targets: ["ContainerizationArchive"]),
        .library(
            name: "VminitdCore",
            targets: [
                "VminitdCore",
                "VminitdServer",
                "VminitdSystem",
                "VminitdNetwork",
                "VminitdIO",
                "VminitdVsockProxy",
                "VminitdFilesystem",
                "VminitdCopy",
                "VminitdProcess",
                "CoreCgroup",
                "CoreError",
                "CoreOCI",
                "CoreShim",
            ]
        ),
        .library(name: "CloudHypervisor", targets: ["CloudHypervisor"]),
        .library(name: "ContainerizationTestSupport", targets: ["ContainerizationTestSupport"]),
        .executable(name: "cctl", targets: ["cctl"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-log.git", from: "1.10.1"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.7.0"),
        .package(url: "https://github.com/apple/swift-collections.git", from: "1.2.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0"),
        .package(url: "https://github.com/grpc/grpc-swift-2.git", from: "2.3.0"),
        .package(url: "https://github.com/grpc/grpc-swift-nio-transport.git", from: "2.9.0"),
        .package(url: "https://github.com/grpc/grpc-swift-protobuf.git", from: "2.2.0"),
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.36.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.36.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.0.0"),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.20.1"),
        .package(url: "https://github.com/apple/swift-system.git", from: "1.6.4"),
        .package(url: "https://github.com/swiftlang/swift-docc-plugin", from: "1.1.0"),
        .package(url: "https://github.com/facebook/zstd.git", exact: "1.5.7"),
    ],
    targets: [
        .target(
            name: "CoreError",
            path: "ContainerizationCore/Sources/CoreError"
        ),
        .target(
            name: "CoreShim",
            path: "ContainerizationCore/Sources/CoreShim"
        ),
        .target(
            name: "CoreSystem",
            dependencies: [
                .product(name: "SystemPackage", package: "swift-system"),
                "CoreShim",
            ],
            path: "ContainerizationCore/Sources/CoreSystem"
        ),
        .target(
            name: "CoreProcess",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                "CoreSystem",
            ],
            path: "ContainerizationCore/Sources/CoreProcess"
        ),
        .target(
            name: "CoreCgroup",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "SystemPackage", package: "swift-system"),
                "CoreOCI",
                "CoreSystem",
                "CoreShim",
            ],
            path: "ContainerizationCore/Sources/CoreCgroup",
            swiftSettings: [.strictMemorySafety()]
        ),
        .target(
            name: "CoreSandboxContext",
            dependencies: [
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            ],
            path: "ContainerizationCore/Sources/CoreSandboxContext",
            exclude: ["SandboxContext.proto"]
        ),
        .target(
            name: "CoreNetwork",
            dependencies: ["CoreError"],
            path: "ContainerizationCore/Sources/CoreNetwork"
        ),
        .target(
            name: "CoreOCI",
            dependencies: ["CoreError"],
            path: "ContainerizationCore/Sources/CoreOCI"
        ),
        .target(
            name: "CoreNetlink",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                "CoreNetwork",
            ],
            path: "ContainerizationCore/Sources/CoreNetlink"
        ),
        .target(
            name: "ContainerizationError",
            dependencies: ["CoreError"]
        ),
        .testTarget(
            name: "ContainerizationErrorTests",
            dependencies: [
                "ContainerizationError"
            ]
        ),
        .target(
            name: "Containerization",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "SystemPackage", package: "swift-system"),
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
                .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
                .product(name: "_NIOFileSystem", package: "swift-nio"),
                "CloudHypervisor",
                "ContainerizationArchive",
                "ContainerizationOCI",
                "ContainerizationOS",
                "ContainerizationIO",
                "ContainerizationExtras",
                "ContainerizationEXT4",
                "ContainerizationNetlink",
                "CoreNetwork",
                "CoreSandboxContext",
                "CShim",
            ]
        ),
        .executableTarget(
            name: "cctl",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                "Containerization",
                "ContainerizationArchive",
                "ContainerizationEXT4",
                "ContainerizationExtras",
                "ContainerizationOCI",
                "ContainerizationOS",
            ]
        ),
        .testTarget(
            name: "cctlTests",
            dependencies: [
                "cctl",
                "Containerization",
            ],
            path: "Tests/cctlTests"
        ),
        .testTarget(
            name: "ContainerizationUnitTests",
            dependencies: ["Containerization", "CloudHypervisor"],
            path: "Tests/ContainerizationTests",
            resources: [
                .copy("ImageTests/Resources/scratch.tar"),
                .copy("ImageTests/Resources/scratch_no_annotations.tar"),
            ]
        ),
        .target(
            name: "ContainerizationEXT4",
            dependencies: [
                "ContainerizationArchive",
                .product(name: "OrderedCollections", package: "swift-collections"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerizationOS",
            ],
            path: "Sources/ContainerizationEXT4",
            exclude: [
                "README.md"
            ]
        ),
        .testTarget(
            name: "ContainerizationEXT4Tests",
            dependencies: [
                "ContainerizationEXT4",
                "ContainerizationArchive",
            ],
            resources: [
                .copy(
                    "Resources/content/blobs/sha256/ad59e9f71edceca7b1ac7c642410858489b743c97233b0a26a5e2098b1443762"),  // index
                .copy(
                    "Resources/content/blobs/sha256/48a06049d3738991b011ca8b12473d712b7c40666a1462118dae3c403676afc2"),  // manifest
                .copy(
                    "Resources/content/blobs/sha256/8e2eb240a6cd7be1a0d308125afe0060b020e89275ced2e729eda7d4eeff62a2"),  // config
                .copy(
                    "Resources/content/blobs/sha256/c6b39de5b33961661dc939b997cc1d30cda01e38005a6c6625fd9c7e748bab44"),  // layer 1
                .copy(
                    "Resources/content/blobs/sha256/4f4fb700ef54461cfa02571ae0db9a0dc1e0cdb5577484a6d75e68dc38e8acc1"),  // layer 2
            ]
        ),
        .target(
            name: "ContainerizationArchive",
            dependencies: [
                .product(name: "SystemPackage", package: "swift-system"),
                .product(name: "libzstd", package: "zstd"),
                "CArchive",
                "ContainerizationExtras",
                "ContainerizationOS",
            ],
            exclude: [
                "CArchive"
            ]
        ),
        .testTarget(
            name: "ContainerizationArchiveTests",
            dependencies: [
                "ContainerizationArchive",
                .product(name: "libzstd", package: "zstd"),
            ],
            resources: [
                .copy("Resources/test.tar.zst")
            ]
        ),
        .target(
            name: "CArchive",
            path: "Sources/ContainerizationArchive/CArchive",
            sources: [
                "archive_swift_bridge.c"
            ],
            cSettings: [
                .define(
                    "PLATFORM_CONFIG_H", to: "\"config_darwin.h\"",
                    .when(platforms: [.iOS, .macOS, .macCatalyst, .watchOS, .driverKit, .tvOS])),
                .define("PLATFORM_CONFIG_H", to: "\"config_linux.h\"", .when(platforms: [.linux])),
                .unsafeFlags(["-fno-modules"]),
            ],
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedLibrary("bz2"),
                .linkedLibrary("lzma"),
                .linkedLibrary("archive"),
                .linkedLibrary("iconv", .when(platforms: [.macOS])),
                .linkedLibrary("crypto", .when(platforms: [.linux])),
            ]
        ),
        .target(
            name: "ContainerizationOCI",
            dependencies: [
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "_NIOFileSystem", package: "swift-nio"),
                "ContainerizationError",
                "ContainerizationOS",
                "ContainerizationExtras",
                "CoreOCI",
            ]
        ),
        .testTarget(
            name: "ContainerizationOCITests",
            dependencies: [
                "ContainerizationOCI",
                "Containerization",
                "ContainerizationIO",
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        .target(
            name: "ContainerizationNetlink",
            dependencies: [
                "CoreNetlink"
            ]
        ),
        .testTarget(
            name: "ContainerizationNetlinkTests",
            dependencies: [
                "ContainerizationNetlink",
                "CoreNetlink",
                "CoreNetwork",
            ]
        ),
        .target(
            name: "ContainerizationOS",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "SystemPackage", package: "swift-system"),
                "CShim",
                "CoreShim",
                "CoreSystem",
                "ContainerizationError",
            ],
            exclude: [
                "../ContainerizationOS/README.md"
            ]
        ),
        .testTarget(
            name: "ContainerizationOSTests",
            dependencies: [
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerizationOS",
                "ContainerizationExtras",
            ]
        ),
        .target(
            name: "ContainerizationIO",
            dependencies: [
                "ContainerizationOS",
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio"),
            ]
        ),
        .target(
            name: "ContainerizationExtras",
            dependencies: [
                "ContainerizationError",
                "CoreNetwork",
                .product(name: "Collections", package: "swift-collections"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),

            ]
        ),
        .testTarget(
            name: "ContainerizationExtrasTests",
            dependencies: [
                "ContainerizationExtras",
                "CoreNetwork",
                "CShim",
            ]
        ),
        .target(
            name: "ContainerizationTestSupport",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                "ContainerizationError",
            ]
        ),
        .testTarget(
            name: "ContainerizationTestSupportTests",
            dependencies: ["ContainerizationTestSupport"]
        ),
        .target(
            name: "CShim"
        ),
        .target(
            name: "CloudHypervisor",
            dependencies: [
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
            ],
            exclude: [
                "README.md"
            ]
        ),
        .testTarget(
            name: "CloudHypervisorTests",
            dependencies: [
                "CloudHypervisor",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
            ]
        ),
        .target(
            name: "VminitdServer",
            dependencies: [
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
                "CoreSandboxContext",
            ],
            path: "vminitd/Sources/VminitdServer",
            swiftSettings: [.strictMemorySafety()]
        ),
        .target(
            name: "VminitdSystem",
            dependencies: [
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "Logging", package: "swift-log"),
                "ContainerizationOS",
                "CoreSandboxContext",
                "VminitdServer",
            ],
            path: "vminitd/Sources/VminitdSystem",
            swiftSettings: [.strictMemorySafety()]
        ),
        .target(
            name: "VminitdNetwork",
            dependencies: [
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "Logging", package: "swift-log"),
                "CoreNetlink",
                "CoreNetwork",
                "CoreSandboxContext",
                "VminitdServer",
            ],
            path: "vminitd/Sources/VminitdNetwork"
        ),
        .target(
            name: "VminitdIO",
            dependencies: ["CoreShim"],
            path: "vminitd/Sources/VminitdIO",
            swiftSettings: [.strictMemorySafety()]
        ),
        .target(
            name: "VminitdVsockProxy",
            dependencies: [
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "Logging", package: "swift-log"),
                "ContainerizationIO",
                "ContainerizationOS",
                "CoreError",
                "CoreProcess",
                "CoreSandboxContext",
                "CoreShim",
                "VminitdIO",
                "VminitdServer",
            ],
            path: "vminitd/Sources/VminitdVsockProxy",
            swiftSettings: [.strictMemorySafety()]
        ),
        .target(
            name: "VminitdFilesystem",
            dependencies: [
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "SystemPackage", package: "swift-system"),
                "CoreError",
                "CoreSystem",
                "CoreSandboxContext",
                "CoreShim",
                "VminitdServer",
            ],
            path: "vminitd/Sources/VminitdFilesystem",
            swiftSettings: [.strictMemorySafety()]
        ),
        .target(
            name: "VminitdCopy",
            dependencies: [
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerizationArchive",
                "ContainerizationOS",
                "CoreSystem",
                "CoreSandboxContext",
                "VminitdServer",
            ],
            path: "vminitd/Sources/VminitdCopy",
            swiftSettings: [.strictMemorySafety()]
        ),
        .testTarget(
            name: "VminitdServiceTests",
            dependencies: [
                "VminitdServer",
                "VminitdSystem",
                "VminitdNetwork",
                "VminitdVsockProxy",
                "VminitdFilesystem",
                "VminitdCopy",
                "CoreSandboxContext",
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCInProcessTransport", package: "grpc-swift-2"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),
        .target(
            name: "VminitdProcess",
            dependencies: [
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
                .product(name: "SystemPackage", package: "swift-system"),
                "CoreCgroup",
                "ContainerizationError",
                "ContainerizationOS",
                "CoreNetlink",
                "CoreOCI",
                "CoreProcess",
                "CoreSandboxContext",
                "CoreShim",
                "VminitdIO",
                "VminitdServer",
            ],
            path: "vminitd/Sources/VminitdProcess",
            swiftSettings: [.strictMemorySafety()]
        ),
        .testTarget(
            name: "VminitdProcessTests",
            dependencies: [
                "VminitdProcess",
                "ContainerizationOS",
                "CoreOCI",
                "CoreProcess",
                .product(name: "Logging", package: "swift-log"),
            ],
            swiftSettings: [.strictMemorySafety()]
        ),
        .target(
            name: "VminitdCore",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
                "ContainerizationOS",
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
                "CoreShim",
                "CoreCgroup",
                "CoreProcess",
                "VminitdServer",
                "VminitdSystem",
                "VminitdNetwork",
                "VminitdVsockProxy",
                "VminitdFilesystem",
                "VminitdCopy",
                "VminitdProcess",
            ],
            path: "vminitd/Sources/VminitdCore",
            swiftSettings: [.strictMemorySafety()]
        ),
        .testTarget(
            name: "VminitdCoreTests",
            dependencies: [
                "VminitdCore",
                "VminitdServer",
                "CoreCgroup",
                "CoreOCI",
                "CoreProcess",
                "CoreSandboxContext",
                "VminitdIO",
                .product(name: "GRPCInProcessTransport", package: "grpc-swift-2"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ],
            swiftSettings: [.strictMemorySafety()]
        ),
    ]
)

package.targets.append(
    .executableTarget(
        name: "containerization-integration",
        dependencies: [
            .product(name: "Logging", package: "swift-log"),
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "GRPCCore", package: "grpc-swift-2"),
            "Containerization",
            "ContainerizationTestSupport",
        ],
        path: "Sources/Integration"
    )
)
