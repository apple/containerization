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

import Testing

@testable import ContainerizationEXT4

/// Tests that loading a fixed-size structure from a buffer that is too short traps instead of reading past the buffer.
///
/// `UnsafeRawBufferPointer.load(as:)` checks the length only in debug builds, so `loadLittleEndian` checks it itself.
@Suite
struct EXT4LittleEndianTests {
    @Test
    func loadsExactSize() {
        let bytes: [UInt8] = [0x04, 0x03, 0x02, 0x01]
        #expect(bytes.withUnsafeBytes { $0.loadLittleEndian(as: UInt32.self) } == 0x0102_0304)
    }

    @Test
    func ignoresBytesPastTheSize() {
        let bytes: [UInt8] = [0x04, 0x03, 0x02, 0x01, 0xFF, 0xFF, 0xFF, 0xFF]
        #expect(bytes.withUnsafeBytes { $0.loadLittleEndian(as: UInt32.self) } == 0x0102_0304)
    }

    @Test
    func loadsStructureOfExactSize() {
        let bytes = [UInt8](repeating: 0, count: MemoryLayout<EXT4.SuperBlock>.size)
        _ = bytes.withUnsafeBytes { $0.loadLittleEndian(as: EXT4.SuperBlock.self) }
    }

    @Test(arguments: [0, 1, 2, 3])
    func trapsOnShortBuffer(count: Int) async {
        await #expect(processExitsWith: .failure) { [count] in
            let bytes = [UInt8](repeating: 0xAA, count: count)
            _ = bytes.withUnsafeBytes { $0.loadLittleEndian(as: UInt32.self) }
        }
    }

    @Test
    func trapsOnStructureOneByteShort() async {
        await #expect(processExitsWith: .failure) {
            let bytes = [UInt8](repeating: 0, count: MemoryLayout<EXT4.Inode>.size - 1)
            _ = bytes.withUnsafeBytes { $0.loadLittleEndian(as: EXT4.Inode.self) }
        }
    }
}
