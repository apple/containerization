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

//

import ContainerizationArchive
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import Testing

@testable import Containerization

@Suite
public class ImageStoreTests: ContainsAuth {
    let store: ImageStore
    let dir: URL

    public init() {
        let dir = FileManager.default.uniqueTemporaryDirectory(create: true)
        let cs = try! LocalContentStore(path: dir)
        let store = try! ImageStore(path: dir, contentStore: cs)
        self.dir = dir
        self.store = store
    }

    deinit {
        try! FileManager.default.removeItem(at: self.dir)
    }

    @Test func testImageStoreOperation() async throws {
        let fileManager = FileManager.default
        let tempDir = fileManager.uniqueTemporaryDirectory()
        defer {
            try? fileManager.removeItem(at: tempDir)
        }

        let tarPath = Foundation.Bundle.module.url(forResource: "scratch", withExtension: "tar")!
        let reader = try ArchiveReader(format: .pax, filter: .none, file: tarPath)
        let rejectedPaths = try reader.extractContents(to: tempDir)
        #expect(rejectedPaths.count == 0, "unexpected rejected paths [\(rejectedPaths)]")

        let _ = try await self.store.load(from: tempDir)
        let loaded = try await self.store.load(from: tempDir)
        let expectedLoadedImage = "registry.local/integration-tests/scratch:latest"
        #expect(loaded.first!.reference == "registry.local/integration-tests/scratch:latest")

        guard let authentication = Self.authentication else {
            return
        }
        let imageReference = "ghcr.io/apple/containerization/dockermanifestimage:0.0.2"
        let busyboxImage = try await self.store.pull(reference: imageReference, auth: authentication)

        let got = try await self.store.get(reference: imageReference)
        #expect(got.descriptor == busyboxImage.descriptor)

        let newTag = "registry.local/integration-tests/dockermanifestimage:latest"
        let _ = try await self.store.tag(existing: imageReference, new: newTag)

        let tempFile = self.dir.appending(path: "export.tar")
        try await self.store.save(references: [imageReference, expectedLoadedImage], out: tempFile)
    }

    @Test(.disabled("External users cannot push images, disable while we find a better solution"))
    func testImageStorePush() async throws {
        guard let authentication = Self.authentication else {
            return
        }
        let imageReference = "ghcr.io/apple/containerization/dockermanifestimage:0.0.2"

        let remoteImageName = "ghcr.io/apple/test-images/image-push"
        let epoch = Int(Date().timeIntervalSince1970.description)
        let tag = epoch != nil ? String(epoch!) : "latest"
        let upstreamTag = "\(remoteImageName):\(tag)"
        let _ = try await self.store.tag(existing: imageReference, new: upstreamTag)
        try await self.store.push(reference: upstreamTag, auth: authentication)
    }

    @Test(.disabled("External users cannot push images, disable while we find a better solution"))
    func testImageStorePushMultipleReferences() async throws {
        guard let authentication = Self.authentication else {
            return
        }
        let imageReference = "ghcr.io/apple/containerization/dockermanifestimage:0.0.2"

        let remoteImageName = "ghcr.io/apple/test-images/image-push"
        let epoch = Int(Date().timeIntervalSince1970)
        let tags = ["\(remoteImageName):\(epoch)-a", "\(remoteImageName):\(epoch)-b", "\(remoteImageName):\(epoch)-c"]
        for tag in tags {
            let _ = try await self.store.tag(existing: imageReference, new: tag)
        }
        try await self.store.push(references: tags, auth: authentication, maxConcurrentUploads: 2)
    }

    @Test func testLoadImageWithoutAnnotations() async throws {
        let fileManager = FileManager.default
        let tempDir = fileManager.uniqueTemporaryDirectory()
        defer {
            try? fileManager.removeItem(at: tempDir)
        }

        let tarPath = Foundation.Bundle.module.url(forResource: "scratch_no_annotations", withExtension: "tar")!
        let reader = try ArchiveReader(format: .pax, filter: .none, file: tarPath)
        let rejectedPaths = try reader.extractContents(to: tempDir)
        #expect(rejectedPaths.count == 0, "unexpected rejected paths [\(rejectedPaths)]")

        let loaded = try await self.store.load(from: tempDir)

        #expect(loaded.count == 1)

        let reference = loaded.first!.reference
        #expect(reference.hasPrefix("untagged@sha256:"))

        let retrieved = try await self.store.get(reference: reference)
        #expect(retrieved.reference == reference)
    }

    // Digests of the manifests listed by the index in scratch.tar.
    private static let scratchArm64Manifest = "872d74070f985083ac362527084460ff5a21815dfabd6e8de8baf677206340ee"
    private static let scratchAmd64Manifest = "3f2b0792ca7c9418ca2483c03bef2e3d3ea23205d0add5bd5cc55cdbc993027e"
    private static let scratchAttestationManifests = [
        "31191d9dccfa844f1e7e9e8dbca4e226e373404e459fa9fe9344c8f5cb18c21b",
        "cf9289c9a9cb3e926973c9d9668bf8faa5ec559157e03b4710324220e70da360",
    ]

    static func extractScratch(removing digests: [String] = []) throws -> URL {
        let tempDir = FileManager.default.uniqueTemporaryDirectory()
        let tarPath = Foundation.Bundle.module.url(forResource: "scratch", withExtension: "tar")!
        let reader = try ArchiveReader(format: .pax, filter: .none, file: tarPath)
        let rejectedPaths = try reader.extractContents(to: tempDir)
        #expect(rejectedPaths.count == 0, "unexpected rejected paths [\(rejectedPaths)]")
        for digest in digests {
            try FileManager.default.removeItem(at: tempDir.appending(path: "blobs/sha256/\(digest)"))
        }
        return tempDir
    }

    @Test func testLoadIndexWithAbsentPlatformManifests() async throws {
        // Mimic an archive saved for a single platform, but that still carries the full index.
        let tempDir = try Self.extractScratch(removing: [Self.scratchAmd64Manifest] + Self.scratchAttestationManifests)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let loaded = try await self.store.load(from: tempDir)
        #expect(loaded.count == 1)

        // The index is preserved as is, and the content that was present is usable.
        let image = try await self.store.get(reference: "registry.local/integration-tests/scratch:latest")
        let index = try await image.index()
        #expect(index.manifests.count == 4)
        let arm64 = ContainerizationOCI.Platform(arch: "arm64", os: "linux")
        _ = try await image.manifest(for: arm64)
    }

    @Test func testLoadIndexWithNoPresentPlatformManifests() async throws {
        let tempDir = try Self.extractScratch(removing: [Self.scratchArm64Manifest, Self.scratchAmd64Manifest] + Self.scratchAttestationManifests)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let error = await #expect(throws: ContainerizationError.self) {
            _ = try await self.store.load(from: tempDir)
        }
        let message = error?.description ?? ""
        #expect(message.contains("linux/arm64"), "\(message)")
        #expect(message.contains("linux/amd64"), "\(message)")
        #expect(message.contains(Self.scratchAmd64Manifest), "\(message)")
    }

    @Test func testLoadAsReferenceIgnoresTheLayoutsName() async throws {
        let tempDir = try Self.extractScratch()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let arm64 = ContainerizationOCI.Platform(arch: "arm64", os: "linux")
        let image = try await self.store.load(from: tempDir, as: "registry.local/chosen:1", platform: arm64)
        #expect(image.reference == "registry.local/chosen:1")
        _ = try await image.manifest(for: arm64)

        // The name in the layout is never stored, so the layout cannot replace an image stored under it.
        #expect(try await self.store.getOrNil(reference: "registry.local/integration-tests/scratch:latest") == nil)
        // Only the requested platform is imported.
        let amd64 = ContainerizationOCI.Platform(arch: "amd64", os: "linux")
        await #expect(throws: (any Error).self) {
            _ = try await image.manifest(for: amd64)
        }
    }

    @Test func testLoadAsReferenceRejectsALayoutWithMoreThanOneImage() async throws {
        let tempDir = try Self.extractScratch()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }
        let indexPath = tempDir.appending(path: "index.json")
        var index = try JSONDecoder().decode(ContainerizationOCI.Index.self, from: Data(contentsOf: indexPath))
        index = ContainerizationOCI.Index(manifests: index.manifests + index.manifests)
        try JSONEncoder().encode(index).write(to: indexPath)

        let error = await #expect(throws: ContainerizationError.self) {
            _ = try await self.store.load(from: tempDir, as: "registry.local/chosen:1")
        }
        #expect(error?.code == .invalidArgument)
        #expect(try await self.store.getOrNil(reference: "registry.local/chosen:1") == nil)
    }

    @Test func testLoadAsReferenceTakesNoContentFromTheStore() async throws {
        // The store holds the image's layer, from an image loaded before.
        let full = try Self.extractScratch()
        defer {
            try? FileManager.default.removeItem(at: full)
        }
        _ = try await self.store.load(from: full)

        // A layout that names the layer without holding it cannot have the store fill it in.
        let layer = "530a471644602a73c05568aa468506f7a630f6c0a0e43e9052f1f4469d8241cf"
        let partial = try Self.extractScratch(removing: [layer])
        defer {
            try? FileManager.default.removeItem(at: partial)
        }
        let arm64 = ContainerizationOCI.Platform(arch: "arm64", os: "linux")
        await #expect(throws: (any Error).self) {
            _ = try await self.store.load(from: partial, as: "registry.local/chosen:1", platform: arm64)
        }
        #expect(try await self.store.getOrNil(reference: "registry.local/chosen:1") == nil)
    }

    @Test func testLoadAsReferenceRejectsALayerThatDoesNotMatchItsDigest() async throws {
        let layout = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer {
            try? FileManager.default.removeItem(at: layout)
        }
        let blobs = layout.appending(path: "blobs/sha256")
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        let writer = try ContentWriter(for: blobs)
        // Larger than 1 MiB, so the load copies the layer file instead of reading it into memory.
        let layer = try writer.write(Data(repeating: 1, count: Int(2.mib())))
        let rootfs = ContainerizationOCI.Rootfs(type: "layers", diffIDs: [layer.digest.digestString])
        let config = try writer.create(from: ContainerizationOCI.Image(architecture: "arm64", os: "linux", rootfs: rootfs))
        let manifest = try writer.create(
            from: Manifest(
                config: Descriptor(mediaType: MediaTypes.imageConfig, digest: config.digest.digestString, size: config.size),
                layers: [Descriptor(mediaType: MediaTypes.imageLayer, digest: layer.digest.digestString, size: layer.size)]))
        let platform = ContainerizationOCI.Platform(arch: "arm64", os: "linux")
        let index = try writer.create(
            from: Index(manifests: [Descriptor(mediaType: MediaTypes.imageManifest, digest: manifest.digest.digestString, size: manifest.size, platform: platform)]))
        try LocalOCILayoutClient(root: layout).createOCILayoutStructure(
            directory: layout, manifests: [Descriptor(mediaType: MediaTypes.index, digest: index.digest.digestString, size: index.size)])
        _ = try await self.store.load(from: layout, as: "registry.local/intact:1")

        try Data(repeating: 2, count: Int(2.mib())).write(to: blobs.appending(path: layer.digest.encoded))
        await #expect(throws: ContainerizationError.self) {
            _ = try await self.store.load(from: layout, as: "registry.local/tampered:1")
        }
        #expect(try await self.store.getOrNil(reference: "registry.local/tampered:1") == nil)
    }

    @Test func testKernelAndInitImagesStoreTheirContent() async throws {
        let source = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer {
            try? FileManager.default.removeItem(at: source)
        }
        let binary = source.appending(path: "vmlinux")
        try Data("kernel".utf8).write(to: binary)

        let kernelImage = try await KernelImage.create(
            reference: "registry.local/kernel:1", binaries: [Kernel(path: binary, platform: .linuxArm)], imageStore: self.store, contentStore: self.store.contentStore)
        let kernel = try await kernelImage.kernel(for: .linuxArm)
        #expect(try Data(contentsOf: kernel.path) == Data("kernel".utf8))

        let initImage = try await InitImage.create(
            reference: "registry.local/init:1", rootfs: binary, platform: ContainerizationOCI.Platform(arch: "arm64", os: "linux"), imageStore: self.store,
            contentStore: self.store.contentStore)
        #expect(try await initImage.image.index().manifests.count == 1)
        #expect(try await self.store.list().map(\.reference).sorted() == ["registry.local/init:1", "registry.local/kernel:1"])
    }

    @Test func testGetOrNilMissingReference() async throws {
        #expect(try await self.store.getOrNil(reference: "registry.local/missing:latest") == nil)
    }
}
