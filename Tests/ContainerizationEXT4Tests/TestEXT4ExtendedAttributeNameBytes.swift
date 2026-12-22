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
import Testing

@testable import ContainerizationEXT4

/// Tests that an extended attribute name is kept and handled as bytes, not as `String` characters.
///
/// A name comes from an image layer. A carriage return followed by a line feed is a single `Character` but two bytes.
struct TestEXT4ExtendedAttributeNameBytes {
    @Test
    func theNameIsStoredAsBytesWithoutItsPrefix() throws {
        let attribute = try EXT4.ExtendedAttribute(name: "user.a\r\n", value: [])
        #expect(attribute.index == 1)
        #expect(attribute.name.rawValue == [0x61, 0x0d, 0x0a])
        #expect(attribute.name.length == 3)
        #expect(attribute.fullName == "user.a\r\n")
    }

    @Test
    func aCombiningCharacterAfterThePrefixDoesNotHideIt() {
        // "." followed by U+0301 is a single character, so a character-based prefix match would not see "user.".
        let compressed = EXT4.ExtendedAttribute.compressName("user.\u{301}x")
        #expect(compressed.id == 1)
        #expect(compressed.str == "\u{301}x")
    }

    @Test
    func aNameIsValidatedWhenItIsCreated() {
        #expect(EXT4.ExtendedAttribute.Name(rawValue: Array("a".utf8)) != nil)
        #expect(EXT4.ExtendedAttribute.Name(rawValue: [UInt8](repeating: 0x61, count: 255)) != nil)
        #expect(EXT4.ExtendedAttribute.Name(rawValue: []) != nil)
        #expect(EXT4.ExtendedAttribute.Name(rawValue: [UInt8](repeating: 0x61, count: 256)) == nil)
        #expect(EXT4.ExtendedAttribute.Name(rawValue: Array("caf\u{e9}".utf8)) == nil)
        #expect(throws: EXT4.FileXattrsState.Error.self) {
            _ = try EXT4.ExtendedAttribute(name: "user.caf\u{e9}", value: [UInt8](repeating: 1, count: 200))
        }
    }

    @Test
    func aHeaderWithoutEntriesReadsAsNoAttributes() throws {
        var buffer = [UInt8](repeating: 0, count: Int(EXT4.InodeExtraSize))
        var index = 0
        withUnsafeLittleEndianBytes(of: EXT4.XAttrHeaderMagic) { bytes in
            for byte in bytes {
                buffer[index] = byte
                index += 1
            }
        }
        #expect(try EXT4.EXT4Reader.readInlineExtendedAttributes(from: buffer).isEmpty)
    }
}
