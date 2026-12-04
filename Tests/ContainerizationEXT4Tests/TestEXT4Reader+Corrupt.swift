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
}
