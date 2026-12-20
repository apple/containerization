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

import ContainerizationExtras
import Testing

@testable import Containerization

@Suite("ContainerStorage and MachineStorage")
struct ContainerStorageTests {

    @Test func containerStorageAllWalksRolesInOrder() {
        let withWritable = ContainerStorage(
            rootfs: "root",
            writableLayer: "upper",
            mounts: ["m1", "m2"]
        )
        #expect(withWritable.all == ["root", "upper", "m1", "m2"])

        let withoutWritable = ContainerStorage(
            rootfs: "root",
            mounts: ["m1", "m2"]
        )
        #expect(withoutWritable.all == ["root", "m1", "m2"])
    }

    @Test func containerStorageMapPreservesRolesAndOrder() {
        let storage = ContainerStorage(
            rootfs: "root",
            writableLayer: "upper",
            mounts: ["m1", "m2"]
        )
        var order: [String] = []
        let mapped = storage.map { value -> String in
            order.append(value)
            return "\(order.count):\(value)"
        }

        #expect(order == ["root", "upper", "m1", "m2"])
        #expect(mapped.rootfs == "1:root")
        #expect(mapped.writableLayer == "2:upper")
        #expect(mapped.mounts == ["3:m1", "4:m2"])
    }

    @Test func machineStorageOrderedSortsContainersThenVolumes() {
        let storage = MachineStorage(
            containers: [
                "c2": ContainerStorage(rootfs: "c2-root", mounts: ["c2-m1"]),
                "c1": ContainerStorage(rootfs: "c1-root", writableLayer: "c1-rw", mounts: ["c1-m1", "c1-m2"]),
            ],
            volumes: [
                "v2": "vol-2",
                "v1": "vol-1",
            ]
        )

        #expect(storage.ordered == ["c1-root", "c1-rw", "c1-m1", "c1-m2", "c2-root", "c2-m1", "vol-1", "vol-2"])
    }

    @Test func machineStorageMapMatchesOrderedTraversal() {
        let storage = MachineStorage(
            containers: [
                "b": ContainerStorage(rootfs: "b-root", mounts: ["b-m1"]),
                "a": ContainerStorage(rootfs: "a-root", writableLayer: "a-rw", mounts: ["a-m1"]),
            ],
            volumes: [
                "zeta": "v-zeta",
                "alpha": "v-alpha",
            ]
        )

        var seen: [String] = []
        let mapped = storage.map { value -> Int in
            seen.append(value)
            return seen.count
        }

        #expect(seen == storage.ordered)
        #expect(mapped.containers["a"]?.rootfs == 1)
        #expect(mapped.containers["a"]?.writableLayer == 2)
        #expect(mapped.containers["a"]?.mounts == [3])
        #expect(mapped.containers["b"]?.rootfs == 4)
        #expect(mapped.containers["b"]?.mounts == [5])
        #expect(mapped.volumes["alpha"] == 6)
        #expect(mapped.volumes["zeta"] == 7)
    }

    #if os(macOS)
    @Test func vzMountAttachmentsFollowOrderedDeviceAllocation() throws {
        var config = VZVirtualMachineInstance.Configuration()
        config.initialFilesystem = .block(format: "ext4", source: "/init.ext4", destination: "/")
        config.storage = MachineMounts(
            containers: [
                "c2": ContainerMounts(
                    rootfs: .block(format: "ext4", source: "/c2-root.ext4", destination: "/"),
                    mounts: [.block(format: "ext4", source: "/c2-data.ext4", destination: "/data")]
                ),
                "c1": ContainerMounts(
                    rootfs: .block(format: "ext4", source: "/c1-root.ext4", destination: "/"),
                    writableLayer: .block(format: "ext4", source: "/c1-upper.ext4", destination: "/"),
                    mounts: [.block(format: "ext4", source: "/c1-extra.ext4", destination: "/extra")]
                ),
            ],
            volumes: [
                "vol-b": .block(format: "ext4", source: "/vol-b.ext4", destination: "/run/volumes/vol-b"),
                "vol-a": .block(format: "ext4", source: "/vol-a.ext4", destination: "/run/volumes/vol-a"),
            ]
        )

        let allocator = Character.blockDeviceTagAllocator()
        let (attachments, count) = try config.mountAttachments(allocator: allocator)

        // vda = initialFilesystem, then c1 (rootfs, writableLayer, extra), c2 (rootfs, data), vol-a, vol-b.
        #expect(count == 8)
        #expect(attachments.containers["c1"]?.rootfs.source == "/dev/vdb")
        #expect(attachments.containers["c1"]?.writableLayer?.source == "/dev/vdc")
        #expect(attachments.containers["c1"]?.mounts.map(\.source) == ["/dev/vdd"])
        #expect(attachments.containers["c2"]?.rootfs.source == "/dev/vde")
        #expect(attachments.containers["c2"]?.mounts.map(\.source) == ["/dev/vdf"])
        #expect(attachments.volumes["vol-a"]?.source == "/dev/vdg")
        #expect(attachments.volumes["vol-b"]?.source == "/dev/vdh")
    }
    #endif
}
