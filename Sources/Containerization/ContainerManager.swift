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

import ContainerizationEXT4
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import ContainerizationOS
import Foundation
import Logging
import SystemPackage

/// A manager for creating and running containers.
/// Supports container networking options.
///
/// The VMM-agnostic surface is cross-platform; the convenience initializers
/// that build a VMM for you are per-platform (`Virtualization.framework` on
/// macOS, `cloud-hypervisor` on Linux).
public struct ContainerManager: Sendable {
    public let imageStore: ImageStore
    private let vmm: VirtualMachineManager
    private var network: Network?
    private let logger: Logger?
    /// When set, `create(_:image:...)` clones the root filesystem from these snapshots
    /// instead of unpacking the image for each container.
    public let snapshots: SnapshotManager?

    private var containerRoot: URL {
        self.imageStore.path.appendingPathComponent("containers")
    }

    /// Create a new manager with the provided vmm, image store and network.
    public init(
        vmm: any VirtualMachineManager,
        imageStore: ImageStore,
        network: Network? = nil,
        snapshots: SnapshotManager? = nil,
        logger: Logger? = nil
    ) throws {
        self.imageStore = imageStore
        self.network = network
        self.vmm = vmm
        self.snapshots = snapshots
        self.logger = logger
        try Self.createRootDirectory(path: imageStore.path)
    }

    /// Create a new manager with the provided vmm and network, using the image
    /// store rooted at `root`, or the default store when `root` is nil.
    public init(
        vmm: any VirtualMachineManager,
        root: URL? = nil,
        network: Network? = nil,
        snapshots: SnapshotManager? = nil,
        logger: Logger? = nil
    ) throws {
        try self.init(
            vmm: vmm,
            imageStore: Self.resolveImageStore(at: root),
            network: network,
            snapshots: snapshots,
            logger: logger
        )
    }

    private static func createRootDirectory(path: URL) throws {
        try FileManager.default.createDirectory(
            at: path.appendingPathComponent("containers"),
            withIntermediateDirectories: true
        )
    }

    /// Returns the image store at `root`, or the default store when nil.
    fileprivate static func resolveImageStore(at root: URL?) throws -> ImageStore {
        guard let root else {
            return ImageStore.default
        }
        return try ImageStore(path: root)
    }

    /// Unpacks the init image for the host architecture into the image store,
    /// reusing the existing block if one is already present.
    fileprivate static func initfsBlock(reference: String, imageStore: ImageStore) async throws -> Mount {
        let initPath = imageStore.path.appendingPathComponent("initfs.ext4")
        let initImage = try await imageStore.getInitImage(reference: reference)
        do {
            return try await initImage.initBlock(at: initPath, for: .linuxHost)
        } catch let err as ContainerizationError {
            guard err.code == .exists else {
                throw err
            }
            return .block(
                format: "ext4",
                source: initPath.absolutePath(),
                destination: "/",
                options: ["ro"]
            )
        }
    }

    private func checkRootfsSize(_ rootfsSizeInBytes: UInt64?) throws {
        if snapshots != nil, rootfsSizeInBytes != nil {
            throw ContainerizationError(.invalidArgument, message: "rootfsSizeInBytes cannot be set with snapshots, whose capacity sets the root filesystem's size")
        }
    }

    /// Returns a new container from the provided image reference.
    /// - Parameters:
    ///   - id: The container ID.
    ///   - reference: The image reference.
    ///   - rootfsSizeInBytes: The size of the root filesystem in bytes. Defaults to 8 GiB.
    ///     Must be `nil` when the manager has `snapshots`, whose capacity sets the size.
    ///   - writableLayerSizeInBytes: Optional size for a separate writable layer. When provided,
    ///     the rootfs becomes read-only and an overlayfs is used with a separate writable layer of this size.
    ///   - readOnly: Whether to mount the root filesystem as read-only.
    ///   - networking: Whether to create a network interface for this container. Defaults to `true`.
    ///     When `false`, no network resources are allocated and `releaseNetwork`/`delete` remain safe to call.
    ///   - vm: The size of the VM the container runs in.
    ///   - progress: Optional handler for tracking rootfs unpacking progress.
    public mutating func create(
        _ id: String,
        reference: String,
        rootfsSizeInBytes: UInt64? = nil,
        writableLayerSizeInBytes: UInt64? = nil,
        readOnly: Bool = false,
        networking: Bool = true,
        vm: VMResources = .default,
        progress: ProgressHandler? = nil,
        configuration: (inout LinuxContainer.Configuration) throws -> Void
    ) async throws -> LinuxContainer {
        try self.checkRootfsSize(rootfsSizeInBytes)
        let image = try await imageStore.get(reference: reference, pull: true)
        return try await create(
            id,
            image: image,
            rootfsSizeInBytes: rootfsSizeInBytes,
            writableLayerSizeInBytes: writableLayerSizeInBytes,
            readOnly: readOnly,
            networking: networking,
            vm: vm,
            progress: progress,
            configuration: configuration
        )
    }

    /// Returns a new container from the provided image.
    ///
    /// If the manager has `snapshots`, the root filesystem is a clone of the image's snapshot, and
    /// the image is unpacked into `snapshots` first if it has no snapshot. On macOS, the snapshots'
    /// `path` must be on the same APFS volume as the image store, or creation fails. On Linux, the
    /// clone falls back to a copy.
    /// - Parameters:
    ///   - id: The container ID.
    ///   - image: The image.
    ///   - rootfsSizeInBytes: The size of the root filesystem in bytes. Defaults to 8 GiB.
    ///     Must be `nil` when the manager has `snapshots`, whose capacity sets the size.
    ///   - writableLayerSizeInBytes: Optional size for a separate writable layer. When provided,
    ///     the rootfs becomes read-only and an overlayfs is used with a separate writable layer of this size.
    ///   - readOnly: Whether to mount the root filesystem as read-only.
    ///   - networking: Whether to create a network interface for this container. Defaults to `true`.
    ///     When `false`, no network resources are allocated and `releaseNetwork`/`delete` remain safe to call.
    ///   - vm: The size of the VM the container runs in.
    ///   - progress: Optional handler for tracking rootfs unpacking progress.
    public mutating func create(
        _ id: String,
        image: Image,
        rootfsSizeInBytes: UInt64? = nil,
        writableLayerSizeInBytes: UInt64? = nil,
        readOnly: Bool = false,
        networking: Bool = true,
        vm: VMResources = .default,
        progress: ProgressHandler? = nil,
        configuration: (inout LinuxContainer.Configuration) throws -> Void
    ) async throws -> LinuxContainer {
        try self.checkRootfsSize(rootfsSizeInBytes)
        // Unpack before the container's directory exists, so a failed or cancelled unpack
        // leaves nothing behind.
        if let snapshots {
            try await snapshots.unpack(image, progress: progress)
        }
        let path = try createContainerRoot(id)

        do {
            var rootfs: Mount
            if let snapshots {
                rootfs = try await snapshots.clone(image, to: path.appendingPathComponent("rootfs.ext4"))
            } else {
                rootfs = try await unpack(
                    image: image,
                    destination: path.appendingPathComponent("rootfs.ext4"),
                    size: rootfsSizeInBytes ?? 8.gib(),
                    progress: progress
                )
            }
            if readOnly {
                rootfs.options.append("ro")
            }

            // Create writable layer if size is specified.
            var writableLayer: Mount? = nil
            if let writableLayerSize = writableLayerSizeInBytes {
                writableLayer = try createEmptyFilesystem(
                    at: path.appendingPathComponent("writable.ext4"),
                    size: writableLayerSize
                )
            }

            return try await create(
                id,
                image: image,
                rootfs: rootfs,
                writableLayer: writableLayer,
                networking: networking,
                vm: vm,
                configuration: configuration
            )
        } catch {
            try? FileManager.default.removeItem(at: path)
            throw error
        }
    }

    /// Returns a new container from the provided image and root filesystem mount, with a new, empty
    /// writable layer in the container's directory.
    ///
    /// Use this for a root filesystem that is not a file in the container's directory, for example
    /// an image's snapshot served over a network block device. The root filesystem is the read-only
    /// lower layer of an overlayfs, and the container writes to the writable layer.
    /// - Parameters:
    ///   - id: The container ID.
    ///   - image: The image.
    ///   - rootfs: The root filesystem mount. The `destination` field is ignored as mounting is handled internally.
    ///   - writableLayerSizeInBytes: The size of the writable layer that holds the container's writes.
    ///   - networking: Whether to create a network interface for this container. Defaults to `true`.
    ///     When `false`, no network resources are allocated and `releaseNetwork`/`delete` remain safe to call.
    ///   - vm: The size of the VM the container runs in.
    public mutating func create(
        _ id: String,
        image: Image,
        rootfs: Mount,
        writableLayerSizeInBytes: UInt64,
        networking: Bool = true,
        vm: VMResources = .default,
        configuration: (inout LinuxContainer.Configuration) throws -> Void
    ) async throws -> LinuxContainer {
        let path = try createContainerRoot(id)
        do {
            let writableLayer = try createEmptyFilesystem(
                at: path.appendingPathComponent("writable.ext4"),
                size: writableLayerSizeInBytes
            )
            return try await create(
                id,
                image: image,
                rootfs: rootfs,
                writableLayer: writableLayer,
                networking: networking,
                vm: vm,
                configuration: configuration
            )
        } catch {
            try? FileManager.default.removeItem(at: path)
            throw error
        }
    }

    /// Returns a new container from the provided image and root filesystem mount.
    /// - Parameters:
    ///   - id: The container ID.
    ///   - image: The image.
    ///   - rootfs: The root filesystem mount pointing to an existing block file.
    ///     The `destination` field is ignored as mounting is handled internally.
    ///   - writableLayer: Optional writable layer mount. When provided, an overlayfs is used with
    ///     rootfs as the lower layer and this as the upper layer.
    ///     The `destination` field is ignored as mounting is handled internally.
    ///   - networking: Whether to create a network interface for this container. Defaults to `true`.
    ///     When `false`, no network resources are allocated and `releaseNetwork`/`delete` remain safe to call.
    ///   - vm: The size of the VM the container runs in.
    public mutating func create(
        _ id: String,
        image: Image,
        rootfs: Mount,
        writableLayer: Mount? = nil,
        networking: Bool = true,
        vm: VMResources = .default,
        configuration: (inout LinuxContainer.Configuration) throws -> Void
    ) async throws -> LinuxContainer {
        let imageConfig = try await image.config(for: .current).config
        // The default boot log lives under the container root. The image-based
        // overloads create that directory; a caller-supplied rootfs reaches
        // here without it, and both backends fail to open the log if it is
        // missing. Only a directory created here is removed on failure.
        let stateDirectory = containerRoot.appendingPathComponent(id)
        let createdStateDirectory = !FileManager.default.fileExists(atPath: stateDirectory.path)
        if createdStateDirectory {
            try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        }
        do {
            return try LinuxContainer(
                id,
                rootfs: rootfs,
                writableLayer: writableLayer,
                vmm: self.vmm,
                vm: vm,
                logger: self.logger
            ) { config in
                if let imageConfig {
                    config.process = .init(from: imageConfig)
                }
                if networking {
                    if let interface = try self.network?.createInterface(id) {
                        config.interfaces = [interface]
                        guard let gateway = interface.ipv4Gateway else {
                            throw ContainerizationError(
                                .invalidState,
                                message: "missing ipv4 gateway for container \(id)"
                            )
                        }
                        config.dns = .init(nameservers: [gateway.description])
                    }
                }
                config.bootLog = BootLog.file(path: stateDirectory.appendingPathComponent("bootlog.log"))
                try configuration(&config)
            }
        } catch {
            if createdStateDirectory {
                try? FileManager.default.removeItem(at: stateDirectory)
            }
            throw error
        }
    }

    /// Releases network resources for a container.
    ///
    /// - Parameter id: The container ID.
    public mutating func releaseNetwork(_ id: String) throws {
        try self.network?.releaseInterface(id)
    }

    /// Releases network resources and removes all files for a container.
    /// - Parameter id: The container ID.
    public mutating func delete(_ id: String) throws {
        try self.releaseNetwork(id)
        let path = containerRoot.appendingPathComponent(id)
        try FileManager.default.removeItem(at: path)
    }

    /// Creates the per-container state directory. Fails if one already exists,
    /// so a duplicate container ID is an error rather than a silent reuse.
    private func createContainerRoot(_ id: String) throws -> URL {
        let path = containerRoot.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        return path
    }

    private func unpack(image: Image, destination: URL, size: UInt64, progress: ProgressHandler? = nil) async throws -> Mount {
        let unpacker = EXT4Unpacker(capacityInBytes: size)
        return try await unpacker.unpack(image, for: .current, at: destination, progress: progress)
    }

    private func createEmptyFilesystem(at destination: URL, size: UInt64) throws -> Mount {
        let path = destination.absolutePath()
        guard !FileManager.default.fileExists(atPath: path) else {
            throw ContainerizationError(.exists, message: "filesystem already exists at \(path)")
        }
        let filesystem = try EXT4.Formatter(FilePath(path), minDiskSize: size)
        try filesystem.close()
        return .block(
            format: "ext4",
            source: path,
            destination: "/",
            options: []
        )
    }
}

#if os(macOS)

extension ContainerManager {
    /// Create a new manager with the provided kernel, initfs mount, image store
    /// and optional network implementation. This will use a Virtualization.framework
    /// backed VMM implicitly.
    public init(
        kernel: Kernel,
        initfs: Mount,
        imageStore: ImageStore,
        network: Network? = nil,
        rosetta: Bool = false,
        nestedVirtualization: Bool = false,
        snapshots: SnapshotManager? = nil,
        logger: Logger? = nil
    ) throws {
        try self.init(
            vmm: VZVirtualMachineManager(
                kernel: kernel,
                initialFilesystem: initfs,
                rosetta: rosetta,
                nestedVirtualization: nestedVirtualization,
                logger: logger
            ),
            imageStore: imageStore,
            network: network,
            snapshots: snapshots,
            logger: logger
        )
    }

    /// Create a new manager with the provided kernel, initfs mount, root state
    /// directory and optional network implementation. This will use a Virtualization.framework
    /// backed VMM implicitly.
    public init(
        kernel: Kernel,
        initfs: Mount,
        root: URL? = nil,
        network: Network? = nil,
        rosetta: Bool = false,
        nestedVirtualization: Bool = false,
        snapshots: SnapshotManager? = nil,
        logger: Logger? = nil
    ) throws {
        try self.init(
            kernel: kernel,
            initfs: initfs,
            imageStore: Self.resolveImageStore(at: root),
            network: network,
            rosetta: rosetta,
            nestedVirtualization: nestedVirtualization,
            snapshots: snapshots,
            logger: logger
        )
    }

    /// Create a new manager with the provided kernel, initfs reference, image store
    /// and optional network implementation. This will use a Virtualization.framework
    /// backed VMM implicitly.
    public init(
        kernel: Kernel,
        initfsReference: String,
        imageStore: ImageStore,
        network: Network? = nil,
        rosetta: Bool = false,
        nestedVirtualization: Bool = false,
        snapshots: SnapshotManager? = nil,
        logger: Logger? = nil
    ) async throws {
        try self.init(
            kernel: kernel,
            initfs: await Self.initfsBlock(reference: initfsReference, imageStore: imageStore),
            imageStore: imageStore,
            network: network,
            rosetta: rosetta,
            nestedVirtualization: nestedVirtualization,
            snapshots: snapshots,
            logger: logger
        )
    }

    /// Create a new manager with the provided kernel and image reference for the initfs.
    /// This will use a Virtualization.framework backed VMM implicitly.
    public init(
        kernel: Kernel,
        initfsReference: String,
        root: URL? = nil,
        network: Network? = nil,
        rosetta: Bool = false,
        nestedVirtualization: Bool = false,
        snapshots: SnapshotManager? = nil,
        logger: Logger? = nil
    ) async throws {
        try await self.init(
            kernel: kernel,
            initfsReference: initfsReference,
            imageStore: Self.resolveImageStore(at: root),
            network: network,
            rosetta: rosetta,
            nestedVirtualization: nestedVirtualization,
            snapshots: snapshots,
            logger: logger
        )
    }
}

#endif

#if os(Linux)

extension ContainerManager {
    /// Create a new manager with the provided kernel, initfs mount, image store
    /// and optional network implementation. This will use a cloud-hypervisor
    /// backed VMM implicitly.
    ///
    /// `chBinary` and `virtiofsdBinary` default to a `PATH` lookup, and
    /// `runtimeRoot` to `/run/containerization/ch`.
    public init(
        kernel: Kernel,
        initfs: Mount,
        imageStore: ImageStore,
        network: Network? = nil,
        chBinary: URL? = nil,
        virtiofsdBinary: URL? = nil,
        runtimeRoot: URL? = nil,
        snapshots: SnapshotManager? = nil,
        logger: Logger? = nil
    ) throws {
        try self.init(
            vmm: CHVirtualMachineManager(
                kernel: kernel,
                initialFilesystem: initfs,
                chBinary: chBinary,
                virtiofsdBinary: virtiofsdBinary,
                runtimeRoot: runtimeRoot,
                logger: logger
            ),
            imageStore: imageStore,
            network: network,
            snapshots: snapshots,
            logger: logger
        )
    }

    /// Create a new manager with the provided kernel, initfs mount, root state
    /// directory and optional network implementation. This will use a
    /// cloud-hypervisor backed VMM implicitly.
    public init(
        kernel: Kernel,
        initfs: Mount,
        root: URL? = nil,
        network: Network? = nil,
        chBinary: URL? = nil,
        virtiofsdBinary: URL? = nil,
        runtimeRoot: URL? = nil,
        snapshots: SnapshotManager? = nil,
        logger: Logger? = nil
    ) throws {
        try self.init(
            kernel: kernel,
            initfs: initfs,
            imageStore: Self.resolveImageStore(at: root),
            network: network,
            chBinary: chBinary,
            virtiofsdBinary: virtiofsdBinary,
            runtimeRoot: runtimeRoot,
            snapshots: snapshots,
            logger: logger
        )
    }

    /// Create a new manager with the provided kernel, initfs reference, image store
    /// and optional network implementation. This will use a cloud-hypervisor
    /// backed VMM implicitly.
    public init(
        kernel: Kernel,
        initfsReference: String,
        imageStore: ImageStore,
        network: Network? = nil,
        chBinary: URL? = nil,
        virtiofsdBinary: URL? = nil,
        runtimeRoot: URL? = nil,
        snapshots: SnapshotManager? = nil,
        logger: Logger? = nil
    ) async throws {
        try self.init(
            kernel: kernel,
            initfs: await Self.initfsBlock(reference: initfsReference, imageStore: imageStore),
            imageStore: imageStore,
            network: network,
            chBinary: chBinary,
            virtiofsdBinary: virtiofsdBinary,
            runtimeRoot: runtimeRoot,
            snapshots: snapshots,
            logger: logger
        )
    }

    /// Create a new manager with the provided kernel and image reference for the initfs.
    /// This will use a cloud-hypervisor backed VMM implicitly.
    public init(
        kernel: Kernel,
        initfsReference: String,
        root: URL? = nil,
        network: Network? = nil,
        chBinary: URL? = nil,
        virtiofsdBinary: URL? = nil,
        runtimeRoot: URL? = nil,
        snapshots: SnapshotManager? = nil,
        logger: Logger? = nil
    ) async throws {
        try await self.init(
            kernel: kernel,
            initfsReference: initfsReference,
            imageStore: Self.resolveImageStore(at: root),
            network: network,
            chBinary: chBinary,
            virtiofsdBinary: virtiofsdBinary,
            runtimeRoot: runtimeRoot,
            snapshots: snapshots,
            logger: logger
        )
    }
}

#endif
