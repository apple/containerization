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

/// Tests that the size of an extended attribute name is counted in bytes, not in characters.
///
/// A name comes from an image layer, so the formatter can't assume that one character is one byte.
/// A carriage return followed by a line feed is a single `Character` but two bytes.
struct TestEXT4ExtendedAttributeNameSize {
    private func makeFile(name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ext4-xattr-\(UUID().uuidString).img")
        let formatter = try EXT4.Formatter(FilePath(url.path), minDiskSize: 4 * 1024 * 1024)
        try formatter.create(path: FilePath("/f"), mode: EXT4.Inode.Mode(.S_IFREG, 0o644), xattrs: [name: Data()])
        try formatter.close()
        return url
    }

    @Test
    func entrySizeCountsBytes() throws {
        let attribute = try EXT4.ExtendedAttribute(name: "user." + String(repeating: "\r\n", count: 40), value: [])
        // 80 bytes of name, rounded up to a multiple of four, plus the 16-byte entry header.
        #expect(attribute.sizeEntry == 96)
    }

    @Test
    func namesOfCharactersThatAreMultipleBytesDoNotOverflowTheInlineBuffer() throws {
        // As characters the name takes 40 of the 92 usable inline bytes, but as bytes it needs 96.
        let url = try makeFile(name: "user." + String(repeating: "\r\n", count: 40))
        defer { try? FileManager.default.removeItem(at: url) }

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        let (_, inode) = try reader.stat(FilePath("/f"))
        #expect(inode.xattrBlockLow != 0)
    }

    @Test
    func writingIntoABufferThatIsTooSmallThrows() throws {
        var state = EXT4.FileXattrsState(inode: 1, inodeXattrCapacity: EXT4.InodeExtraSize, blockCapacity: 4096)
        try state.add(EXT4.ExtendedAttribute(name: "user.name", value: []))
        #expect(!state.inlineAttributes.isEmpty)

        var buffer = [UInt8](repeating: 0, count: 16)
        #expect(throws: EXT4.FileXattrsState.Error.self) {
            try state.writeInlineAttributes(buffer: &buffer)
        }
    }

    @Test
    func blockEntriesAreOrderedByNameLengthInBytes() throws {
        var state = EXT4.FileXattrsState(inode: 1, inodeXattrCapacity: EXT4.InodeExtraSize, blockCapacity: 4096)
        // Both names are two characters long, but "a\r\n" is three bytes and "bb" is two.
        let value = [UInt8](repeating: 0x41, count: 200)
        try state.add(EXT4.ExtendedAttribute(name: "user.a\r\n", value: value))
        try state.add(EXT4.ExtendedAttribute(name: "user.bb", value: value))
        #expect(state.blockAttributes.count == 2)

        var buffer = [UInt8](repeating: 0, count: 4096)
        try state.writeBlockAttributes(buffer: &buffer)
        let names = try EXT4.FileXattrsState.read(buffer: buffer, start: 32, offset: 0).map { String(decoding: $0.name.rawValue, as: UTF8.self) }

        #expect(names == ["bb", "a\r\n"])
    }
}
