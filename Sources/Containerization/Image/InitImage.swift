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

import ContainerizationError
import ContainerizationOCI
import Foundation

/// Data representing the image to use as the root filesystem for a virtual machine.
/// Typically this image would contain the guest agent used to facilitate container
/// workloads, as well as any extras that may be useful to have in the guest.
public struct InitImage: Sendable {
    public var name: String { image.reference }

    let image: Image

    public init(image: Image) {
        self.image = image
    }
}

extension InitImage {
    /// Unpack the initial filesystem for the desired platform at a given path.
    public func initBlock(at: URL, for platform: SystemPlatform) async throws -> Mount {
        let unpacker = EXT4Unpacker(capacityInBytes: 512.mib())
        var fs = try await unpacker.unpack(self.image, for: platform.ociPlatform(), at: at)
        fs.options = ["ro"]
        return fs
    }

    /// Create a new InitImage with the reference as the name.
    /// The `rootfs` parameter must be a tar.gz file whose contents make up the filesystem for the image.
    public static func create(
        reference: String, rootfs: URL, platform: Platform,
        labels: [String: String] = [:], imageStore: ImageStore, contentStore: ContentStore
    ) async throws -> InitImage {
        try await create(
            reference: reference, rootfs: [(platform: platform, rootfs: rootfs)],
            labels: labels, imageStore: imageStore, contentStore: contentStore)
    }

    /// Create a new InitImage with the reference as the name, with one manifest per platform.
    /// Each `rootfs` entry must be a tar.gz file whose contents make up the filesystem for its platform.
    public static func create(
        reference: String, rootfs: [(platform: Platform, rootfs: URL)],
        labels: [String: String] = [:], imageStore: ImageStore, contentStore: ContentStore
    ) async throws -> InitImage {
        guard !rootfs.isEmpty else {
            throw ContainerizationError(.invalidArgument, message: "at least one rootfs is required")
        }
        guard Set(rootfs.map { $0.platform.description }).count == rootfs.count else {
            throw ContainerizationError(.invalidArgument, message: "each platform can be given only once")
        }

        let indexDescriptorStore = AsyncStore<Descriptor>()
        try await contentStore.ingest { dir in
            let writer = try ContentWriter(for: dir)
            var manifests: [Descriptor] = []
            for (platform, rootfs) in rootfs {
                var result = try writer.create(from: rootfs)
                let layerDescriptor = Descriptor(mediaType: ContainerizationOCI.MediaTypes.imageLayerGzip, digest: result.digest.digestString, size: result.size)

                // TODO: compute and fill in the correct diffID for the above layer
                // We currently put in the sha of the fully compressed layer, this needs to be replaced with
                // the sha of the uncompressed layer.
                let rootfsConfig = ContainerizationOCI.Rootfs(type: "layers", diffIDs: [result.digest.digestString])
                let runtimeConfig = ContainerizationOCI.ImageConfig(labels: labels)
                let imageConfig = ContainerizationOCI.Image(
                    architecture: platform.architecture, os: platform.os, config: runtimeConfig, rootfs: rootfsConfig)
                result = try writer.create(from: imageConfig)
                let configDescriptor = Descriptor(mediaType: ContainerizationOCI.MediaTypes.imageConfig, digest: result.digest.digestString, size: result.size)

                let manifest = Manifest(config: configDescriptor, layers: [layerDescriptor])
                result = try writer.create(from: manifest)
                manifests.append(
                    Descriptor(mediaType: ContainerizationOCI.MediaTypes.imageManifest, digest: result.digest.digestString, size: result.size, platform: platform))
            }

            let index = ContainerizationOCI.Index(manifests: manifests)
            let result = try writer.create(from: index)

            let indexDescriptor = Descriptor(mediaType: ContainerizationOCI.MediaTypes.index, digest: result.digest.digestString, size: result.size)
            await indexDescriptorStore.set(indexDescriptor)
        }

        guard let indexDescriptor = await indexDescriptorStore.get() else {
            throw ContainerizationError(.notFound, message: "image for \(reference) not found")
        }

        let description = Image.Description(reference: reference, descriptor: indexDescriptor)
        let image = try await imageStore.create(description: description)
        return InitImage(image: image)
    }
}
