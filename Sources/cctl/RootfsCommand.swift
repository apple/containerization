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

import ArgumentParser
import Containerization
import ContainerizationOCI
import Foundation

extension Application {
    struct Rootfs: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "rootfs",
            abstract: "Manage the root filesystem for a container",
            subcommands: [
                Create.self
            ]
        )

        struct Create: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "create",
                abstract: "Create an init image from prebuilt rootfs tar archives",
                discussion: "Give one --platform-string per rootfs, in the same order, to create a multi-platform image."
            )

            @Option(name: .customLong("image"), help: "The name of the image to produce.")
            var imageName: String

            @Option(name: .customLong("label"), help: "Label to add to the image (format: key=value)")
            var labels: [String] = []

            @Option(name: .long, help: "Platform of the binaries packaged into the rootfs (repeat for each rootfs)")
            var platformString: [String] = []

            // The gzip-compressed rootfs tar archive whose contents make up the
            // image layer — e.g. produced by `scripts/build-initfs.sh --tar`,
            // which also builds the matching initfs.ext4. The rootfs layout is
            // owned by that script; this command only wraps it into an image.
            @Argument(help: "Path to the gzip-compressed rootfs tar archive (one per platform)")
            var rootfs: [String]

            /// The platform strings, the host's when none is given.
            private var platforms: [String] {
                platformString.isEmpty ? [Platform.current.description] : platformString
            }

            func validate() throws {
                guard !rootfs.isEmpty, platforms.count == rootfs.count else {
                    throw ValidationError("give one --platform-string per rootfs")
                }
            }

            func run() async throws {
                let platforms = try platforms.map {
                    try Platform(from: $0)
                }
                let parsedLabels = Application.parseKeyValuePairs(from: labels)
                print("creating initfs image \(imageName)...")
                _ = try await InitImage.create(
                    reference: imageName,
                    rootfs: zip(platforms, rootfs).map { (platform: $0, rootfs: URL(filePath: $1)) },
                    labels: parsedLabels,
                    imageStore: Application.imageStore,
                    contentStore: Application.contentStore
                )
            }
        }
    }
}
