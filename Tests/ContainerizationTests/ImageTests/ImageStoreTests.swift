//===----------------------------------------------------------------------===//
// Copyright © 2025-2027 Apple Inc. and the Containerization project authors.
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

    private func extractScratch(removing digests: [String]) throws -> URL {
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
        let tempDir = try extractScratch(removing: [Self.scratchAmd64Manifest] + Self.scratchAttestationManifests)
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
        let tempDir = try extractScratch(removing: [Self.scratchArm64Manifest, Self.scratchAmd64Manifest] + Self.scratchAttestationManifests)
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
        let tempDir = try extractScratch(removing: [])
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
        let tempDir = try extractScratch(removing: [])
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
        let full = try extractScratch(removing: [])
        defer {
            try? FileManager.default.removeItem(at: full)
        }
        _ = try await self.store.load(from: full)

        // A layout that names the layer without holding it cannot have the store fill it in.
        let layer = "530a471644602a73c05568aa468506f7a630f6c0a0e43e9052f1f4469d8241cf"
        let partial = try extractScratch(removing: [layer])
        defer {
            try? FileManager.default.removeItem(at: partial)
        }
        let arm64 = ContainerizationOCI.Platform(arch: "arm64", os: "linux")
        await #expect(throws: (any Error).self) {
            _ = try await self.store.load(from: partial, as: "registry.local/chosen:1", platform: arm64)
        }
        #expect(try await self.store.getOrNil(reference: "registry.local/chosen:1") == nil)
    }

    private actor ProgressRecorder {
        var items = 0
        var totalItems = 0
        var size: Int64 = 0
        var totalSize: Int64 = 0

        func record(_ events: [ProgressEvent]) {
            for event in events {
                switch event {
                case .addItems(let value):
                    items += value
                case .addTotalItems(let value):
                    totalItems += value
                case .addSize(let value):
                    size += value
                case .addTotalSize(let value):
                    totalSize += value
                }
            }
        }
    }

    private func descriptor(_ descriptor: Descriptor, reference: String) -> Descriptor {
        var copy = descriptor
        var annotations = copy.annotations ?? [:]
        annotations[AnnotationKeys.containerizationImageName] = reference
        annotations[AnnotationKeys.containerdImageName] = reference
        annotations[AnnotationKeys.openContainersImageName] = reference
        copy.annotations = annotations
        return copy
    }

    private func isLowercaseSHA256Hex(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }
    }

    private func assertCleanStoreDirectories(at root: URL) throws {
        let fm = FileManager.default
        let blobsDir = root.appending(path: "blobs/sha256")
        if fm.fileExists(atPath: blobsDir.path) {
            for entry in try fm.contentsOfDirectory(atPath: blobsDir.path) {
                #expect(self.isLowercaseSHA256Hex(entry), "unexpected stray file in blobs/sha256: \(entry)")
            }
        }
        let ingestDir = root.appending(path: "ingest")
        if fm.fileExists(atPath: ingestDir.path) {
            let entries = try fm.contentsOfDirectory(atPath: ingestDir.path)
            #expect(entries.isEmpty, "unexpected stray entries in ingest: \(entries)")
        }
    }

    @Test func testLoadDuplicateIndexDescriptorsAlreadyStored() async throws {
        let tempDir = try extractScratch(removing: [])
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }
        _ = try await self.store.load(from: tempDir)

        let indexPath = tempDir.appending(path: "index.json")
        let index = try JSONDecoder().decode(ContainerizationOCI.Index.self, from: Data(contentsOf: indexPath))
        guard let original = index.manifests.first else {
            Issue.record("expected scratch index to contain a manifest descriptor")
            return
        }
        let duplicated = ContainerizationOCI.Index(
            schemaVersion: index.schemaVersion,
            manifests: [
                self.descriptor(original, reference: "registry.local/repro:a"),
                self.descriptor(original, reference: "registry.local/repro:b"),
            ]
        )
        try JSONEncoder().encode(duplicated).write(to: indexPath)

        let progress = ProgressRecorder()
        let loaded = try await self.store.load(from: tempDir) { events in
            await progress.record(events)
        }
        #expect(loaded.map(\.reference) == ["registry.local/repro:a", "registry.local/repro:b"])
        #expect(loaded[0].descriptor.digest == original.digest)
        #expect(loaded[1].descriptor.digest == original.digest)

        let arm64 = ContainerizationOCI.Platform(arch: "arm64", os: "linux")
        let imgA = try await self.store.get(reference: "registry.local/repro:a")
        let imgB = try await self.store.get(reference: "registry.local/repro:b")
        #expect(imgA.descriptor.digest == original.digest)
        #expect(imgB.descriptor.digest == original.digest)
        _ = try await imgA.manifest(for: arm64)
        _ = try await imgB.manifest(for: arm64)
        try self.assertCleanStoreDirectories(at: self.dir)

        let recordedItems = await progress.items
        let recordedTotalItems = await progress.totalItems
        let recordedSize = await progress.size
        let recordedTotalSize = await progress.totalSize
        #expect(recordedItems > 0)
        #expect(recordedSize > 0)
        #expect(recordedItems == recordedTotalItems)
        #expect(recordedSize == recordedTotalSize)
    }

    @Test func testLoadDistinctImagesSharingStoredLayer() async throws {
        let tempDir = try extractScratch(removing: [])
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }
        _ = try await self.store.load(from: tempDir)

        let blobsDir = tempDir.appending(path: "blobs/sha256")
        let sharedLayerHex = "530a471644602a73c05568aa468506f7a630f6c0a0e43e9052f1f4469d8241cf"
        let sharedLayerSize = try Int64(LocalContent(path: blobsDir.appending(path: sharedLayerHex)).size())
        let writer = try ContentWriter(for: blobsDir)

        let config = ContainerizationOCI.Image(
            architecture: "arm64",
            os: "linux",
            rootfs: ContainerizationOCI.Rootfs(type: "layers", diffIDs: ["sha256:\(sharedLayerHex)"])
        )
        let (configSize, configDigest) = try writer.create(from: config)
        let manifest = ContainerizationOCI.Manifest(
            config: Descriptor(mediaType: MediaTypes.imageConfig, digest: configDigest.digestString, size: configSize),
            layers: [
                Descriptor(
                    mediaType: MediaTypes.imageLayerGzip,
                    digest: "sha256:\(sharedLayerHex)",
                    size: sharedLayerSize
                )
            ]
        )
        let (manifestSize, manifestDigest) = try writer.create(from: manifest)
        let secondIndex = ContainerizationOCI.Index(
            schemaVersion: 2,
            manifests: [
                Descriptor(
                    mediaType: MediaTypes.imageManifest,
                    digest: manifestDigest.digestString,
                    size: manifestSize,
                    platform: ContainerizationOCI.Platform(arch: "arm64", os: "linux")
                )
            ]
        )
        let (secondIndexSize, secondIndexDigest) = try writer.create(from: secondIndex)
        let secondRoot = Descriptor(
            mediaType: MediaTypes.index,
            digest: secondIndexDigest.digestString,
            size: secondIndexSize,
            annotations: [AnnotationKeys.containerizationImageName: "registry.local/repro:second"]
        )

        let indexPath = tempDir.appending(path: "index.json")
        let index = try JSONDecoder().decode(ContainerizationOCI.Index.self, from: Data(contentsOf: indexPath))
        guard let firstRoot = index.manifests.first else {
            Issue.record("expected scratch index to contain a manifest descriptor")
            return
        }
        let combined = ContainerizationOCI.Index(
            schemaVersion: index.schemaVersion,
            manifests: [
                self.descriptor(firstRoot, reference: "registry.local/repro:first"),
                secondRoot,
            ]
        )
        try JSONEncoder().encode(combined).write(to: indexPath)

        let loaded = try await self.store.load(from: tempDir)
        #expect(loaded.map(\.reference) == ["registry.local/repro:first", "registry.local/repro:second"])

        let arm64 = ContainerizationOCI.Platform(arch: "arm64", os: "linux")
        let imgFirst = try await self.store.get(reference: "registry.local/repro:first")
        let imgSecond = try await self.store.get(reference: "registry.local/repro:second")
        _ = try await imgFirst.manifest(for: arm64)
        _ = try await imgSecond.manifest(for: arm64)
        _ = try await imgSecond.getContent(digest: "sha256:\(sharedLayerHex)")
        try self.assertCleanStoreDirectories(at: self.dir)
    }

    @Test func testLoadDuplicateIndexDescriptorsNotYetStored() async throws {
        let tempDir = try extractScratch(removing: [])
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let indexPath = tempDir.appending(path: "index.json")
        let index = try JSONDecoder().decode(ContainerizationOCI.Index.self, from: Data(contentsOf: indexPath))
        guard let original = index.manifests.first else {
            Issue.record("expected scratch index to contain a manifest descriptor")
            return
        }
        let duplicated = ContainerizationOCI.Index(
            schemaVersion: index.schemaVersion,
            manifests: [
                self.descriptor(original, reference: "registry.local/fresh:a"),
                self.descriptor(original, reference: "registry.local/fresh:b"),
            ]
        )
        try JSONEncoder().encode(duplicated).write(to: indexPath)

        let progress = ProgressRecorder()
        let loaded = try await self.store.load(from: tempDir) { events in
            await progress.record(events)
        }
        #expect(loaded.map(\.reference) == ["registry.local/fresh:a", "registry.local/fresh:b"])
        #expect(loaded[0].descriptor.digest == original.digest)
        #expect(loaded[1].descriptor.digest == original.digest)

        let arm64 = ContainerizationOCI.Platform(arch: "arm64", os: "linux")
        let imgA = try await self.store.get(reference: "registry.local/fresh:a")
        let imgB = try await self.store.get(reference: "registry.local/fresh:b")
        _ = try await imgA.manifest(for: arm64)
        _ = try await imgB.manifest(for: arm64)
        try self.assertCleanStoreDirectories(at: self.dir)

        let recordedItems = await progress.items
        let recordedTotalItems = await progress.totalItems
        let recordedSize = await progress.size
        let recordedTotalSize = await progress.totalSize
        #expect(recordedItems > 0)
        #expect(recordedSize > 0)
        #expect(recordedItems == recordedTotalItems)
        #expect(recordedSize == recordedTotalSize)
    }

    @Test func testLoadDuplicateLargeBlobAlreadyStoredAndNotStored() async throws {
        let layoutDir = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer { try? FileManager.default.removeItem(at: layoutDir) }
        let blobsDir = layoutDir.appending(path: "blobs/sha256")
        try FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)

        let writer = try ContentWriter(for: blobsDir)
        let largeLayerData = Data(repeating: 0x42, count: Int(1.mib()) + 64)
        let (layerSize, layerDigest) = try writer.write(largeLayerData)
        let config = ContainerizationOCI.Image(
            architecture: "arm64",
            os: "linux",
            rootfs: ContainerizationOCI.Rootfs(type: "layers", diffIDs: [layerDigest.digestString])
        )
        let (configSize, configDigest) = try writer.create(from: config)
        let manifest = ContainerizationOCI.Manifest(
            config: Descriptor(mediaType: MediaTypes.imageConfig, digest: configDigest.digestString, size: configSize),
            layers: [Descriptor(mediaType: MediaTypes.imageLayer, digest: layerDigest.digestString, size: layerSize)]
        )
        let (manifestSize, manifestDigest) = try writer.create(from: manifest)
        let imageIndex = ContainerizationOCI.Index(
            schemaVersion: 2,
            manifests: [
                Descriptor(
                    mediaType: MediaTypes.imageManifest,
                    digest: manifestDigest.digestString,
                    size: manifestSize,
                    platform: ContainerizationOCI.Platform(arch: "arm64", os: "linux")
                )
            ]
        )
        let (indexSize, indexDigest) = try writer.create(from: imageIndex)
        let root = Descriptor(mediaType: MediaTypes.index, digest: indexDigest.digestString, size: indexSize)

        let client = try LocalOCILayoutClient(root: layoutDir)
        try client.createOCILayoutStructure(
            directory: layoutDir,
            manifests: [
                self.descriptor(root, reference: "registry.local/large:a"),
                self.descriptor(root, reference: "registry.local/large:b"),
            ]
        )

        // First load exercises fetchBlob (> 1 MiB) + moveIntoIngest for unstored duplicate descriptors.
        let firstProgress = ProgressRecorder()
        let firstLoaded = try await self.store.load(from: layoutDir) { events in
            await firstProgress.record(events)
        }
        #expect(firstLoaded.map(\.reference) == ["registry.local/large:a", "registry.local/large:b"])
        let firstItems = await firstProgress.items
        let firstTotalItems = await firstProgress.totalItems
        let firstSize = await firstProgress.size
        let firstTotalSize = await firstProgress.totalSize
        #expect(firstItems > 0)
        #expect(firstSize > 0)
        #expect(firstItems == firstTotalItems)
        #expect(firstSize == firstTotalSize)
        try self.assertCleanStoreDirectories(at: self.dir)

        // Second load exercises the already-stored duplicate path with the > 1 MiB blob.
        let secondProgress = ProgressRecorder()
        let secondLoaded = try await self.store.load(from: layoutDir) { events in
            await secondProgress.record(events)
        }
        #expect(secondLoaded.map(\.reference) == ["registry.local/large:a", "registry.local/large:b"])
        let secondItems = await secondProgress.items
        let secondTotalItems = await secondProgress.totalItems
        let secondSize = await secondProgress.size
        let secondTotalSize = await secondProgress.totalSize
        #expect(secondItems > 0)
        #expect(secondSize > 0)
        #expect(secondItems == secondTotalItems)
        #expect(secondSize == secondTotalSize)
        try self.assertCleanStoreDirectories(at: self.dir)
    }

    @Test func testConcurrentImportOperationsSharingIngestDir() async throws {
        let storeDir = FileManager.default.uniqueTemporaryDirectory(create: true)
        let tempDir = try extractScratch(removing: [])
        defer {
            try? FileManager.default.removeItem(at: storeDir)
            try? FileManager.default.removeItem(at: tempDir)
        }
        let contentStore = try LocalContentStore(path: storeDir)
        let store = try ImageStore(path: storeDir, contentStore: contentStore)
        _ = try await store.load(from: tempDir)

        let client = try LocalOCILayoutClient(root: tempDir)
        let index = try client.loadIndexFromOCILayout(directory: tempDir)
        guard let root = index.manifests.first else {
            Issue.record("expected scratch index to contain a manifest descriptor")
            return
        }

        // Test both stored-content reuse (Branch 1/2) and direct client fetchData (Branch 4, .atomic).
        for reusesStoredContent in [true, false] {
            for _ in 0..<10 {
                let (id, ingestDir) = try await contentStore.newIngestSession()
                do {
                    try await withThrowingTaskGroup(of: Descriptor.self) { group in
                        for idx in 0..<4 {
                            group.addTask {
                                let op = ImageStore.ImportOperation(
                                    name: "registry.local/concurrent:\(idx)",
                                    contentStore: contentStore,
                                    client: client,
                                    ingestDir: ingestDir,
                                    reusesStoredContent: reusesStoredContent
                                )
                                return try await op.import(root: root, matcher: { _ in true })
                            }
                        }
                        for try await desc in group {
                            #expect(desc.digest == root.digest)
                        }
                    }
                    let entries = try FileManager.default.contentsOfDirectory(atPath: ingestDir.path)
                    for entry in entries {
                        #expect(self.isLowercaseSHA256Hex(entry), "unexpected stray temp file in ingestDir: \(entry)")
                    }
                    try await contentStore.completeIngestSession(id)
                } catch {
                    try? await contentStore.cancelIngestSession(id)
                    throw error
                }
            }
        }
        try self.assertCleanStoreDirectories(at: storeDir)
    }

    @Test func testGetOrNilMissingReference() async throws {
        #expect(try await self.store.getOrNil(reference: "registry.local/missing:latest") == nil)
    }
}
