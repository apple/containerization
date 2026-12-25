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

import ContainerizationArchive
import ContainerizationExtras
import ContainerizationOCI
import Crypto
import Foundation
import SystemPackage
import Testing
import libzstd

@testable import Containerization
@testable import ContainerizationEXT4

@Suite
struct EXT4UnpackerTests {
    private let minDiskSize: UInt64 = 16.mib()

    @Test func unpackArchiveAppliesJournalConfig() async throws {
        let archive = try makeArchive()
        defer { try? FileManager.default.removeItem(at: archive) }

        let outputPath = FileManager.default.uniqueTemporaryDirectory()
            .appendingPathComponent("ext4-unpacker-journal.img", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: outputPath) }

        let unpacker = EXT4Unpacker(capacityInBytes: minDiskSize, journal: .init(defaultMode: .ordered))
        try await unpacker.unpack(archive: archive, compression: .none, at: outputPath)

        try verifyJournaled(at: outputPath)
    }

    @Test func unpackArchiveWithoutJournalConfigOmitsJournal() async throws {
        let archive = try makeArchive()
        defer { try? FileManager.default.removeItem(at: archive) }

        let outputPath = FileManager.default.uniqueTemporaryDirectory()
            .appendingPathComponent("ext4-unpacker-no-journal.img", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: outputPath) }

        let unpacker = EXT4Unpacker(capacityInBytes: minDiskSize)
        try await unpacker.unpack(archive: archive, compression: .none, at: outputPath)

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(outputPath.absolutePath()))
        #expect(reader.superBlock.featureCompat & EXT4.CompatFeature.hasJournal.rawValue == 0)
    }

    @Test func failedUnpackRemovesTheImage() async throws {
        let archive = try makeArchive()
        let work = archive.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: work) }

        let bytes = try Data(contentsOf: archive)
        let truncated = work.appendingPathComponent("ext4-unpacker-truncated.tar", isDirectory: false)
        try bytes.prefix(bytes.count / 2).write(to: truncated)

        let outputPath = work.appendingPathComponent("ext4-unpacker-truncated.img", isDirectory: false)
        let unpacker = EXT4Unpacker(capacityInBytes: minDiskSize)
        await #expect(throws: (any Error).self) {
            try await unpacker.unpack(archive: truncated, compression: .none, at: outputPath)
        }

        #expect(!FileManager.default.fileExists(atPath: outputPath.path))
    }

    @Test(arguments: [MediaTypes.imageLayer, MediaTypes.imageLayerGzip, MediaTypes.imageLayerZstd])
    func imageProgressAddsUpToTheLayerSizes(mediaType: String) async throws {
        let root = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Random data, so that the compressed layers are longer than one read.
        let files = (0..<3).map { _ in Data((0..<400_000).map { _ in UInt8.random(in: .min ... .max) }) }
        let layers = try [
            makeLayer(files: ["/a": files[0], "/b": files[1]], mediaType: mediaType, in: root),
            makeLayer(files: ["/c": files[2]], mediaType: mediaType, in: root),
        ]
        let recorder = EventRecorder()
        let output = root.appendingPathComponent("rootfs.ext4")
        _ = try await EXT4Unpacker(capacityInBytes: minDiskSize).unpack(
            makeImage(layers: layers, mediaType: mediaType, in: root), for: Self.platform, at: output
        ) { await recorder.record($0) }

        let events = await recorder.events
        let total = Int64(layers.map(\.count).reduce(0, +))
        guard case .addTotalSize(total)? = events.first else {
            Issue.record("expected a total of \(total) bytes first, got \(String(describing: events.first))")
            return
        }
        var sizes: [Int64] = []
        var items = 0
        for event in events.dropFirst() {
            switch event {
            case .addSize(let size): sizes.append(size)
            case .addItems(let count): items += count
            case .addTotalSize, .addTotalItems: Issue.record("unexpected \(event)")
            }
        }
        #expect(sizes.allSatisfy { $0 > 0 })
        #expect(sizes.count > layers.count, "progress should also move inside a layer")
        #expect(sizes.reduce(0, +) == total)
        #expect(items == files.count)

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(output.absolutePath()))
        for (path, data) in zip(["/a", "/b", "/c"], files) {
            #expect(try reader.readFile(at: FilePath(path)) == data)
        }
    }

    @Test func imageLayersAreNotReadAheadOfTheUnpack() async throws {
        let root = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let mediaType = MediaTypes.imageLayerGzip
        let layer = try makeLayer(files: ["/a": Data("hello".utf8)], mediaType: mediaType, in: root)
        let recorder = EventRecorder()
        await #expect(throws: (any Error).self) {
            _ = try await EXT4Unpacker(capacityInBytes: minDiskSize).unpack(
                makeImage(layers: [layer, layer.prefix(layer.count / 2)], mediaType: mediaType, in: root),
                for: Self.platform, at: root.appendingPathComponent("rootfs.ext4")
            ) { await recorder.record($0) }
        }

        // The first layer is unpacked before anything finds out that the second one is truncated.
        let items = await recorder.events.filter { $0.event == "add-items" }
        #expect(items.count == 1)
    }

    // MARK: - Helpers

    private static let platform = Platform(arch: "arm64", os: "linux")

    private actor EventRecorder {
        private(set) var events: [ProgressEvent] = []

        func record(_ events: [ProgressEvent]) {
            self.events += events
        }
    }

    /// The bytes of a layer that holds `files`.
    private func makeLayer(files: KeyValuePairs<String, Data>, mediaType: String, in root: URL) throws -> Data {
        let archive = root.appendingPathComponent(UUID().uuidString)
        let filter: Filter = mediaType == MediaTypes.imageLayerGzip ? .gzip : .none
        let writer = try ArchiveWriter(format: .paxRestricted, filter: filter, file: archive)
        for (path, data) in files {
            try writer.writeEntry(entry: .file(path: path, permissions: 0o644, size: Int64(data.count)), data: data)
        }
        try writer.finishEncoding()

        let layer = try Data(contentsOf: archive)
        return mediaType == MediaTypes.imageLayerZstd ? try zstdCompress(layer) : layer
    }

    private func zstdCompress(_ data: Data) throws -> Data {
        var compressed = Data(count: ZSTD_compressBound(data.count))
        let size = compressed.withUnsafeMutableBytes { output in
            data.withUnsafeBytes { input in
                ZSTD_compress(output.baseAddress, output.count, input.baseAddress, input.count, 1)
            }
        }
        try #require(ZSTD_isError(size) == 0)
        return compressed.prefix(size)
    }

    /// An image whose manifest for `platform` lists `layers`.
    private func makeImage(layers: [Data], mediaType: String, in root: URL) async throws -> Containerization.Image {
        let store = try LocalContentStore(path: root.appendingPathComponent("store"))
        var blobs: [String: Data] = [:]
        func add(_ blob: Data, mediaType: String, platform: Platform? = nil) -> Descriptor {
            let hex = SHA256.hash(data: blob).encoded
            blobs[hex] = blob
            return Descriptor(mediaType: mediaType, digest: "sha256:\(hex)", size: Int64(blob.count), platform: platform)
        }

        let layerDescriptors = layers.map { add($0, mediaType: mediaType) }
        let config = add(Data("{}".utf8), mediaType: MediaTypes.imageConfig)
        let manifest = try JSONEncoder().encode(Manifest(config: config, layers: layerDescriptors))
        let manifestDescriptor = add(manifest, mediaType: MediaTypes.imageManifest, platform: Self.platform)
        let index = add(try JSONEncoder().encode(Index(manifests: [manifestDescriptor])), mediaType: MediaTypes.index)
        let contents = blobs
        try await store.ingest { dir in
            for (hex, blob) in contents {
                try blob.write(to: dir.appendingPathComponent(hex))
            }
        }
        return Containerization.Image(description: .init(reference: "example.com/layers:latest", descriptor: index), contentStore: store)
    }

    private func verifyJournaled(at path: URL) throws {
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(path.absolutePath()))
        let sb = reader.superBlock
        #expect(sb.featureCompat & EXT4.CompatFeature.hasJournal.rawValue != 0, "COMPAT_HAS_JOURNAL not set")
        #expect(sb.journalInum == EXT4.JournalInode, "journalInum=\(sb.journalInum), expected \(EXT4.JournalInode)")
    }

    private func makeArchive() throws -> URL {
        let archiveURL = FileManager.default.uniqueTemporaryDirectory()
            .appendingPathComponent("ext4-unpacker-journal.tar", isDirectory: false)
        let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: archiveURL)
        try writer.writeEntry(entry: .dir(path: "/data", permissions: 0o755), data: nil)
        let payload = Data("hello".utf8)
        try writer.writeEntry(
            entry: .file(path: "/data/hello.txt", permissions: 0o644, size: Int64(payload.count)),
            data: payload)
        try writer.finishEncoding()
        return archiveURL
    }
}

extension ContainerizationArchive.WriteEntry {
    fileprivate static func dir(path: String, permissions: mode_t) -> WriteEntry {
        let entry = WriteEntry()
        entry.path = path
        entry.fileType = .directory
        entry.permissions = permissions
        return entry
    }

    fileprivate static func file(path: String, permissions: mode_t, size: Int64) -> WriteEntry {
        let entry = WriteEntry()
        entry.path = path
        entry.fileType = .regular
        entry.permissions = permissions
        entry.size = size
        return entry
    }
}
