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
import ContainerizationEXT4
import ContainerizationError
import ContainerizationExtras
import Foundation
import SystemPackage
import Testing

@testable import Containerization

private struct NilGatewayInterface: Interface {
    let ipv4Address: CIDRv4
    let ipv4Gateway: IPv4Address? = nil
    let macAddress: MACAddress? = nil

    init() {
        self.ipv4Address = try! CIDRv4("192.168.64.2/24")
    }
}

private struct NilGatewayNetwork: Network {
    mutating func createInterface(_ id: String) throws -> Interface? {
        NilGatewayInterface()
    }

    mutating func releaseInterface(_ id: String) throws {}
}

/// A VMM that cannot boot. `ContainerManager.create` only builds a
/// `LinuxContainer`, so nothing here is ever called.
private struct UnbootableVirtualMachineManager: VirtualMachineManager {
    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        throw ContainerizationError(.unsupported, message: "test VMM cannot boot")
    }
}

@Suite
struct ContainerManagerTests {
    @Test func testCreateThrowsWhenGatewayMissing() async throws {
        let fm = FileManager.default
        let root = fm.uniqueTemporaryDirectory(create: true)
        defer { try? fm.removeItem(at: root) }

        var manager = try ContainerManager(
            vmm: UnbootableVirtualMachineManager(),
            root: root,
            network: NilGatewayNetwork()
        )

        let tempDir = fm.uniqueTemporaryDirectory()
        defer { try? fm.removeItem(at: tempDir) }

        let tarPath = Foundation.Bundle.module.url(forResource: "scratch", withExtension: "tar")!
        let reader = try ArchiveReader(format: .pax, filter: .none, file: tarPath)
        let rejectedPaths = try reader.extractContents(to: tempDir)
        #expect(rejectedPaths.isEmpty)

        let images = try await manager.imageStore.load(from: tempDir)
        let image = images.first!

        let rootfsPath = root.appendingPathComponent("rootfs.ext4")
        _ = fm.createFile(atPath: rootfsPath.path, contents: Data(), attributes: nil)
        let rootfs = Mount.block(format: "ext4", source: rootfsPath.path, destination: "/")

        do {
            _ = try await manager.create("test-nil-gateway", image: image, rootfs: rootfs) { _ in }
            #expect(Bool(false), "expected invalidState error for missing ipv4 gateway")
        } catch let error as ContainerizationError {
            #expect(error.code == .invalidState)
            #expect(error.message.contains("missing ipv4 gateway"))
        } catch {
            #expect(Bool(false), "unexpected error: \(error)")
        }
    }

    @Test func testNetworkingFalseSkipsInterfaceCreation() async throws {
        let fm = FileManager.default
        let root = fm.uniqueTemporaryDirectory(create: true)
        defer { try? fm.removeItem(at: root) }

        // Use NilGatewayNetwork — with networking: true this would throw invalidState,
        // but with networking: false the network's createInterface() is never called.
        var manager = try ContainerManager(
            vmm: UnbootableVirtualMachineManager(),
            root: root,
            network: NilGatewayNetwork()
        )

        let tempDir = fm.uniqueTemporaryDirectory()
        defer { try? fm.removeItem(at: tempDir) }

        let tarPath = Foundation.Bundle.module.url(forResource: "scratch", withExtension: "tar")!
        let reader = try ArchiveReader(format: .pax, filter: .none, file: tarPath)
        let rejectedPaths = try reader.extractContents(to: tempDir)
        #expect(rejectedPaths.isEmpty)

        let images = try await manager.imageStore.load(from: tempDir)
        let image = images.first!

        let rootfsPath = root.appendingPathComponent("rootfs.ext4")
        _ = fm.createFile(atPath: rootfsPath.path, contents: Data(), attributes: nil)
        let rootfs = Mount.block(format: "ext4", source: rootfsPath.path, destination: "/")

        // With networking: false, NilGatewayNetwork.createInterface() is never called,
        // so we should not get the "missing ipv4 gateway" error.
        // The container creation will fail for other reasons (dummy VMM), but the
        // configuration closure should see empty interfaces.
        var closureWasCalled = false
        do {
            _ = try await manager.create(
                "test-no-networking",
                image: image,
                rootfs: rootfs,
                networking: false
            ) { config in
                closureWasCalled = true
                #expect(config.interfaces.isEmpty)
                #expect(config.dns == nil)
            }
        } catch {
            // Container creation may fail due to dummy kernel/VMM — that's expected.
            // The key assertion is in the configuration closure above.
            let description = String(describing: error)
            #expect(!description.contains("missing ipv4 gateway"))
        }
        #expect(closureWasCalled, "configuration closure must be invoked to validate interfaces")
    }

    @Test func testCreateFromRootfsAddsAnEmptyWritableLayerInTheContainerDirectory() async throws {
        let fm = FileManager.default
        let root = fm.uniqueTemporaryDirectory(create: true)
        defer { try? fm.removeItem(at: root) }

        var manager = try ContainerManager(vmm: UnbootableVirtualMachineManager(), root: root, network: NilGatewayNetwork())

        let tempDir = fm.uniqueTemporaryDirectory()
        defer { try? fm.removeItem(at: tempDir) }

        let tarPath = try #require(Foundation.Bundle.module.url(forResource: "scratch", withExtension: "tar"))
        let reader = try ArchiveReader(format: .pax, filter: .none, file: tarPath)
        let rejectedPaths = try reader.extractContents(to: tempDir)
        #expect(rejectedPaths.isEmpty)

        let images = try await manager.imageStore.load(from: tempDir)
        let image = try #require(images.first)

        // Stands in for a root filesystem outside the container's directory, such as an NBD export.
        let rootfsPath = root.appendingPathComponent("shared.ext4")
        _ = fm.createFile(atPath: rootfsPath.path, contents: Data(), attributes: nil)
        let rootfs = Mount.block(format: "ext4", source: rootfsPath.path, destination: "/")

        let container = try await manager.create(
            "rootfs-writable",
            image: image,
            rootfs: rootfs,
            writableLayerSizeInBytes: 16.mib(),
            networking: false
        ) { _ in }

        let directory = root.appendingPathComponent("containers").appendingPathComponent("rootfs-writable")
        let writableLayer = try #require(container.writableLayer)
        #expect(container.rootfs.source == rootfsPath.path)
        #expect(writableLayer.source == directory.appendingPathComponent("writable.ext4").absolutePath())
        #expect(try !EXT4.EXT4Reader(blockDevice: FilePath(writableLayer.source)).exists(FilePath("/file")))

        // A failed create removes the container's directory, so the ID can be used again. With
        // networking, NilGatewayNetwork makes the create fail after the directory exists.
        await #expect(throws: ContainerizationError.self) {
            _ = try await manager.create("rootfs-failed", image: image, rootfs: rootfs, writableLayerSizeInBytes: 16.mib()) { _ in }
        }
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("containers").appendingPathComponent("rootfs-failed").path))
    }

    @Test func testFailedCreateFromRootfsMountRemovesTheContainerDirectory() async throws {
        let fm = FileManager.default
        let root = fm.uniqueTemporaryDirectory(create: true)
        defer { try? fm.removeItem(at: root) }

        var manager = try ContainerManager(vmm: UnbootableVirtualMachineManager(), root: root, network: NilGatewayNetwork())

        let tempDir = fm.uniqueTemporaryDirectory()
        defer { try? fm.removeItem(at: tempDir) }

        let tarPath = try #require(Foundation.Bundle.module.url(forResource: "scratch", withExtension: "tar"))
        let reader = try ArchiveReader(format: .pax, filter: .none, file: tarPath)
        let rejectedPaths = try reader.extractContents(to: tempDir)
        #expect(rejectedPaths.isEmpty)

        let images = try await manager.imageStore.load(from: tempDir)
        let image = try #require(images.first)

        let rootfsPath = root.appendingPathComponent("shared.ext4")
        _ = fm.createFile(atPath: rootfsPath.path, contents: Data(), attributes: nil)
        let rootfs = Mount.block(format: "ext4", source: rootfsPath.path, destination: "/")

        // NilGatewayNetwork makes the create fail inside the configuration closure.
        await #expect(throws: ContainerizationError.self) {
            _ = try await manager.create("rootfs-mount-failed", image: image, rootfs: rootfs) { _ in }
        }
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("containers").appendingPathComponent("rootfs-mount-failed").path))
    }

    @Test func testCreateWithSnapshotsRejectsARootfsSize() async throws {
        let fm = FileManager.default
        let root = fm.uniqueTemporaryDirectory(create: true)
        defer { try? fm.removeItem(at: root) }

        let snapshots = try SnapshotManager(path: root.appendingPathComponent("snapshots"), capacityInBytes: 16.mib())
        var manager = try ContainerManager(vmm: UnbootableVirtualMachineManager(), root: root, snapshots: snapshots)

        let layout = try ImageStoreTests.extractScratch()
        defer { try? fm.removeItem(at: layout) }
        let image = try #require(try await manager.imageStore.load(from: layout).first)

        let error = await #expect(throws: ContainerizationError.self) {
            _ = try await manager.create("sized", image: image, rootfsSizeInBytes: 16.mib(), networking: false) { _ in }
        }
        #expect(error?.code == .invalidArgument)
        #expect(try await snapshots.get(image) == nil)
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("containers").appendingPathComponent("sized").path))

        // The reference overload fails before it pulls, so an unreachable registry does not matter.
        let byReference = await #expect(throws: ContainerizationError.self) {
            _ = try await manager.create("sized", reference: "registry.invalid/missing:latest", rootfsSizeInBytes: 16.mib(), networking: false) { _ in }
        }
        #expect(byReference?.code == .invalidArgument)
    }

    @Test func testCreateFromSnapshotClonesTheSnapshotIntoTheContainerDirectory() async throws {
        let fm = FileManager.default
        let root = fm.uniqueTemporaryDirectory(create: true)
        defer { try? fm.removeItem(at: root) }

        let snapshots = try SnapshotManager(path: root.appendingPathComponent("snapshots"), capacityInBytes: 16.mib())
        var manager = try ContainerManager(vmm: UnbootableVirtualMachineManager(), root: root, snapshots: snapshots)

        let tempDir = fm.uniqueTemporaryDirectory()
        defer { try? fm.removeItem(at: tempDir) }

        let tarPath = try #require(Foundation.Bundle.module.url(forResource: "scratch", withExtension: "tar"))
        let reader = try ArchiveReader(format: .pax, filter: .none, file: tarPath)
        let rejectedPaths = try reader.extractContents(to: tempDir)
        #expect(rejectedPaths.isEmpty)

        let images = try await manager.imageStore.load(from: tempDir)
        let image = try #require(images.first)

        let first = try await manager.create(
            "snapshot-first",
            image: image,
            writableLayerSizeInBytes: 16.mib(),
            networking: false
        ) { _ in }

        let directory = root.appendingPathComponent("containers").appendingPathComponent("snapshot-first")
        let writableLayer = try #require(first.writableLayer)
        #expect(first.rootfs.source == directory.appendingPathComponent("rootfs.ext4").absolutePath())
        #expect(writableLayer.source == directory.appendingPathComponent("writable.ext4").absolutePath())
        #expect(try EXT4.EXT4Reader(blockDevice: FilePath(first.rootfs.source)).exists(FilePath("/file")))
        #expect(try !EXT4.EXT4Reader(blockDevice: FilePath(writableLayer.source)).exists(FilePath("/file")))

        let snapshot = try #require(try await snapshots.get(image))
        let inode = try #require(try fm.attributesOfItem(atPath: snapshot.absolutePath())[.systemFileNumber] as? Int)

        let second = try await manager.create(
            "snapshot-second",
            image: image,
            writableLayerSizeInBytes: 16.mib(),
            networking: false
        ) { _ in }

        // The second container clones the same snapshot instead of unpacking the image again.
        #expect((try fm.attributesOfItem(atPath: snapshot.absolutePath())[.systemFileNumber] as? Int) == inode)
        #expect(second.rootfs.source != first.rootfs.source)
        #expect(fm.fileExists(atPath: second.rootfs.source))
    }
}
