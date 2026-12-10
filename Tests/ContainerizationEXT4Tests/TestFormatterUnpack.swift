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

// swiftlint:disable force_try static_over_final_class

#if os(macOS)
import ContainerizationArchive
import ContainerizationExtras
import Foundation
import Testing
import SystemPackage

@testable import ContainerizationEXT4

struct Tar2EXT4Test: ~Copyable {
    let fsPath = FilePath(
        FileManager.default.uniqueTemporaryDirectory()
            .appendingPathComponent("ext4.tar.img.delme", isDirectory: false))

    let xattrs: [String: Data] = [
        "foo.bar": Data([1, 2, 3]),
        "bar": Data([0, 0, 0]),
        "system.richacl.bar": Data([99, 1, 9, 1]),
        "foobar.user": Data([71, 2, 45]),
        "test.xattr.cap": Data([1, 32, 3]),
        "testing123": Data([12, 24, 45]),
        "sys.admin": Data([16, 23, 13]),
        "test.123": Data([15, 26, 54]),
        "extendedattribute.test": Data([15, 26, 54, 1, 2, 4, 6, 7, 7]),
    ]

    let layerDir: URL
    let layer1Path: URL
    let layer2Path: URL

    init() throws {
        // Compute paths before any throwing code to satisfy ~Copyable initialization rules.
        let layerDir = FileManager.default.uniqueTemporaryDirectory()
        let layer1Path = layerDir.appendingPathComponent("layer1.tar.gz", isDirectory: false)
        let layer2Path = layerDir.appendingPathComponent("layer2.tar.gz", isDirectory: false)
        self.layerDir = layerDir
        self.layer1Path = layer1Path
        self.layer2Path = layer2Path

        // create layer1
        let layer1Archiver = try ArchiveWriter(
            configuration: ArchiveWriterConfiguration(format: .paxRestricted, filter: .gzip))
        try layer1Archiver.open(file: layer1Path)
        // create 2 directories and fill them with files
        try layer1Archiver.writeEntry(entry: WriteEntry.dir(path: "/dir1", permissions: 0o755), data: nil)
        try layer1Archiver.writeEntry(entry: WriteEntry.file(path: "/dir1/file1", permissions: 0o644), data: nil)
        try layer1Archiver.writeEntry(entry: WriteEntry.dir(path: "/dir2", permissions: 0o755), data: nil)
        try layer1Archiver.writeEntry(entry: WriteEntry.file(path: "/dir2/file1", permissions: 0o644), data: nil)
        try layer1Archiver.finishEncoding()

        // create layer2
        let layer2Archiver = try ArchiveWriter(
            configuration: ArchiveWriterConfiguration(format: .paxRestricted, filter: .gzip))
        try layer2Archiver.open(file: layer2Path)
        // create 3 directories and fill them with files and whiteouts
        try layer2Archiver.writeEntry(entry: WriteEntry.dir(path: "/dir1", permissions: 0o755), data: nil)
        try layer2Archiver.writeEntry(
            entry: WriteEntry.file(path: "/dir1/.wh.file1", permissions: 0o644), data: nil)
        try layer2Archiver.writeEntry(entry: WriteEntry.dir(path: "/dir2", permissions: 0o755), data: nil)
        try layer2Archiver.writeEntry(
            entry: WriteEntry.file(path: "/dir2/.wh..wh..opq", permissions: 0o644), data: nil)
        try layer2Archiver.writeEntry(entry: WriteEntry.dir(path: "/dir3", permissions: 0o755), data: nil)
        try layer2Archiver.writeEntry(
            entry: WriteEntry.file(path: "/dir3/file1", permissions: 0o644, xattrs: xattrs), data: nil)
        try layer2Archiver.writeEntry(entry: WriteEntry.dir(path: "/dir4", permissions: 0o755), data: nil)
        try layer2Archiver.writeEntry(
            entry: WriteEntry.file(path: "/dir4/special_ÆÂ©", permissions: 0o644), data: nil)
        try layer2Archiver.writeEntry(
            entry: WriteEntry.link(path: "/dir4/specialcharacters", permissions: 0o644, target: "special_ÆÂ©"),
            data: nil)

        // a new layer overwriting over an existing layer
        try layer2Archiver.writeEntry(entry: WriteEntry.file(path: "/dir2/file1", permissions: 0o644), data: nil)
        try layer2Archiver.finishEncoding()
    }

    private func unpackLayers() async throws {
        let formatter = try EXT4.Formatter(fsPath)
        try await formatter.unpack(source: layer1Path)
        try await formatter.unpack(source: layer2Path)
        try formatter.close()
    }

    deinit {
        try? FileManager.default.removeItem(at: fsPath.url)
        try? FileManager.default.removeItem(at: layerDir)
    }

    @Test func testUnpackBasic() async throws {
        try await unpackLayers()
        let ext4 = try EXT4.EXT4Reader(blockDevice: fsPath)
        // just a directory
        let dir1Inode = try ext4.getInode(number: 12)
        #expect(dir1Inode.mode.isDir())
        // white out file /dir1/file1
        let dir1File1Inode = try ext4.getInode(number: 13)
        #expect(dir1File1Inode.dtime != 0)
        #expect(dir1File1Inode.linksCount == 0)  // deleted
        // white out dir /dir2
        let dir2Inode = try ext4.getInode(number: 14)
        #expect(dir2Inode.dtime == 0)
        #expect(dir2Inode.linksCount == 2)  // children deleted
        // new dir /dir3
        let dir3Inode = try ext4.getInode(number: 16)
        #expect(dir3Inode.mode.isDir())
        #expect(dir3Inode.linksCount == 2)
        // new file /dir3/file1
        let dir3File1Inode = try ext4.getInode(number: 17)
        #expect(dir3File1Inode.mode.isReg())
        #expect(dir3File1Inode.linksCount == 1)
        #expect(try ext4.getXattrsForInode(inode: dir3File1Inode) == xattrs)
        // overwritten dir /dir2
        let dir2OverwriteInode = try ext4.getInode(number: 18)
        #expect(dir2OverwriteInode.mode.isDir())
        #expect(dir2OverwriteInode.linksCount == 2)
        // /dir4/special_ÆÂ©
        let dir2File1OverwriteInode = try ext4.getInode(number: 19)
        #expect(dir2File1OverwriteInode.mode.isReg())
        #expect(dir2File1OverwriteInode.linksCount == 1)

        let specialFileInode = try ext4.getInode(number: 20)
        let bytes = Data(Mirror(reflecting: specialFileInode.block).children.compactMap { $0.value as? UInt8 })
        let targetString = try #require(String(data: bytes, encoding: .utf8), "Could not parse special file path")
        let specialFileTarget = FilePath(targetString)
        #expect(specialFileTarget.description.hasPrefix("special_ÆÂ©"))
    }
}

/// Collects progress events in a thread-safe manner.
private actor ProgressCollector {
    var events: [ProgressEvent] = []

    func append(_ newEvents: [ProgressEvent]) {
        events.append(contentsOf: newEvents)
    }

    func allEvents() -> [ProgressEvent] {
        events
    }
}

struct UnpackProgressTest {
    @Test func progressReportsAccurateSizes() async throws {
        // Create an archive with files of known sizes
        let tempDir = FileManager.default.uniqueTemporaryDirectory()
        let archivePath = tempDir.appendingPathComponent("test.tar.gz", isDirectory: false)
        let fsPath = FilePath(tempDir.appendingPathComponent("test.ext4.img", isDirectory: false))

        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        // Create test data with specific sizes
        let file1Data = Data(repeating: 0xAA, count: 1024)  // 1 KiB
        let file2Data = Data(repeating: 0xBB, count: 4096)  // 4 KiB
        let file3Data = Data(repeating: 0xCC, count: 512)  // 512 bytes
        let expectedTotalSize: Int64 = 1024 + 4096 + 512  // 5632 bytes

        // Build the archive
        let archiver = try ArchiveWriter(
            configuration: ArchiveWriterConfiguration(format: .paxRestricted, filter: .gzip))
        try archiver.open(file: archivePath)

        try archiver.writeEntry(entry: WriteEntry.dir(path: "/data", permissions: 0o755), data: nil)
        try archiver.writeEntry(
            entry: WriteEntry.file(path: "/data/file1.bin", permissions: 0o644, size: Int64(file1Data.count)),
            data: file1Data)
        try archiver.writeEntry(
            entry: WriteEntry.file(path: "/data/file2.bin", permissions: 0o644, size: Int64(file2Data.count)),
            data: file2Data)
        try archiver.writeEntry(
            entry: WriteEntry.file(path: "/data/file3.bin", permissions: 0o644, size: Int64(file3Data.count)),
            data: file3Data)
        // Include an empty file to verify it doesn't break size calculations
        try archiver.writeEntry(
            entry: WriteEntry.file(path: "/data/empty.bin", permissions: 0o644, size: 0),
            data: Data())
        try archiver.finishEncoding()

        // Set up progress collection
        let collector = ProgressCollector()
        let shouldPrintProgress = ProcessInfo.processInfo.environment["PRINT_UNPACK_PROGRESS"] == "1"
        let progressHandler: ProgressHandler = { events in
            if shouldPrintProgress {
                for event in events {
                    print("unpack-progress \(event.event): \(event.value)")
                }
            }
            await collector.append(events)
        }

        // Unpack with progress tracking
        let formatter = try EXT4.Formatter(fsPath)
        try await formatter.unpack(source: archivePath, progress: progressHandler)
        try formatter.close()

        // Analyze collected events
        let allEvents = await collector.allEvents()

        var reportedTotalSize: Int64 = 0
        var reportedTotalItems: Int = 0
        var cumulativeSize: Int64 = 0
        var itemCount: Int = 0

        for event in allEvents {
            switch event {
            case .addTotalSize(let value):
                reportedTotalSize += value
            case .addTotalItems(let value):
                reportedTotalItems += value
            case .addSize(let value):
                cumulativeSize += value
            case .addItems(let value):
                itemCount += value
            }
        }

        // Verify the progress contract
        let expectedTotalItems: Int = 5  // 1 dir + 4 files
        #expect(
            reportedTotalSize == expectedTotalSize,
            "Total size should be \(expectedTotalSize) bytes, got \(reportedTotalSize)")
        #expect(
            reportedTotalItems == expectedTotalItems,
            "Total items should be \(expectedTotalItems), got \(reportedTotalItems)")
        #expect(
            cumulativeSize == expectedTotalSize,
            "Cumulative size should equal total size (\(expectedTotalSize)), got \(cumulativeSize)")
        #expect(
            itemCount == expectedTotalItems,
            "Should have processed \(expectedTotalItems) entries (1 dir + 4 files), got \(itemCount)")

        // Verify incremental progress: we should get separate add-size events for each file
        let addSizeEvents = allEvents.compactMap { event -> Int64? in
            guard case .addSize(let value) = event else { return nil }
            return value
        }
        #expect(
            addSizeEvents.count == 4,
            "Should have 4 add-size events (one per file, including empty), got \(addSizeEvents.count)")

        // Verify individual file sizes were reported correctly
        let reportedSizes = addSizeEvents.sorted()
        #expect(
            reportedSizes == [0, 512, 1024, 4096],
            "Individual file sizes should be [0, 512, 1024, 4096], got \(reportedSizes)")

        // Verify event-by-event behavior expected by clients:
        // total remains stable and written bytes are monotonic as progress updates arrive.
        var runningTotal: Int64?
        var runningWritten: Int64 = 0
        var previousSnapshot: (written: Int64, total: Int64?)?
        var progressSnapshotCount = 0

        for event in allEvents {
            switch event {
            case .addTotalSize(let value):
                runningTotal = (runningTotal ?? 0) + value
            case .addSize(let value):
                runningWritten += value
                let currentSnapshot = (written: runningWritten, total: runningTotal)
                if let previousSnapshot {
                    #expect(
                        currentSnapshot.written >= previousSnapshot.written,
                        "Written bytes should be monotonic: \(currentSnapshot.written) < \(previousSnapshot.written)")
                    #expect(
                        currentSnapshot.total == previousSnapshot.total,
                        "Total bytes should remain stable across progress updates")
                }
                previousSnapshot = currentSnapshot
                progressSnapshotCount += 1
            default:
                break
            }
        }

        #expect(
            progressSnapshotCount == addSizeEvents.count,
            "Should produce one monotonic snapshot per add-size update")

        // Verify totals come before incremental events (first pass before second pass)
        let totalSizeIndex = try #require(
            allEvents.firstIndex(where: {
                guard case .addTotalSize = $0 else { return false }
                return true
            }),
            "add-total-size event should be present")
        let firstAddSizeIndex = try #require(
            allEvents.firstIndex(where: {
                guard case .addSize = $0 else { return false }
                return true
            }),
            "add-size event should be present")
        #expect(
            totalSizeIndex < firstAddSizeIndex,
            "add-total-size should be reported before add-size events")

        let totalItemsIndex = try #require(
            allEvents.firstIndex(where: {
                guard case .addTotalItems = $0 else { return false }
                return true
            }),
            "add-total-items event should be present")
        let firstAddItemsIndex = try #require(
            allEvents.firstIndex(where: {
                guard case .addItems = $0 else { return false }
                return true
            }),
            "add-items event should be present")
        #expect(
            totalItemsIndex < firstAddItemsIndex,
            "add-total-items should be reported before add-items events")
    }

    @Test func progressHandlerIsOptional() async throws {
        // Verify that unpacking works without a progress handler (existing behavior)
        let tempDir = FileManager.default.uniqueTemporaryDirectory()
        let archivePath = tempDir.appendingPathComponent("test.tar.gz", isDirectory: false)
        let fsPath = FilePath(tempDir.appendingPathComponent("test.ext4.img", isDirectory: false))

        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let archiver = try ArchiveWriter(
            configuration: ArchiveWriterConfiguration(format: .paxRestricted, filter: .gzip))
        try archiver.open(file: archivePath)
        try archiver.writeEntry(entry: WriteEntry.dir(path: "/test", permissions: 0o755), data: nil)
        let data = Data(repeating: 0x42, count: 100)
        try archiver.writeEntry(
            entry: WriteEntry.file(path: "/test/file.bin", permissions: 0o644, size: Int64(data.count)),
            data: data)
        try archiver.finishEncoding()

        // Unpack without progress handler - should not throw
        let formatter = try EXT4.Formatter(fsPath)
        try await formatter.unpack(source: archivePath)
        try formatter.close()

        // Verify the file was unpacked correctly
        let reader = try EXT4.EXT4Reader(blockDevice: fsPath)
        let children = try reader.children(of: EXT4.RootInode)
        let childNames = Set(children.map { $0.0 })
        #expect(childNames.contains("test"), "Directory 'test' should exist in unpacked filesystem")
    }

    @Test func unpackCreatesImplicitParentsForHardlink() async throws {
        // A hardlink whose parent dir has no explicit archive entry must unpack: the
        // missing parents are created implicitly instead of failing with "... not found".
        // This is the exact repro shape (e.g. Bazel rules_img runfiles trees).
        let tempDir = FileManager.default.uniqueTemporaryDirectory()
        let archivePath = tempDir.appendingPathComponent("hardlink.tar.gz", isDirectory: false)
        let fsPath = FilePath(tempDir.appendingPathComponent("hardlink.ext4.img", isDirectory: false))
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiver = try ArchiveWriter(
            configuration: ArchiveWriterConfiguration(format: .paxRestricted, filter: .gzip))
        try archiver.open(file: archivePath)
        // The hardlink target. /bin itself has no explicit dir entry either.
        let payload = Data("hello".utf8)
        try archiver.writeEntry(
            entry: WriteEntry.file(path: "/bin/app", permissions: 0o755, size: Int64(payload.count)),
            data: payload)
        // The parent dir /bin/app.runfiles/_main/app_ has no explicit archive entry.
        try archiver.writeEntry(
            entry: WriteEntry.hardlink(path: "/bin/app.runfiles/_main/app_/app", target: "/bin/app"),
            data: nil)
        try archiver.finishEncoding()

        let formatter = try EXT4.Formatter(fsPath)
        try await formatter.unpack(source: archivePath)  // must not throw notFound
        try formatter.close()

        let reader = try EXT4.EXT4Reader(blockDevice: fsPath)
        // Implicitly-created parent directories exist and are directories.
        #expect(try reader.stat("/bin/app.runfiles").inode.mode.isDir())
        #expect(try reader.stat("/bin/app.runfiles/_main").inode.mode.isDir())
        #expect(try reader.stat("/bin/app.runfiles/_main/app_").inode.mode.isDir())
        // Hardlink resolves to the target inode and bumps the link count to 2.
        let target = try reader.stat("/bin/app")
        let hardlink = try reader.stat("/bin/app.runfiles/_main/app_/app")
        #expect(hardlink.inodeNumber == target.inodeNumber)
        #expect(target.inode.linksCount == 2)
    }

    @Test func unpackCreatesImplicitParentsForSymlink() async throws {
        // A symlink whose parent dir has no explicit archive entry must unpack.
        let tempDir = FileManager.default.uniqueTemporaryDirectory()
        let archivePath = tempDir.appendingPathComponent("symlink.tar.gz", isDirectory: false)
        let fsPath = FilePath(tempDir.appendingPathComponent("symlink.ext4.img", isDirectory: false))
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiver = try ArchiveWriter(
            configuration: ArchiveWriterConfiguration(format: .paxRestricted, filter: .gzip))
        try archiver.open(file: archivePath)
        // The parent dir /etc/links has no explicit archive entry.
        try archiver.writeEntry(
            entry: WriteEntry.link(path: "/etc/links/cur", permissions: 0o777, target: "/bin/app"),
            data: nil)
        try archiver.finishEncoding()

        let formatter = try EXT4.Formatter(fsPath)
        try await formatter.unpack(source: archivePath)  // must not throw notFound
        try formatter.close()

        let reader = try EXT4.EXT4Reader(blockDevice: fsPath)
        #expect(try reader.stat("/etc/links").inode.mode.isDir())
        #expect(try reader.stat("/etc/links/cur", followSymlinks: false).inode.mode.isLink())
    }

    @Test func unpackCreatesImplicitParentsForRegularFile() async throws {
        // A regular file whose parent dir has no explicit archive entry must unpack.
        let tempDir = FileManager.default.uniqueTemporaryDirectory()
        let archivePath = tempDir.appendingPathComponent("file.tar.gz", isDirectory: false)
        let fsPath = FilePath(tempDir.appendingPathComponent("file.ext4.img", isDirectory: false))
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiver = try ArchiveWriter(
            configuration: ArchiveWriterConfiguration(format: .paxRestricted, filter: .gzip))
        try archiver.open(file: archivePath)
        // The parent dir /var/lib/data has no explicit archive entry.
        let payload = Data("world".utf8)
        try archiver.writeEntry(
            entry: WriteEntry.file(path: "/var/lib/data/file.txt", permissions: 0o644, size: Int64(payload.count)),
            data: payload)
        try archiver.finishEncoding()

        let formatter = try EXT4.Formatter(fsPath)
        try await formatter.unpack(source: archivePath)  // must not throw notFound
        try formatter.close()

        let reader = try EXT4.EXT4Reader(blockDevice: fsPath)
        #expect(try reader.stat("/var/lib/data").inode.mode.isDir())
        #expect(try reader.stat("/var/lib/data/file.txt").inode.mode.isReg())
        #expect(try reader.readFile(at: "/var/lib/data/file.txt") == payload)
    }

    @Test func unpackRejectsPathTraversalInEntryPath() async throws {
        let tempDir = FileManager.default.uniqueTemporaryDirectory()
        let archivePath = tempDir.appendingPathComponent("traversal.tar.gz", isDirectory: false)
        let fsPath = FilePath(tempDir.appendingPathComponent("traversal.ext4.img", isDirectory: false))
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiver = try ArchiveWriter(
            configuration: ArchiveWriterConfiguration(format: .paxRestricted, filter: .gzip))
        try archiver.open(file: archivePath)
        try archiver.writeEntry(
            entry: WriteEntry.file(path: "../../etc/passwd", permissions: 0o644), data: nil)
        try archiver.finishEncoding()

        let formatter = try EXT4.Formatter(fsPath)
        await #expect(throws: UnpackError.self) {
            try await formatter.unpack(source: archivePath)
        }
    }

    @Test func unpackRejectsPathTraversalInHardlinkTarget() async throws {
        let tempDir = FileManager.default.uniqueTemporaryDirectory()
        let archivePath = tempDir.appendingPathComponent("traversal-hardlink.tar.gz", isDirectory: false)
        let fsPath = FilePath(tempDir.appendingPathComponent("traversal-hardlink.ext4.img", isDirectory: false))
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiver = try ArchiveWriter(
            configuration: ArchiveWriterConfiguration(format: .paxRestricted, filter: .gzip))
        try archiver.open(file: archivePath)
        try archiver.writeEntry(
            entry: WriteEntry.hardlink(path: "/bin/app", target: "../../etc/shadow"), data: nil)
        try archiver.finishEncoding()

        let formatter = try EXT4.Formatter(fsPath)
        await #expect(throws: UnpackError.self) {
            try await formatter.unpack(source: archivePath)
        }
    }

    @Test func unpackToleratesLeadingDotSlashAndTrailingSlash() async throws {
        let tempDir = FileManager.default.uniqueTemporaryDirectory()
        let archivePath = tempDir.appendingPathComponent("stylistic.tar.gz", isDirectory: false)
        let fsPath = FilePath(tempDir.appendingPathComponent("stylistic.ext4.img", isDirectory: false))
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiver = try ArchiveWriter(
            configuration: ArchiveWriterConfiguration(format: .paxRestricted, filter: .gzip))
        try archiver.open(file: archivePath)
        try archiver.writeEntry(entry: WriteEntry.dir(path: "./etc/", permissions: 0o755), data: nil)
        try archiver.writeEntry(
            entry: WriteEntry.file(path: "./etc/hosts", permissions: 0o644), data: nil)
        try archiver.finishEncoding()

        let formatter = try EXT4.Formatter(fsPath)
        try await formatter.unpack(source: archivePath)  // must not throw
        try formatter.close()

        let reader = try EXT4.EXT4Reader(blockDevice: fsPath)
        #expect(try reader.stat("/etc").inode.mode.isDir())
        #expect(try reader.stat("/etc/hosts").inode.mode.isReg())
    }

    @Test func unpackResolvesHarmlessInternalDotDot() async throws {
        // "foo/../bar" never actually leaves the image root once resolved; it should
        // land at "/bar", not be rejected outright.
        let tempDir = FileManager.default.uniqueTemporaryDirectory()
        let archivePath = tempDir.appendingPathComponent("internal-dotdot.tar.gz", isDirectory: false)
        let fsPath = FilePath(tempDir.appendingPathComponent("internal-dotdot.ext4.img", isDirectory: false))
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiver = try ArchiveWriter(
            configuration: ArchiveWriterConfiguration(format: .paxRestricted, filter: .gzip))
        try archiver.open(file: archivePath)
        try archiver.writeEntry(
            entry: WriteEntry.file(path: "foo/../bar/baz", permissions: 0o644), data: nil)
        try archiver.finishEncoding()

        let formatter = try EXT4.Formatter(fsPath)
        try await formatter.unpack(source: archivePath)  // must not throw
        try formatter.close()

        let reader = try EXT4.EXT4Reader(blockDevice: fsPath)
        #expect(try reader.stat("/bar/baz").inode.mode.isReg())
        #expect(throws: (any Error).self) {
            try reader.stat("/foo")
        }
    }

    @Test func unpackRejectsDotDotEscapingBeyondPrefix() async throws {
        // "foo/../../etc/passwd" only has one real component to cancel against, so
        // the second ".." is a genuine attempt to escape above the image root.
        let tempDir = FileManager.default.uniqueTemporaryDirectory()
        let archivePath = tempDir.appendingPathComponent("escape-beyond-prefix.tar.gz", isDirectory: false)
        let fsPath = FilePath(tempDir.appendingPathComponent("escape-beyond-prefix.ext4.img", isDirectory: false))
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiver = try ArchiveWriter(
            configuration: ArchiveWriterConfiguration(format: .paxRestricted, filter: .gzip))
        try archiver.open(file: archivePath)
        try archiver.writeEntry(
            entry: WriteEntry.file(path: "foo/../../etc/passwd", permissions: 0o644), data: nil)
        try archiver.finishEncoding()

        let formatter = try EXT4.Formatter(fsPath)
        await #expect(throws: UnpackError.self) {
            try await formatter.unpack(source: archivePath)
        }
    }

    @Test func unpackRejectsAlreadyAbsoluteTraversal() async throws {
        // A leading "/" must not let lexical normalization silently clamp the escape away.
        let tempDir = FileManager.default.uniqueTemporaryDirectory()
        let archivePath = tempDir.appendingPathComponent("absolute-traversal.tar.gz", isDirectory: false)
        let fsPath = FilePath(tempDir.appendingPathComponent("absolute-traversal.ext4.img", isDirectory: false))
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiver = try ArchiveWriter(
            configuration: ArchiveWriterConfiguration(format: .paxRestricted, filter: .gzip))
        try archiver.open(file: archivePath)
        try archiver.writeEntry(
            entry: WriteEntry.file(path: "/../../etc/passwd", permissions: 0o644), data: nil)
        try archiver.finishEncoding()

        let formatter = try EXT4.Formatter(fsPath)
        await #expect(throws: UnpackError.self) {
            try await formatter.unpack(source: archivePath)
        }
    }
}

/// A later layer can change a path from a directory to a non-directory, or the reverse.
/// The new entry replaces the old one (OCI image-spec, "Changeset over existing files").
struct UnpackTypeChangeTest {
    private func unpack(_ layers: [(ArchiveWriter) throws -> Void]) async throws -> (EXT4.EXT4Reader, URL) {
        let tempDir = FileManager.default.uniqueTemporaryDirectory()
        let fsPath = FilePath(tempDir.appendingPathComponent("typechange.ext4.img", isDirectory: false))
        let formatter = try EXT4.Formatter(fsPath)
        for (index, writeLayer) in layers.enumerated() {
            let layerPath = tempDir.appendingPathComponent("layer\(index).tar.gz", isDirectory: false)
            let archiver = try ArchiveWriter(
                configuration: ArchiveWriterConfiguration(format: .paxRestricted, filter: .gzip))
            try archiver.open(file: layerPath)
            try writeLayer(archiver)
            try archiver.finishEncoding()
            try await formatter.unpack(source: layerPath)
        }
        try formatter.close()
        return (try EXT4.EXT4Reader(blockDevice: fsPath), tempDir)
    }

    @Test func unpackReplacesDirectoryWithFile() async throws {
        let payload = Data("hi".utf8)
        let (reader, tempDir) = try await unpack([
            { layer in
                try layer.writeEntry(entry: WriteEntry.dir(path: "/opt", permissions: 0o755), data: nil)
                try layer.writeEntry(entry: WriteEntry.dir(path: "/opt/tool", permissions: 0o755), data: nil)
                try layer.writeEntry(entry: WriteEntry.file(path: "/opt/tool/bin", permissions: 0o755), data: nil)
            },
            { layer in
                try layer.writeEntry(
                    entry: WriteEntry.file(path: "/opt/tool", permissions: 0o644, size: Int64(payload.count)),
                    data: payload)
            },
        ])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        #expect(try reader.stat("/opt/tool").inode.mode.isReg())
        #expect(try reader.readFile(at: "/opt/tool") == payload)
        #expect(!reader.exists("/opt/tool/bin"))
        // /opt lost its subdirectory, so it's back to two links.
        #expect(try reader.stat("/opt").inode.linksCount == 2)
    }

    @Test func unpackReplacesFileWithDirectory() async throws {
        let (reader, tempDir) = try await unpack([
            { layer in
                try layer.writeEntry(entry: WriteEntry.dir(path: "/etc", permissions: 0o755), data: nil)
                try layer.writeEntry(entry: WriteEntry.file(path: "/etc/conf", permissions: 0o644), data: nil)
            },
            { layer in
                try layer.writeEntry(entry: WriteEntry.dir(path: "/etc/conf", permissions: 0o755), data: nil)
                try layer.writeEntry(entry: WriteEntry.file(path: "/etc/conf/a", permissions: 0o644), data: nil)
            },
        ])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let conf = try reader.stat("/etc/conf").inode
        #expect(conf.mode.isDir())
        #expect(conf.linksCount == 2)
        #expect(try reader.listDirectory("/etc/conf").contains("a"))
        // /etc gained a subdirectory.
        #expect(try reader.stat("/etc").inode.linksCount == 3)
    }

    @Test func unpackReplacesSymlinkWithDirectory() async throws {
        let (reader, tempDir) = try await unpack([
            { layer in
                try layer.writeEntry(entry: WriteEntry.dir(path: "/usr", permissions: 0o755), data: nil)
                try layer.writeEntry(entry: WriteEntry.dir(path: "/usr/lib", permissions: 0o755), data: nil)
                try layer.writeEntry(
                    entry: WriteEntry.link(path: "/lib", permissions: 0o777, target: "usr/lib"), data: nil)
            },
            { layer in
                try layer.writeEntry(entry: WriteEntry.dir(path: "/lib", permissions: 0o755), data: nil)
                try layer.writeEntry(entry: WriteEntry.file(path: "/lib/libfoo.so", permissions: 0o644), data: nil)
            },
        ])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let lib = try reader.stat("/lib", followSymlinks: false).inode
        #expect(lib.mode.isDir())
        #expect(!lib.mode.isLink())
        #expect(lib.linksCount == 2)
        #expect(try reader.listDirectory("/lib").contains("libfoo.so"))
        #expect(try reader.listDirectory("/usr/lib").isEmpty)
    }

    @Test func unpackReplacesHardlinkWithDirectory() async throws {
        let payload = Data("hello".utf8)
        let (reader, tempDir) = try await unpack([
            { layer in
                try layer.writeEntry(
                    entry: WriteEntry.file(path: "/a", permissions: 0o644, size: Int64(payload.count)),
                    data: payload)
                try layer.writeEntry(entry: WriteEntry.hardlink(path: "/b", target: "/a"), data: nil)
            },
            { layer in
                try layer.writeEntry(entry: WriteEntry.dir(path: "/b", permissions: 0o755), data: nil)
            },
        ])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        #expect(try reader.stat("/b").inode.mode.isDir())
        // The other name keeps the file and its contents, now with one link.
        let a = try reader.stat("/a").inode
        #expect(a.mode.isReg())
        #expect(a.linksCount == 1)
        #expect(try reader.readFile(at: "/a") == payload)
    }
}

extension ContainerizationArchive.WriteEntry {
    static func dir(path: String, permissions: UInt16) -> WriteEntry {
        let entry = WriteEntry()
        entry.path = path
        entry.fileType = .directory
        entry.permissions = permissions
        return entry
    }

    static func file(path: String, permissions: UInt16, size: Int64? = nil, xattrs: [String: Data]? = nil) -> WriteEntry {
        let entry = WriteEntry()
        entry.path = path
        entry.fileType = .regular
        entry.permissions = permissions
        entry.size = size
        if let xattrs {
            entry.xattrs = xattrs
        }
        return entry
    }

    static func link(path: String, permissions: UInt16, target: String) -> WriteEntry {
        let entry = WriteEntry()
        entry.path = path
        entry.fileType = .symbolicLink
        entry.symlinkTarget = target
        return entry
    }

    static func hardlink(path: String, target: String) -> WriteEntry {
        let entry = WriteEntry()
        entry.path = path
        entry.fileType = .regular
        entry.hardlink = target
        return entry
    }
}

extension EXT4.EXT4Reader {
    fileprivate func getXattrsForInode(inode: EXT4.Inode) throws -> [String: Data] {
        var attributes: [EXT4.ExtendedAttribute] = []
        let buffer: [UInt8] = EXT4.tupleToArray(inode.inlineXattrs)
        try attributes.append(contentsOf: Self.readInlineExtendedAttributes(from: buffer))
        let block = inode.xattrBlockLow
        try self.seek(block: block)
        let buf = try self.handle.read(upToCount: Int(self.blockSize))!
        try attributes.append(contentsOf: Self.readBlockExtendedAttributes(from: [UInt8](buf)))
        var xattrs: [String: Data] = [:]
        for attribute in attributes {
            guard attribute.fullName != "system.data" else {
                continue
            }
            xattrs[attribute.fullName] = Data(attribute.value)
        }
        return xattrs
    }
}
#endif
