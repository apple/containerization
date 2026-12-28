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

import Foundation
import SystemPackage
import Testing

@testable import ContainerizationEXT4

/// Tests that `EXT4Reader` rejects a corrupt or hostile image with an error instead of trapping.
///
/// The root filesystem of a container is written by the guest, so the host treats every field in it as untrusted.
@Suite
struct EXT4ReaderCorruptImageTests {
    /// Builds a small image with one file in it and returns its URL.
    private func makeImage() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ext4-corrupt-\(UUID().uuidString).img")
        let formatter = try EXT4.Formatter(FilePath(url.path), minDiskSize: 4 * 1024 * 1024)
        let stream = InputStream(data: Data("hello\n".utf8))
        stream.open()
        defer { stream.close() }
        try formatter.create(path: FilePath("/hello"), mode: EXT4.Inode.Mode(.S_IFREG, 0o644), buf: stream)
        try formatter.close()
        return url
    }

    /// Overwrites bytes of the image at an absolute offset.
    private func patch(_ url: URL, at offset: UInt64, with bytes: [UInt8]) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: Data(bytes))
    }

    /// Little-endian bytes of an integer.
    private func le<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    /// An extent header with the given depth and number of entries.
    private func extentHeader(entries: UInt16, depth: UInt16) -> [UInt8] {
        le(EXT4.ExtentHeaderMagic) + le(entries) + le(UInt16(4)) + le(depth) + le(UInt32(0))
    }

    /// An extent leaf that starts at `start` and is `length` blocks long.
    private func extentLeaf(start: UInt32, length: UInt16) -> [UInt8] {
        le(UInt32(0)) + le(length) + le(UInt16(0)) + le(start)
    }

    /// An extent index that points at `leafBlock`.
    private func extentIndex(leafBlock: UInt32) -> [UInt8] {
        le(UInt32(0)) + le(leafBlock) + le(UInt16(0)) + le(UInt16(0))
    }

    /// Returns where the inode of `/hello` is stored in the image, the block that holds its data and the block size.
    private func locateHello(in url: URL) throws -> (inodeOffset: UInt64, dataBlock: UInt32, blockSize: UInt64) {
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        let (number, _) = try reader.stat(FilePath("/hello"))
        let group = try reader.getGroupDescriptor(0)
        let table = UInt64(group.inodeTableLow) * reader.blockSize
        let offset = table + UInt64(number - 1) * UInt64(reader.superBlock.inodeSize)
        let extents = try #require(try reader.getExtents(inode: number))
        return (offset, try #require(extents.first).start, reader.blockSize)
    }

    /// Returns the file offset of the first block of the root directory.
    private func rootDirectoryBlock(in url: URL) throws -> UInt64 {
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        let (rootNumber, _) = try reader.stat(FilePath("/"))
        let extents = try #require(try reader.getExtents(inode: rootNumber))
        return UInt64(try #require(extents.first).start) * reader.blockSize
    }

    @Test
    func rejectsZeroInodesPerGroup() throws {
        let url = try makeImage()
        defer { try? FileManager.default.removeItem(at: url) }

        let field = try #require(MemoryLayout<EXT4.SuperBlock>.offset(of: \.inodesPerGroup))
        try patch(url, at: EXT4.SuperBlockOffset + UInt64(field), with: [0, 0, 0, 0])

        #expect(throws: EXT4.Error.invalidSuperBlock) {
            _ = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        }
    }

    @Test
    func rejectsExtentThatOverflowsBlockNumber() throws {
        let url = try makeImage()
        defer { try? FileManager.default.removeItem(at: url) }

        let (inodeOffset, _, _) = try locateHello(in: url)
        let field = try #require(MemoryLayout<EXT4.Inode>.offset(of: \.block))
        let extents = extentHeader(entries: 1, depth: 0) + extentLeaf(start: UInt32.max - 15, length: 100)
        try patch(url, at: inodeOffset + UInt64(field), with: extents)

        #expect(throws: EXT4.Error.invalidExtents) {
            _ = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        }
    }

    @Test
    func rejectsIndexedExtentThatOverflowsBlockNumber() throws {
        let url = try makeImage()
        defer { try? FileManager.default.removeItem(at: url) }

        let (inodeOffset, dataBlock, blockSize) = try locateHello(in: url)
        let field = try #require(MemoryLayout<EXT4.Inode>.offset(of: \.block))
        let index = le(UInt32(0)) + le(dataBlock) + le(UInt16(0)) + le(UInt16(0))
        try patch(url, at: inodeOffset + UInt64(field), with: extentHeader(entries: 1, depth: 1) + index)
        let leaf = extentHeader(entries: 1, depth: 0) + extentLeaf(start: UInt32.max - 15, length: 100)
        try patch(url, at: UInt64(dataBlock) * blockSize, with: leaf)

        #expect(throws: EXT4.Error.invalidExtents) {
            _ = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        }
    }

    @Test
    func exportRejectsSizeThatDoesNotFitInt64() throws {
        let url = try makeImage()
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent("ext4-corrupt-\(UUID().uuidString).tar")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: archive)
        }

        let (inodeOffset, _, _) = try locateHello(in: url)
        let field = try #require(MemoryLayout<EXT4.Inode>.offset(of: \.sizeHigh))
        try patch(url, at: inodeOffset + UInt64(field), with: le(UInt32(0x8000_0000)))

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        #expect(throws: EXT4.Error.couldNotReadInode(try reader.stat(FilePath("/hello")).inodeNumber)) {
            try reader.export(archive: FilePath(archive.path))
        }
    }

    // MARK: - Reproductions for crashes not covered by the earlier tests

    /// Returns the file offset of the first block of the root directory, and the offset of the directory entry named `name` in it.
    private func rootDirectoryEntry(in url: URL, named name: String) throws -> (block: UInt64, entry: UInt64) {
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        let (rootNumber, _) = try reader.stat(FilePath("/"))
        let extents = try #require(try reader.getExtents(inode: rootNumber))
        let block = UInt64(try #require(extents.first).start) * reader.blockSize
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: block)
        let data = try #require(try handle.read(upToCount: Int(reader.blockSize)))
        var offset = 0
        while offset + 8 <= data.count {
            let recordLength = Int(data[offset + 4]) | Int(data[offset + 5]) << 8
            let nameLength = Int(data[offset + 6])
            if recordLength < 8 { break }
            if String(decoding: data[(offset + 8)..<(offset + 8 + nameLength)], as: UTF8.self) == name {
                return (block, block + UInt64(offset))
            }
            offset += recordLength
        }
        throw EXT4.Error.notFound(name)
    }

    private func exportArchive() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ext4-corrupt-\(UUID().uuidString).tar")
    }

    @Test
    func exportHandlesDirectoryEntryThatPointsAtTheRoot() throws {
        let url = try makeImage()
        let archive = exportArchive()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: archive)
        }

        let (_, entry) = try rootDirectoryEntry(in: url, named: "hello")
        try patch(url, at: entry, with: le(UInt32(EXT4.RootInode)))

        // Either result is acceptable. It must return, and must not trap.
        _ = try? EXT4.EXT4Reader(blockDevice: FilePath(url.path)).export(archive: FilePath(archive.path))
    }

    @Test
    func rejectsInodeSizeThatIsNotAPowerOfTwo() throws {
        let url = try makeImage()
        defer { try? FileManager.default.removeItem(at: url) }
        let bs = try EXT4.EXT4Reader(blockDevice: FilePath(url.path)).blockSize
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! UInt64
        let field = try #require(MemoryLayout<EXT4.SuperBlock>.offset(of: \.inodeSize))
        // inodeSize = blockSize - 100
        try patch(url, at: EXT4.SuperBlockOffset + UInt64(field), with: le(UInt16(bs - 100)))
        // group 0 inodeTableLow -> last block, so the root inode read would return only 100 bytes
        try patch(url, at: bs + 8, with: le(UInt32(size / bs - 1)))

        #expect(throws: EXT4.Error.invalidSuperBlock) {
            _ = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        }
    }

    @Test
    func rejectsOversizedLogBlockSize() throws {
        let url = try makeImage()
        defer { try? FileManager.default.removeItem(at: url) }
        let field = try #require(MemoryLayout<EXT4.SuperBlock>.offset(of: \.logBlockSize))
        try patch(url, at: EXT4.SuperBlockOffset + UInt64(field), with: le(UInt32(32)))

        #expect(throws: EXT4.Error.invalidSuperBlock) {
            _ = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        }
    }

    @Test
    func shortInodeReadThrows() throws {
        let url = try makeImage()
        defer { try? FileManager.default.removeItem(at: url) }
        let bs = try EXT4.EXT4Reader(blockDevice: FilePath(url.path)).blockSize
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! UInt64
        let field = try #require(MemoryLayout<EXT4.SuperBlock>.offset(of: \.inodeSize))
        // A valid inode size, with the inode table in the last block.
        try patch(url, at: EXT4.SuperBlockOffset + UInt64(field), with: le(UInt16(128)))
        let lastBlock = size / bs - 1
        try patch(url, at: bs + 8, with: le(UInt32(lastBlock)))
        // The root inode is the second entry, so it starts 128 bytes into the table. Cut the image 100 bytes into it.
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: lastBlock * bs + 128 + 100)

        #expect(throws: EXT4.Error.couldNotReadInode(EXT4.RootInode)) {
            _ = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        }
    }

    @Test
    func shortGroupDescriptorReadThrows() throws {
        let url = try makeImage()
        defer { try? FileManager.default.removeItem(at: url) }
        let bs = try EXT4.EXT4Reader(blockDevice: FilePath(url.path)).blockSize
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        // Keep the superblock, and cut the image 10 bytes into the group descriptor table.
        try handle.truncate(atOffset: bs + 10)

        #expect(throws: EXT4.Error.couldNotReadGroup(0)) {
            _ = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        }
    }

    @Test
    func shortSuperBlockReadThrows() throws {
        let url = try makeImage()
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: EXT4.SuperBlockOffset + 100)

        #expect {
            _ = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        } throws: { error in
            if case EXT4.Error.couldNotReadSuperBlock = error { return true }
            return false
        }
    }

    @Test
    func rejectsMoreExtentsThanFitInTheInode() throws {
        let url = try makeImage()
        defer { try? FileManager.default.removeItem(at: url) }

        // An inode holds a 12-byte header and room for four 12-byte entries.
        let (inodeOffset, _, _) = try locateHello(in: url)
        let field = try #require(MemoryLayout<EXT4.Inode>.offset(of: \.block))
        try patch(url, at: inodeOffset + UInt64(field), with: extentHeader(entries: 5, depth: 0))

        #expect(throws: EXT4.Error.invalidExtents) {
            _ = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        }
    }

    @Test
    func rejectsMoreExtentIndicesThanFitInTheInode() throws {
        let url = try makeImage()
        defer { try? FileManager.default.removeItem(at: url) }

        // Four valid indices that point at an empty leaf block, and a header that claims five.
        let (inodeOffset, dataBlock, blockSize) = try locateHello(in: url)
        let field = try #require(MemoryLayout<EXT4.Inode>.offset(of: \.block))
        let indices = (0..<4).flatMap { _ in extentIndex(leafBlock: dataBlock) }
        try patch(url, at: inodeOffset + UInt64(field), with: extentHeader(entries: 5, depth: 1) + indices)
        try patch(url, at: UInt64(dataBlock) * blockSize, with: extentHeader(entries: 0, depth: 0))

        #expect(throws: EXT4.Error.invalidExtents) {
            _ = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        }
    }

    @Test
    func rejectsMoreLeafExtentsThanFitInTheBlock() throws {
        let url = try makeImage()
        defer { try? FileManager.default.removeItem(at: url) }

        // One valid index that points at a leaf block whose header claims more entries than the block can hold.
        let (inodeOffset, dataBlock, blockSize) = try locateHello(in: url)
        let field = try #require(MemoryLayout<EXT4.Inode>.offset(of: \.block))
        try patch(url, at: inodeOffset + UInt64(field), with: extentHeader(entries: 1, depth: 1) + extentIndex(leafBlock: dataBlock))
        let entries = UInt16((blockSize - 12) / 12) + 1
        try patch(url, at: UInt64(dataBlock) * blockSize, with: extentHeader(entries: entries, depth: 0))

        #expect(throws: EXT4.Error.invalidExtents) {
            _ = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        }
    }

    @Test
    func rejectsDirectoryEntryThatEndsInsideTheNextEntryHeader() throws {
        let url = try makeImage()
        defer { try? FileManager.default.removeItem(at: url) }

        // The first entry is long enough that the next one would start four bytes before the end of the block.
        let block = try rootDirectoryBlock(in: url)
        let blockSize = try EXT4.EXT4Reader(blockDevice: FilePath(url.path)).blockSize
        try patch(url, at: block + 4, with: le(UInt16(blockSize - 4)))

        #expect(throws: EXT4.Error.couldNotReadBlock(UInt32(block / blockSize))) {
            _ = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        }
    }

    @Test
    func rejectsDirectoryEntryNameThatRunsPastTheBlock() throws {
        let url = try makeImage()
        defer { try? FileManager.default.removeItem(at: url) }

        // The first entry ends 12 bytes before the end of the block. The entry that starts there claims a 255-byte name.
        let block = try rootDirectoryBlock(in: url)
        let blockSize = try EXT4.EXT4Reader(blockDevice: FilePath(url.path)).blockSize
        try patch(url, at: block + 4, with: le(UInt16(blockSize - 12)))
        let last: [UInt8] = le(UInt32(EXT4.RootInode)) + le(UInt16(12)) + [255, 1]
        try patch(url, at: block + blockSize - 12, with: last)

        #expect(throws: EXT4.Error.couldNotReadBlock(UInt32(block / blockSize))) {
            _ = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        }
    }

    @Test
    func exportRejectsXattrBlockThatEndsInsideItsHeader() throws {
        let url = try makeImage()
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent("ext4-corrupt-\(UUID().uuidString).tar")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: archive)
        }

        // Point the xattr block at the first block past the end of the image, and end the image 2 bytes into that block.
        // The read of the block returns 2 bytes, which is too short to hold the xattr header.
        let (inodeOffset, _, blockSize) = try locateHello(in: url)
        let size = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64)
        let field = try #require(MemoryLayout<EXT4.Inode>.offset(of: \.xattrBlockLow))
        try patch(url, at: inodeOffset + UInt64(field), with: le(UInt32(size / blockSize)))
        try patch(url, at: size, with: [0xAA, 0xBB])

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        #expect(throws: EXT4.FileXattrsState.Error.self) {
            try reader.export(archive: FilePath(archive.path))
        }
    }

    @Test(arguments: [0, 1, 3])
    func inlineExtendedAttributesRejectShortBuffer(count: Int) {
        let buffer = [UInt8](repeating: 0, count: count)
        #expect(throws: EXT4.FileXattrsState.Error.self) {
            _ = try EXT4.EXT4Reader.readInlineExtendedAttributes(from: buffer)
        }
    }

    @Test(arguments: [0, 1, 3])
    func blockExtendedAttributesRejectShortBuffer(count: Int) {
        let buffer = [UInt8](repeating: 0, count: count)
        #expect(throws: EXT4.FileXattrsState.Error.self) {
            _ = try EXT4.EXT4Reader.readBlockExtendedAttributes(from: buffer)
        }
    }
}
