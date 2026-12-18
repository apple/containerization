// swift-tools-version: 6.2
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

import PackageDescription

let package = Package(
    name: "ContainerizationCore",
    platforms: [.macOS("15.0")],
    products: [
        .library(name: "CoreError", targets: ["CoreError"]),
        .library(name: "CoreSystem", targets: ["CoreSystem"]),
        .library(name: "CoreProcess", targets: ["CoreProcess"]),
        .library(name: "CoreCgroup", targets: ["CoreCgroup"]),
        .library(name: "CoreSandboxContext", targets: ["CoreSandboxContext"]),
        .library(name: "CoreNetwork", targets: ["CoreNetwork"]),
        .library(name: "CoreOCI", targets: ["CoreOCI"]),
        .library(name: "CoreNetlink", targets: ["CoreNetlink"]),
        .executable(name: "vmexec", targets: ["vmexec"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-log.git", from: "1.10.1"),
        .package(url: "https://github.com/apple/swift-system.git", from: "1.6.4"),
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.36.0"),
        .package(url: "https://github.com/grpc/grpc-swift-2.git", from: "2.3.0"),
        .package(url: "https://github.com/grpc/grpc-swift-protobuf.git", from: "2.2.0"),
    ],
    targets: [
        .target(
            name: "CoreError"
        ),
        .target(
            name: "CoreShim"
        ),
        .target(
            name: "CoreSystem",
            dependencies: [
                .product(name: "SystemPackage", package: "swift-system"),
                "CoreShim",
            ]
        ),
        .target(
            name: "CoreProcess",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                "CoreSystem",
            ]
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
            swiftSettings: [.strictMemorySafety()]
        ),
        .target(
            name: "CoreSandboxContext",
            dependencies: [
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            ],
            exclude: ["SandboxContext.proto"]
        ),
        .target(
            name: "CoreNetwork",
            dependencies: ["CoreError"]
        ),
        .target(
            name: "CoreOCI",
            dependencies: ["CoreError"]
        ),
        .target(
            name: "CoreNetlink",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                "CoreNetwork",
            ]
        ),
        .executableTarget(
            name: "vmexec",
            dependencies: [
                .product(name: "SystemPackage", package: "swift-system"),
                "CoreCgroup",
                "CoreError",
                "CoreOCI",
                "CoreSystem",
                "CoreShim",
            ],
            swiftSettings: [.strictMemorySafety()]
        ),
        .testTarget(
            name: "CoreSystemTests",
            dependencies: ["CoreSystem"]
        ),
        .testTarget(
            name: "CoreCgroupTests",
            dependencies: ["CoreCgroup"]
        ),
    ]
)
