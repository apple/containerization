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

import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import Logging
import Synchronization

import struct ContainerizationOS.Terminal
import enum ContainerizationOS.VolumeSubpath

/// NOTE: Experimental API
///
/// `LinuxPod` allows managing multiple Linux containers within a single
/// virtual machine. Each container has its own rootfs and process, but
/// shares the VM's resources (CPU, memory, network).
public final class LinuxPod: Sendable {
    static let maxIDLength = 64

    /// The identifier of the pod.
    public let id: String

    /// Configuration for the pod.
    public let config: Configuration

    /// The size of the pod's virtual machine.
    public let vm: VMResources

    /// The configuration for the LinuxPod.
    public struct Configuration: Sendable {
        /// The network interfaces for the pod.
        public var interfaces: [any Interface] = []
        /// Whether nested virtualization should be turned on for the pod.
        public var virtualization: Bool = false
        /// Optional file path to store serial boot logs.
        public var bootLog: BootLog?
        /// Whether containers in the pod should share a PID namespace.
        /// When enabled, all containers can see each other's processes.
        ///
        /// The pause process that owns the namespace runs unfiltered — it is
        /// launched by `vmexec`, which ignores `spec.linux.seccomp` — so a
        /// ``seccompProfile`` does not cover everything visible in the
        /// namespace. It runs as uid 0 with an empty capability set, in its own
        /// mount namespace.
        public var shareProcessNamespace: Bool = false
        /// The default hostname for all containers in the pod.
        /// Individual containers can override this by setting their own `hostname` configuration.
        public var hostname: String?
        /// The default DNS configuration for all containers in the pod.
        /// Individual containers can override this by setting their own `dns` configuration.
        public var dns: DNS?
        /// The default hosts file configuration for all containers in the pod.
        /// Individual containers can override this by setting their own `hosts` configuration.
        public var hosts: Hosts?
        /// Volumes attached to the pod. Can be shared with multiple containers.
        public var volumes: [PodVolume] = []
        /// EXPERIMENTAL: Path in the root filesystem for the virtual machine
        /// where the OCI runtime used to spawn the pod's containers lives.
        /// Applies to every container in the pod.
        public var ociRuntimePath: String?
        /// The default seccomp filter for the pod's containers. Defaults to
        /// ``LinuxContainer/Configuration/SeccompProfile/unconfined``; requires
        /// ``ociRuntimePath``. Individual containers can override this by
        /// setting their own `seccompProfile` configuration. Does not cover the
        /// pause process — see ``shareProcessNamespace``.
        public var seccompProfile: LinuxContainer.Configuration.SeccompProfile = .unconfined
        /// Extension objects that participate in the VM instance lifecycle.
        /// On macOS, append `VZUSBRootfsHotplug()` to attach ext4 container root filesystems after boot.
        public var extensions: [any Sendable] = []

        public init() {}
    }

    /// Configuration for a container within the pod.
    public struct ContainerConfiguration: Sendable {
        /// Configuration for the init process of the container.
        public var process = LinuxProcessConfiguration()
        /// The container's CPU cgroup limit, in whole cores. May exceed the pod's VM for oversubscription.
        public var cpus: Int = 4
        /// The container's memory cgroup limit in bytes. May exceed the pod's VM for oversubscription.
        public var memoryInBytes: UInt64 = 1024.mib()
        /// The hostname for the container.
        public var hostname: String?
        /// The system control options for the container.
        public var sysctl: [String: String] = [:]
        /// The mounts for the container.
        public var mounts: [Mount] = LinuxContainer.defaultMounts()
        /// Paths inside the container that vmexec hides from the workload.
        /// Defaults to the OCI standard set (``LinuxContainer/defaultMaskedPaths()``),
        /// matching the restricted capability baseline. Set to `[]` to opt out,
        /// or append to extend it.
        public var maskedPaths: [String] = LinuxContainer.defaultMaskedPaths()
        /// Paths inside the container that vmexec marks read-only.
        /// Defaults to the OCI standard set (``LinuxContainer/defaultReadonlyPaths()``),
        /// matching the restricted capability baseline. Set to `[]` to opt out,
        /// or append to extend it.
        public var readonlyPaths: [String] = LinuxContainer.defaultReadonlyPaths()
        /// The Unix domain socket relays to setup for the container.
        public var sockets: [UnixSocketConfiguration] = []
        /// The DNS configuration for the container.
        public var dns: DNS?
        /// The hosts file configuration for the container.
        public var hosts: Hosts?
        /// The seccomp filter for the container's processes. Overrides the
        /// pod-level ``Configuration/seccompProfile`` when set. Anything other
        /// than ``LinuxContainer/Configuration/SeccompProfile/unconfined``
        /// requires the pod's ``Configuration/ociRuntimePath``.
        public var seccompProfile: LinuxContainer.Configuration.SeccompProfile?
        /// Run the container with a minimal init process that handles signal
        /// forwarding and zombie reaping.
        public var useInit: Bool = false
        /// cgroup v2 files to write in the container's cgroup, as OCI
        /// `linux.resources.unified`: file name to value, for example
        /// `["memory.oom.group": "1"]`. The guest writes them after the limits
        /// above, so a key here wins over them, as in runc.
        public var unified: [String: String] = [:]

        public init() {}
    }

    /// A volume that is attached at the pod level and can be shared by multiple containers.
    public struct PodVolume: Sendable {
        /// Describes the backing storage for the volume.
        public enum Source: Sendable {
            /// A network block device (NBD) volume.
            case nbd(url: URL, timeout: TimeInterval? = nil, readOnly: Bool = false)
            /// A disk-image file on the host, attached as a virtio-block device.
            case diskImage(path: URL, readOnly: Bool = false)
            /// An in-memory (tmpfs) volume mounted inside the guest.
            case tmpfs(sizeBytes: UInt64? = nil)
            /// A host directory shared over virtio-fs.
            case virtiofs(path: URL, readOnly: Bool = true)
        }

        /// The logical name of this volume. Containers reference this name
        /// via `Mount.sharedMount(name:destination:)` in their mounts.
        public var name: String
        /// The backing storage source for this volume.
        public var source: Source
        /// The filesystem format on the volume.
        public var format: String

        public init(name: String, source: Source, format: String) {
            self.name = name
            self.source = source
            self.format = format
        }

        func toMount() -> Mount {
            switch source {
            case .nbd(let url, let timeout, let readOnly):
                var runtimeOptions: [String] = []
                if let timeout {
                    runtimeOptions.append("vzTimeout=\(timeout)")
                }
                return Mount.block(
                    format: self.format,
                    source: url.absoluteString,
                    destination: LinuxPod.guestVolumePath(name),
                    options: readOnly ? ["ro"] : [],
                    runtimeOptions: runtimeOptions
                )
            case .diskImage(let path, let readOnly):
                return Mount.block(
                    format: self.format,
                    source: path.absolutePath(),
                    destination: LinuxPod.guestVolumePath(name),
                    options: readOnly ? ["ro"] : []
                )
            case .tmpfs(let sizeBytes):
                return Mount.any(
                    type: "tmpfs",
                    source: "tmpfs",
                    destination: LinuxPod.guestVolumePath(name),
                    options: sizeBytes.map { ["size=\($0)"] } ?? []
                )
            case .virtiofs(let path, let readOnly):
                return Mount.share(
                    source: path.absolutePath(),
                    destination: LinuxPod.guestVolumePath(name),
                    options: readOnly ? ["ro"] : []
                )
            }
        }
    }

    private struct PodContainer: Sendable {
        let id: String
        let rootfs: Mount
        let config: ContainerConfiguration
        /// The container's own profile, or the pod's when it set none.
        let seccomp: ResolvedSeccomp
        var state: ContainerState
        var process: LinuxProcess?
        var fileMountContext: FileMountContext

        enum ContainerState: Sendable {
            case registered
            case created
            case started
            case stopping
            case stopped
            case errored
        }
    }

    private let state: AsyncMutex<State>

    // Ports to be allocated from for stdio and for
    // unix socket relays that are sharing a guest
    // uds to the host. Released ports are reused — see
    // `VsockPortAllocator` for why that matters.
    private let hostVsockPorts: VsockPortAllocator
    // Ports we request the guest to allocate for unix socket relays from
    // the host.
    private let guestVsockPorts: Atomic<UInt32>

    private struct State: Sendable {
        var phase: Phase
        var containers: [String: PodContainer]
        var pauseProcess: LinuxProcess?
        // Whether the unified virtiofs share is mounted at `/run/virtiofs` in the guest
        var unifiedVirtiofsMounted: Bool = false
        // Volumes attached at runtime via attachVolume, unmounted at stop().
        var attachedVolumes: [PodVolume] = []
    }

    private enum Phase: Sendable {
        /// The pod has been created but no live resources are running.
        case initialized
        /// The pod's virtual machine has been setup and the runtime environment has been configured.
        case created(CreatedState)
        /// An error occurred during the lifetime of this class.
        case errored(Swift.Error)

        struct CreatedState: Sendable {
            let vm: any VirtualMachineInstance
            let relayManager: UnixSocketRelayManager
        }

        func createdState(_ operation: String) throws -> CreatedState {
            switch self {
            case .created(let state):
                return state
            case .errored(let err):
                throw err
            default:
                throw ContainerizationError(
                    .invalidState,
                    message: "failed to \(operation): pod must be created"
                )
            }
        }

        mutating func validateForCreate() throws {
            switch self {
            case .initialized:
                break
            case .errored(let err):
                throw err
            default:
                throw ContainerizationError(
                    .invalidState,
                    message: "pod must be in initialized state to create"
                )
            }
        }

        mutating func setErrored(error: Swift.Error) {
            self = .errored(error)
        }
    }

    private let vmm: VirtualMachineManager
    private let logger: Logger?

    /// A pod or container seccomp setting, resolved as far as it can be without
    /// a container's process configuration. `.default` needs the init process's
    /// capabilities, which differ per container, so it carries the verified
    /// architecture and the profile itself is built in ``generateRuntimeSpec``.
    private enum ResolvedSeccomp: Sendable {
        case unconfined
        case defaultProfile(arch: Arch)
        case profile(LinuxSeccomp)
    }

    /// The pod-level filter, applied to containers that set none of their own.
    private let seccomp: ResolvedSeccomp

    /// Create a new `LinuxPod`. A `VirtualMachineManager` instance must be
    /// provided that will handle launching the virtual machine the containers
    /// will execute inside of. `vm` sizes that virtual machine.
    public init(
        _ id: String,
        vmm: VirtualMachineManager,
        vm: VMResources = .default,
        logger: Logger? = nil,
        configuration: (inout Configuration) throws -> Void
    ) throws {
        guard id.count <= Self.maxIDLength else {
            throw ContainerizationError(
                .invalidArgument,
                message: "pod id length \(id.count) exceeds maximum of \(Self.maxIDLength) characters"
            )
        }
        self.id = id
        self.vmm = vmm
        self.vm = vm
        self.hostVsockPorts = VsockPortAllocator(base: 0x1000_0000)
        self.guestVsockPorts = Atomic<UInt32>(0x1000_0000)
        self.logger = logger

        var config = Configuration()
        try configuration(&config)

        self.seccomp = try Self.resolveSeccomp(config.seccompProfile, ociRuntimePath: config.ociRuntimePath)

        self.config = config
        self.state = AsyncMutex(State(phase: .initialized, containers: [:], pauseProcess: nil))
    }

    /// Resolve a seccomp setting against the pod's runtime, rejecting a profile
    /// that no runtime will install. `vmexec` does not read
    /// `spec.linux.seccomp`, so such a container would run unfiltered while
    /// every observable said it was sandboxed.
    private static func resolveSeccomp(
        _ profile: LinuxContainer.Configuration.SeccompProfile,
        ociRuntimePath: String?
    ) throws -> ResolvedSeccomp {
        switch profile {
        case .unconfined:
            return .unconfined
        case .default:
            try Self.requireOCIRuntime(ociRuntimePath)
            // Verified here so an unsupported architecture fails before the
            // caller has booted a VM.
            return .defaultProfile(arch: try Arch.currentVerified())
        case .profile(let profile):
            try Self.requireOCIRuntime(ociRuntimePath)
            return .profile(profile)
        }
    }

    private static func requireOCIRuntime(_ ociRuntimePath: String?) throws {
        guard ociRuntimePath != nil else {
            throw ContainerizationError(
                .invalidArgument,
                message: "seccompProfile requires ociRuntimePath: seccomp is applied by the OCI runtime, and the default vmexec launch path ignores it"
            )
        }
    }

    private static func createDefaultRuntimeSpec(_ containerID: String, podID: String) -> Spec {
        .init(
            process: .init(),
            hostname: containerID,
            root: .init(
                path: Self.guestRootfsPath(containerID),
                readonly: false
            ),
            linux: .init(
                resources: .init(),
                cgroupsPath: "/container/pod/\(podID)/\(containerID)"
            )
        )
    }

    /// What a generated runtime spec is for. The guest keeps only
    /// `spec.process` (plus `root`, to resolve the user) for an exec.
    private enum SpecPurpose {
        case containerInit
        case exec
    }

    private func generateRuntimeSpec(
        containerID: String,
        config: ContainerConfiguration,
        rootfs: Mount,
        seccomp: ResolvedSeccomp,
        purpose: SpecPurpose
    ) throws -> Spec {
        var spec = Self.createDefaultRuntimeSpec(containerID, podID: self.id)

        // Process configuration
        spec.process = config.process.toOCI()

        // Wrap with init process if requested.
        if config.useInit {
            let originalArgs = spec.process?.args ?? []
            spec.process?.args = ["/.cz-init", "--"] + originalArgs
        }

        // General toggles
        // Container-level hostname takes precedence; fall back to pod-level hostname.
        if let hostname = config.hostname ?? self.config.hostname {
            spec.hostname = hostname
        }

        // Linux toggles
        spec.linux?.sysctl = config.sysctl
        spec.linux?.maskedPaths = config.maskedPaths
        spec.linux?.readonlyPaths = config.readonlyPaths

        // If the rootfs was requested as read-only, set it in the OCI spec.
        // We let the OCI runtime remount as ro, instead of doing it originally.
        spec.root?.readonly = rootfs.options.contains("ro")

        // Resource limits.
        spec.linux?.resources?.cpu = LinuxCPU(
            quota: Int64(config.cpus * 100_000),
            period: 100_000
        )
        spec.linux?.resources?.memory = LinuxMemory(
            limit: Int64(config.memoryInBytes)
        )
        if !config.unified.isEmpty {
            spec.linux?.resources?.unified = config.unified
        }

        // Init spec only. runc installs seccomp for `runc exec` from the
        // container's saved config.json, so a profile in an exec's spec would
        // change nothing in the guest and just add ~12 KB of JSON per exec.
        if case .containerInit = purpose, let profile = Self.seccompProfile(seccomp, for: config) {
            // Not `spec.linux?.seccomp = ...`: that is a silent no-op when
            // `linux` is nil, and the failure mode is a container running
            // unfiltered with nothing saying so.
            guard var linux = spec.linux else {
                throw ContainerizationError(
                    .internalError,
                    message: "cannot apply the seccomp profile: the runtime spec has no linux section"
                )
            }
            linux.seccomp = profile
            spec.linux = linux
        }

        return spec
    }

    /// A container's seccomp filter, or `nil` when it runs unfiltered. The
    /// default profile is resolved against that container's init-process
    /// capabilities, which is what runc installs for its execs too.
    private static func seccompProfile(_ resolved: ResolvedSeccomp, for config: ContainerConfiguration) -> LinuxSeccomp? {
        switch resolved {
        case .unconfined:
            return nil
        case .defaultProfile(let arch):
            return .defaultProfile(capabilities: config.process.toOCI().capabilities, arch: arch)
        case .profile(let profile):
            return profile
        }
    }

    static func guestRootfsPath(_ containerID: String) -> String {
        "/run/container/\(containerID)/rootfs"
    }

    static func guestSocketStagingPath(_ socketID: String) -> String {
        "/run/sockets/\(socketID).sock"
    }

    private static func guestVolumePath(_ volumeName: String) -> String {
        "/run/volumes/\(volumeName)"
    }
}

extension LinuxPod {
    /// Number of CPU cores allocated to the pod's VM.
    public var cpus: Int {
        vm.cpus
    }

    /// Amount of memory in bytes allocated for the pod's VM.
    public var memoryInBytes: UInt64 {
        vm.memoryInBytes
    }

    /// Network interfaces of the pod.
    public var interfaces: [any Interface] {
        config.interfaces
    }

    /// Add a container to the pod.
    ///
    /// When called before `create()`, the container is registered for setup during VM creation.
    /// When called after `create()`, the container is hotplugged into the running VM.
    /// If the underlying VMM does not support hotplug, an error is thrown.
    public func addContainer(
        _ id: String,
        rootfs: Mount,
        configuration: @Sendable @escaping (inout ContainerConfiguration) throws -> Void
    ) async throws {
        guard id.count <= Self.maxIDLength else {
            throw ContainerizationError(
                .invalidArgument,
                message: "container id length \(id.count) exceeds maximum of \(Self.maxIDLength) characters"
            )
        }
        try await self.state.withLock { state in
            guard state.containers[id] == nil else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "container with id \(id) already exists in pod"
                )
            }

            var config = ContainerConfiguration()
            try configuration(&config)

            // A container's own profile wins over the pod's. Resolved here so a
            // profile the runtime cannot install is rejected at add time,
            // before the VM boots or the container is hotplugged.
            let seccomp: ResolvedSeccomp
            if let override = config.seccompProfile {
                seccomp = try Self.resolveSeccomp(override, ociRuntimePath: self.config.ociRuntimePath)
            } else {
                seccomp = self.seccomp
            }

            // An OCI runtime needs a tmpfs on /dev. Written back into the stored
            // config so every later read of `container.config.mounts` sees the
            // rewrite, not just the VM mounts derived from it here.
            config.mounts = LinuxContainer.mountsForRuntime(
                config.mounts,
                ociRuntimePath: self.config.ociRuntimePath,
                containerID: id,
                logger: self.logger
            )

            let fileMountContext = try FileMountContext.prepare(mounts: config.mounts)

            switch state.phase {
            case .initialized:
                state.containers[id] = PodContainer(
                    id: id,
                    rootfs: rootfs,
                    config: config,
                    seccomp: seccomp,
                    state: .registered,
                    process: nil,
                    fileMountContext: fileMountContext
                )

            case .created(let createdState):
                let vm = createdState.vm

                var modifiedRootfs = rootfs
                modifiedRootfs.options.removeAll(where: { $0 == "ro" })

                let attachment = try await vm.hotplug(modifiedRootfs, id: id)

                var updatedFileMountContext = fileMountContext
                do {
                    let virtioFSMounts = fileMountContext.transformedMounts.filter {
                        if case .virtiofs(_) = $0.runtimeOptions { return true }
                        return false
                    }
                    if !virtioFSMounts.isEmpty {
                        try await vm.hotplugVirtioFS(virtioFSMounts, id: id)
                    }

                    let agent = try await vm.dialAgent()
                    do {
                        var mount = attachment.to
                        mount.destination = Self.guestRootfsPath(id)
                        try await agent.mount(mount)

                        // Filter out shared mounts — those are handled separately as
                        // pod volume bind mounts. Without it here, a container added to an
                        // already-created would add a duplicated mount into the shared VM.
                        let nonSharedMounts = fileMountContext.transformedMounts.filter {
                            if case .shared = $0.runtimeOptions { return false }
                            return true
                        }
                        try vm.registerMounts(
                            id: id,
                            rootfs: attachment,
                            additionalMounts: nonSharedMounts
                        )

                        // Mount this container's additional virtiofs shares in the
                        // guest. create() does this for boot-time containers (the
                        // /run/virtiofs loop); the hotplug path must do the same or
                        // the container's bind mounts from /run/virtiofs/<tag> fail
                        // with ENOENT.
                        //
                        // Derive the tags from the additional mounts directly rather
                        // than from vm.mounts[id], so this is independent of the
                        // rootfs (which may be virtiofs or virtio-blk) and of mount
                        // ordering. The rootfs is mounted at /run/container/<id>/rootfs
                        // and is never consumed from /run/virtiofs.
                        let newVirtiofsTags = try virtioFSMounts.map { try hashFilePath(path: $0.source) }
                        if !newVirtiofsTags.isEmpty {
                            try await agent.mkdir(path: "/run/virtiofs", all: true, perms: 0o755)
                            if vm.virtiofsLayout == .perTag {
                                // Tags already mounted in the guest at boot or by a
                                // prior hotplug (i.e. present on another container).
                                let alreadyMounted = Set(
                                    vm.mounts
                                        .filter { $0.key != id }
                                        .values.flatMap { $0 }
                                        .filter { $0.type == "virtiofs" }
                                        .map { $0.source }
                                )
                                var seen: Set<String> = []
                                for tag in newVirtiofsTags
                                where !alreadyMounted.contains(tag) && seen.insert(tag).inserted {
                                    let dest = "/run/virtiofs/\(tag)"
                                    try await agent.mkdir(path: dest, all: true, perms: 0o755)
                                    try await agent.mount(
                                        ContainerizationOCI.Mount(
                                            type: "virtiofs",
                                            source: tag,
                                            destination: dest,
                                            options: []
                                        ))
                                }
                            } else if !state.unifiedVirtiofsMounted && vm.virtiofsLayout == .unified {
                                // Unified layout: one /run/virtiofs mount for the
                                // VM's lifetime, so mount it only if nothing has
                                // mounted it at boot or on an earlier hotplug.
                                try await agent.mount(
                                    ContainerizationOCI.Mount(
                                        type: "virtiofs",
                                        source: "virtiofs",
                                        destination: "/run/virtiofs",
                                        options: []
                                    ))
                                state.unifiedVirtiofsMounted = true
                            }
                        }

                        if fileMountContext.hasFileMounts {
                            let containerMounts = vm.mounts[id] ?? []
                            try await updatedFileMountContext.mountHoldingDirectories(
                                vmMounts: containerMounts,
                                agent: agent
                            )
                        }

                        if let dns = config.dns ?? self.config.dns {
                            try await agent.configureDNS(
                                config: dns,
                                location: Self.guestRootfsPath(id)
                            )
                        }

                        if let hosts = config.hosts ?? self.config.hosts {
                            try await agent.configureHosts(
                                config: hosts,
                                location: Self.guestRootfsPath(id)
                            )
                        }

                        for socket in config.sockets {
                            try await self.relayUnixSocket(
                                socket: socket,
                                containerID: id,
                                relayManager: createdState.relayManager,
                                agent: agent
                            )
                        }

                        try await agent.close()
                    } catch {
                        try? await agent.umount(path: Self.guestRootfsPath(id), flags: 0)
                        try? await agent.close()
                        throw error
                    }

                    state.containers[id] = PodContainer(
                        id: id,
                        rootfs: rootfs,
                        config: config,
                        seccomp: seccomp,
                        state: .created,
                        process: nil,
                        fileMountContext: updatedFileMountContext
                    )
                } catch {
                    try? await vm.releaseHotplug(id: id)
                    try? await vm.releaseVirtioFS(id: id)
                    throw error
                }

            case .errored(let err):
                throw err
            }
        }
    }

    /// Create and start the underlying pod's virtual machine and set up
    /// the runtime environment. All registered containers will have their
    /// rootfs mounted, but no init processes will be running.
    public func create() async throws {
        try await self.state.withLock { state in
            try state.phase.validateForCreate()

            // Build mountsByID for all containers.
            // Strip "ro" from rootfs options - we handle readonly via the OCI spec's
            // root.readonly field and remount in vmexec after setup is complete.
            // Use transformedMounts from fileMountContext (file mounts become directory shares).
            var mountsByID: [String: [Mount]] = [:]
            for (id, container) in state.containers {
                var modifiedRootfs = container.rootfs
                modifiedRootfs.options.removeAll(where: { $0 == "ro" })
                // Filter out shared mounts — those are handled separately as pod volume bind mounts.
                let containerMounts = container.fileMountContext.transformedMounts.filter {
                    if case .shared = $0.runtimeOptions { return false }
                    return true
                }
                mountsByID[id] = [modifiedRootfs] + containerMounts
            }

            // Validate pod volume names are unique.
            var volumeNames = Set<String>()
            for volume in self.config.volumes {
                guard volumeNames.insert(volume.name).inserted else {
                    throw ContainerizationError(
                        .invalidArgument,
                        message: "duplicate pod volume name \"\(volume.name)\""
                    )
                }
            }

            // Validate that all shared mounts reference valid pod volume names.
            for (id, container) in state.containers {
                for mount in container.config.mounts {
                    if case .shared = mount.runtimeOptions {
                        guard volumeNames.contains(mount.source) else {
                            throw ContainerizationError(
                                .invalidArgument,
                                message: "container \(id) references unknown pod volume \"\(mount.source)\""
                            )
                        }
                    }
                }
            }
            let podVolumeMounts = self.config.volumes.map { $0.toMount() }
            if !podVolumeMounts.isEmpty {
                mountsByID[self.id] = podVolumeMounts
            }

            // Capture into an immutable `let` so the value is safely usable
            // from the concurrent `withAgent` closure below. The container
            // path makes the same decision in LinuxContainer.create — CH
            // only attaches a virtiofs device when shares are configured,
            // so mounting an unbacked /run/virtiofs would fail with EINVAL
            // on the CH backend.
            let hasVirtiofsMount = mountsByID.values.contains { mounts in
                mounts.contains { mount in
                    if case .virtiofs = mount.runtimeOptions { return true }
                    return false
                }
            }

            var vmConfig = VMConfiguration(
                cpus: self.vm.cpus,
                memoryInBytes: self.vm.memoryInBytes,
                interfaces: self.config.interfaces,
                mountsByID: mountsByID,
                bootLog: self.config.bootLog,
                nestedVirtualization: self.config.virtualization
            )
            vmConfig.extensions = self.config.extensions
            let creationConfig = StandardVMConfig(configuration: vmConfig)
            let vm = try await self.vmm.create(config: creationConfig)
            let relayManager = UnixSocketRelayManager(vm: vm)
            try await vm.start()

            do {
                let containers = state.containers
                let shareProcessNamespace = self.config.shareProcessNamespace
                let pauseProcessHolder = Mutex<LinuxProcess?>(nil)
                let fileMountContextUpdates = Mutex<[String: FileMountContext]>([:])

                try await vm.withAgent { agent in
                    try await agent.standardSetup()

                    // Mount the unified virtiofs share at /run/virtiofs only
                    // when at least one container has a virtiofs mount. VZ
                    // tolerates the unbacked mount; CH does not.
                    if hasVirtiofsMount {
                        try await agent.mkdir(path: "/run/virtiofs", all: true, perms: 0o755)
                        if vm.virtiofsLayout == .perTag {
                            // CH backend: one virtio-fs device per source-hash
                            // tag, so mount each tag separately at
                            // /run/virtiofs/<tag>. See LinuxContainer for the
                            // VZ vs. CH model split.
                            var seenTags: Set<String> = []
                            for (_, attached) in vm.mounts {
                                for entry in attached where entry.type == "virtiofs" {
                                    guard seenTags.insert(entry.source).inserted else { continue }
                                    let dest = "/run/virtiofs/\(entry.source)"
                                    try await agent.mkdir(path: dest, all: true, perms: 0o755)
                                    try await agent.mount(
                                        ContainerizationOCI.Mount(
                                            type: "virtiofs",
                                            source: entry.source,
                                            destination: dest,
                                            options: []
                                        ))
                                }
                            }
                        } else {
                            try await agent.mount(
                                ContainerizationOCI.Mount(
                                    type: "virtiofs",
                                    source: "virtiofs",
                                    destination: "/run/virtiofs",
                                    options: []
                                ))
                        }
                    }

                    // Create pause container if PID namespace sharing is enabled
                    if shareProcessNamespace {
                        let pauseID = "pause-\(self.id)"
                        let pauseRootfsPath = "/run/container/\(pauseID)/rootfs"

                        // Bind mount /sbin into the pause container rootfs.
                        // This is where the guest agent lives.
                        try await agent.mount(
                            ContainerizationOCI.Mount(
                                type: "",
                                source: "/sbin",
                                destination: "\(pauseRootfsPath)/sbin",
                                options: ["bind"]
                            ))

                        var pauseSpec = Self.createDefaultRuntimeSpec(pauseID, podID: self.id)
                        pauseSpec.process?.args = ["/sbin/vminitd", "pause"]
                        pauseSpec.hostname = ""
                        pauseSpec.mounts = LinuxContainer.defaultMounts().map {
                            ContainerizationOCI.Mount(
                                type: $0.type,
                                source: $0.source,
                                destination: $0.destination,
                                options: $0.options
                            )
                        }
                        pauseSpec.linux?.namespaces = [
                            LinuxNamespace(type: .cgroup),
                            LinuxNamespace(type: .ipc),
                            LinuxNamespace(type: .mount),
                            LinuxNamespace(type: .pid),
                            LinuxNamespace(type: .uts),
                        ]

                        // Create LinuxProcess for pause container. It stays on
                        // vmexec under any pod runtime: its rootfs is a bind of
                        // the guest's /sbin, not an image, and the containers
                        // join its PID namespace by path either way. vmexec
                        // ignores spec.linux.seccomp, so it runs unfiltered.
                        let process = LinuxProcess(
                            pauseID,
                            containerID: pauseID,
                            spec: pauseSpec,
                            io: LinuxProcess.Stdio(stdin: nil, stdout: nil, stderr: nil),
                            portAllocator: self.hostVsockPorts,
                            ociRuntimePath: nil,
                            agent: agent,
                            vm: vm,
                            logger: self.logger
                        )

                        try await process.start()
                        pauseProcessHolder.withLock { $0 = process }

                        self.logger?.debug("Pause container started", metadata: ["pid": "\(process.pid)"])
                    }

                    // Mount all container rootfs
                    for (_, container) in containers {
                        guard let attachments = vm.mounts[container.id], let rootfsAttachment = attachments.first else {
                            throw ContainerizationError(.notFound, message: "rootfs mount not found for container \(container.id)")
                        }
                        var rootfs = rootfsAttachment.to
                        rootfs.destination = Self.guestRootfsPath(container.id)
                        try await agent.mount(rootfs)
                    }

                    // Mount file mount holding directories under /run for each container.
                    for (id, container) in containers {
                        if container.fileMountContext.hasFileMounts {
                            var ctx = container.fileMountContext
                            let containerMounts = vm.mounts[id] ?? []
                            try await ctx.mountHoldingDirectories(
                                vmMounts: containerMounts,
                                agent: agent
                            )
                            fileMountContextUpdates.withLock { $0[id] = ctx }
                        }
                    }

                    // Mount pod-level volumes.
                    let podVolumeAttachments = vm.mounts[self.id] ?? []
                    for (index, volume) in self.config.volumes.enumerated() {
                        guard index < podVolumeAttachments.count else {
                            throw ContainerizationError(
                                .notFound,
                                message: "attached filesystem not found for pod volume \"\(volume.name)\""
                            )
                        }
                        let attachment = podVolumeAttachments[index]
                        let guestPath = Self.guestVolumePath(volume.name)

                        // create() mounts every virtiofs tag at /run/virtiofs/<tag> on both VZ and CH.
                        if case .virtiofs(_, let readOnly) = volume.source {
                            try await agent.mount(
                                ContainerizationOCI.Mount(
                                    type: "",
                                    source: "/run/virtiofs/\(attachment.source)",
                                    destination: guestPath,
                                    options: readOnly ? ["bind", "ro"] : ["bind"]
                                ))
                            continue
                        }

                        try await agent.mount(
                            ContainerizationOCI.Mount(
                                type: volume.format,
                                source: attachment.source,
                                destination: guestPath,
                                options: attachment.options
                            ))
                    }

                    // Start up unix socket relays for each container
                    for (_, container) in containers {
                        for socket in container.config.sockets {
                            try await self.relayUnixSocket(
                                socket: socket,
                                containerID: container.id,
                                relayManager: relayManager,
                                agent: agent
                            )
                        }
                    }

                    // For every interface asked for:
                    // 1. Add the address requested
                    // 2. Online the adapter
                    // 3. For the first interface, add the default route
                    var defaultRouteSet = false
                    for (index, i) in self.interfaces.enumerated() {
                        let name = "eth\(index)"
                        try await agent.setupInterface(
                            i,
                            name: name,
                            setDefaultRoute: !defaultRouteSet,
                            logger: self.logger
                        )
                        defaultRouteSet = true
                    }

                    // Setup /etc/resolv.conf and /etc/hosts for each container.
                    // Container-level config takes precedence over pod-level config.
                    for (_, container) in containers {
                        if let dns = container.config.dns ?? self.config.dns {
                            try await agent.configureDNS(
                                config: dns,
                                location: Self.guestRootfsPath(container.id)
                            )
                        }
                        if let hosts = container.config.hosts ?? self.config.hosts {
                            try await agent.configureHosts(
                                config: hosts,
                                location: Self.guestRootfsPath(container.id)
                            )
                        }
                    }

                    // The VM root's /etc/resolv.conf links to /run/etc/resolv.conf.
                    if let dns = self.config.dns {
                        try await agent.configureDNS(config: dns, location: "/run")
                    }
                }

                state.pauseProcess = pauseProcessHolder.withLock { $0 }
                state.unifiedVirtiofsMounted = hasVirtiofsMount && vm.virtiofsLayout == .unified

                // Apply file mount context updates.
                let updates = fileMountContextUpdates.withLock { $0 }
                for (id, ctx) in updates {
                    state.containers[id]?.fileMountContext = ctx
                }

                // Transition all containers to created state
                for id in state.containers.keys {
                    state.containers[id]?.state = .created
                }

                state.phase = .created(.init(vm: vm, relayManager: relayManager))
            } catch {
                try? await relayManager.stopAll()
                try? await vm.stop()
                state.phase.setErrored(error: error)
                throw error
            }
        }
    }

    /// Start a container's initial process.
    public func startContainer(_ containerID: String) async throws {
        try await self.state.withLock { state in
            let createdState = try state.phase.createdState("startContainer")

            guard var container = state.containers[containerID] else {
                throw ContainerizationError(
                    .notFound,
                    message: "container \(containerID) not found in pod"
                )
            }

            guard container.state == .created else {
                throw ContainerizationError(
                    .invalidState,
                    message: "container \(containerID) must be in created state to start"
                )
            }

            let agent = try await createdState.vm.dialAgent()
            do {
                var spec = try self.generateRuntimeSpec(
                    containerID: containerID,
                    config: container.config,
                    rootfs: container.rootfs,
                    seccomp: container.seccomp,
                    purpose: .containerInit
                )
                // We don't need the rootfs, nor do OCI runtimes want it included.
                // Also filter out file mount holding directories - we mount those separately under /run.
                // Transform virtiofs mounts to bind mounts from /run/virtiofs/{tag}
                let containerMounts = createdState.vm.mounts[containerID] ?? []
                let holdingTags = container.fileMountContext.holdingDirectoryTags
                var mounts: [ContainerizationOCI.Mount] =
                    containerMounts.dropFirst()
                    .filter { !holdingTags.contains($0.source) }
                    .map { attached -> ContainerizationOCI.Mount in
                        if attached.type == "virtiofs" {
                            // Transform to bind mount from holding directory
                            return ContainerizationOCI.Mount(
                                type: "none",
                                source: "/run/virtiofs/\(attached.source)",
                                destination: attached.destination,
                                options: ["bind"] + attached.options
                            )
                        }
                        return attached.to
                    }
                    + container.fileMountContext.ociBindMounts()

                // When useInit is enabled, bind mount vminitd from the VM's filesystem
                // into the container so it can be executed.
                if container.config.useInit {
                    mounts.append(
                        ContainerizationOCI.Mount(
                            type: "bind",
                            source: "/sbin/vminitd",
                            destination: "/.cz-init",
                            options: ["bind", "ro"]
                        ))
                }

                // Bind mount staged sockets into the container. Sockets relayed
                // .into the container are created in a staging directory outside
                // the rootfs to avoid symlink traversal and mount shadowing.
                for socket in container.config.sockets where socket.direction == .into {
                    mounts.append(
                        ContainerizationOCI.Mount(
                            type: "bind",
                            source: Self.guestSocketStagingPath(socket.id),
                            destination: socket.destination.path,
                            options: ["bind"]
                        ))
                }

                // Bind mount pod volumes into the container.
                // A subpath travels as a mount option; the guest agent resolves it
                // beneath the volume and replaces the source (see `VolumeSubpath`).
                for mount in container.config.mounts {
                    guard case .shared(let subpath) = mount.runtimeOptions else {
                        continue
                    }

                    var options = ["bind"] + mount.options
                    if let subpath {
                        options.append(VolumeSubpath.toMountOption(subpath))
                    }

                    mounts.append(
                        ContainerizationOCI.Mount(
                            type: "none",
                            source: Self.guestVolumePath(mount.source),
                            destination: mount.destination,
                            options: options
                        ))
                }

                spec.mounts = cleanAndSortMounts(mounts)

                // Configure namespaces for the container
                var namespaces: [LinuxNamespace] = [
                    LinuxNamespace(type: .cgroup),
                    LinuxNamespace(type: .ipc),
                    LinuxNamespace(type: .mount),
                    LinuxNamespace(type: .uts),
                ]

                // Either join pause container's pid ns or create a new one
                if self.config.shareProcessNamespace, let pausePID = state.pauseProcess?.pid {
                    let nsPath = "/proc/\(pausePID)/ns/pid"

                    self.logger?.debug(
                        "Container joining pause PID namespace",
                        metadata: [
                            "container": "\(containerID)",
                            "pausePID": "\(pausePID)",
                            "nsPath": "\(nsPath)",
                        ])

                    namespaces.append(LinuxNamespace(type: .pid, path: nsPath))
                } else {
                    namespaces.append(LinuxNamespace(type: .pid))
                }

                spec.linux?.namespaces = namespaces

                let stdio = IOUtil.setup(
                    portAllocator: self.hostVsockPorts,
                    stdin: container.config.process.stdin,
                    stdout: container.config.process.stdout,
                    stderr: container.config.process.stderr
                )

                let process = LinuxProcess(
                    containerID,
                    containerID: containerID,
                    spec: spec,
                    io: stdio,
                    portAllocator: self.hostVsockPorts,
                    ociRuntimePath: self.config.ociRuntimePath,
                    agent: agent,
                    vm: createdState.vm,
                    logger: self.logger
                )
                try await process.start()

                container.process = process
                container.state = .started
                state.containers[containerID] = container
            } catch {
                try? await agent.close()
                throw error
            }
        }
    }

    /// Stop a container from executing.
    public func stopContainer(_ containerID: String) async throws {
        try await self.state.withLock { state in
            let createdState = try state.phase.createdState("stopContainer")

            guard var container = state.containers[containerID] else {
                throw ContainerizationError(
                    .notFound,
                    message: "container \(containerID) not found in pod"
                )
            }

            // Allow stop to be called multiple times
            if container.state == .stopped {
                return
            }

            // A failed release can already have removed part of the rootfs.
            // Allow stop to retry, but never start the container in that state.
            if container.state == .created || container.state == .stopping {
                container.state = .stopping
                state.containers[containerID] = container
                try await createdState.vm.releaseHotplug(id: containerID)
                try await createdState.vm.releaseVirtioFS(id: containerID)

                container.state = .stopped
                state.containers[containerID] = container
                return
            }

            guard container.state == .started, let process = container.process else {
                throw ContainerizationError(
                    .invalidState,
                    message: "container \(containerID) must be in started state to stop"
                )
            }

            do {
                // Check if the vm is even still running
                if createdState.vm.state == .stopped {
                    container.state = .stopped
                    state.containers[containerID] = container
                    return
                }

                try await process.kill(.kill)
                try await process.wait(timeoutInSeconds: 3)

                try await createdState.vm.withAgent { agent in
                    // Unmount the rootfs
                    try await agent.umount(
                        path: Self.guestRootfsPath(containerID),
                        flags: 0
                    )
                }

                // Release the hotplug device and virtiofs shares so they can be reused by new containers
                try await createdState.vm.releaseHotplug(id: containerID)
                try await createdState.vm.releaseVirtioFS(id: containerID)

                // Clean up the process resources
                try await process.delete()

                container.process = nil
                container.state = .stopped
                state.containers[containerID] = container
            } catch {
                // Try to release the hotplug device and virtiofs shares even on error
                try? await createdState.vm.releaseHotplug(id: containerID)
                try? await createdState.vm.releaseVirtioFS(id: containerID)

                container.state = .errored
                container.process = nil
                state.containers[containerID] = container

                throw error
            }
        }
    }

    /// Attaches and mounts a pod volume while the pod is running, as create()
    /// does for volumes declared in the configuration. Containers reference it
    /// via `Mount.sharedMount(name:destination:)`, and stop() unmounts it.
    public func attachVolume(_ volume: PodVolume) async throws {
        try await self.state.withLock { state in
            let createdState = try state.phase.createdState("attach volume")
            guard createdState.vm.state == .running else {
                throw ContainerizationError(
                    .invalidState,
                    message: "failed to attach volume: the pod's virtual machine is not running"
                )
            }
            let declared = self.config.volumes.contains { $0.name == volume.name }
            let attached = state.attachedVolumes.contains { $0.name == volume.name }
            guard !declared && !attached else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "duplicate pod volume name \"\(volume.name)\""
                )
            }

            let destination = Self.guestVolumePath(volume.name)
            switch volume.source {
            case .tmpfs(let sizeBytes):
                let options: [String]
                if let sizeBytes {
                    options = ["size=\(sizeBytes)"]
                } else {
                    options = []
                }
                try await createdState.vm.withAgent { agent in
                    try await agent.mount(
                        ContainerizationOCI.Mount(
                            type: "tmpfs",
                            source: "tmpfs",
                            destination: destination,
                            options: options
                        ))
                }
            case .diskImage(let path, let readOnly):
                let attachment = try await createdState.vm.hotplug(
                    .block(
                        format: volume.format,
                        source: path.absolutePath(),
                        destination: destination,
                        options: readOnly ? ["ro"] : []
                    ),
                    id: "pod-volume-\(volume.name)"
                )
                do {
                    try await createdState.vm.withAgent { agent in
                        try await agent.mount(
                            ContainerizationOCI.Mount(
                                type: volume.format,
                                source: attachment.source,
                                destination: destination,
                                options: attachment.options
                            ))
                    }
                } catch {
                    try? await createdState.vm.releaseHotplug(id: "pod-volume-\(volume.name)")
                    throw error
                }
            case .nbd, .virtiofs:
                throw ContainerizationError(
                    .unsupported,
                    message: "attaching nbd and virtiofs pod volumes at runtime is not supported"
                )
            }
            state.attachedVolumes.append(volume)
        }
    }

    /// Stop the pod's VM and all containers.
    ///
    /// Stopping a pod with nothing running (already stopped, or never
    /// created) is a no-op. A pod in the errored state throws its error.
    public func stop() async throws {
        try await self.state.withLock { state in
            if case .initialized = state.phase {
                return
            }
            let createdState = try state.phase.createdState("stop")

            do {
                try await createdState.relayManager.stopAll()

                // Stop all containers
                let containerIDs = Array(state.containers.keys)

                for containerID in containerIDs {
                    // Stop the container inline
                    guard var container = state.containers[containerID] else {
                        continue
                    }

                    if container.state == .stopped {
                        continue
                    }

                    if let process = container.process, container.state == .started {
                        if createdState.vm.state != .stopped {
                            try? await process.kill(.kill)
                            _ = try? await process.wait(timeoutInSeconds: 3)

                            try? await createdState.vm.withAgent { agent in
                                try await agent.umount(
                                    path: Self.guestRootfsPath(containerID),
                                    flags: 0
                                )
                            }
                        }

                        try? await process.delete()
                        container.process = nil
                        container.state = .stopped

                        state.containers[containerID] = container
                    }
                }

                // Unmount pod-level volumes.
                let podVolumes = self.config.volumes + state.attachedVolumes
                if createdState.vm.state != .stopped && !podVolumes.isEmpty {
                    try? await createdState.vm.withAgent { agent in
                        for volume in podVolumes {
                            try? await agent.umount(
                                path: Self.guestVolumePath(volume.name),
                                flags: 0
                            )
                        }
                    }
                }

                try await createdState.vm.stop()
                state.phase = .initialized
            } catch {
                try? await createdState.vm.stop()
                state.phase.setErrored(error: error)
                throw error
            }
        }
    }

    /// Send a signal to a container.
    public func killContainer(_ containerID: String, signal: Signal) async throws {
        try await self.state.withLock { state in
            guard let container = state.containers[containerID], let process = container.process else {
                throw ContainerizationError(
                    .notFound,
                    message: "container \(containerID) not found or not started"
                )
            }
            try await process.kill(signal)
        }
    }

    /// Wait for a container to exit. Returns the exit code.
    @discardableResult
    public func waitContainer(_ containerID: String, timeoutInSeconds: Int64? = nil) async throws -> ExitStatus {
        let process = try await self.state.withLock { state in
            guard let container = state.containers[containerID], let process = container.process else {
                throw ContainerizationError(
                    .notFound,
                    message: "container \(containerID) not found or not started"
                )
            }
            return process
        }
        return try await process.wait(timeoutInSeconds: timeoutInSeconds)
    }

    /// Resize a container's terminal (if one was requested).
    public func resizeContainer(_ containerID: String, to: Terminal.Size) async throws {
        try await self.state.withLock { state in
            guard let container = state.containers[containerID], let process = container.process else {
                throw ContainerizationError(
                    .notFound,
                    message: "container \(containerID) not found or not started"
                )
            }
            try await process.resize(to: to)
        }
    }

    /// Execute a new process in a container.
    public func execInContainer(
        _ containerID: String,
        processID: String,
        configuration: @Sendable @escaping (inout LinuxProcessConfiguration) throws -> Void
    ) async throws -> LinuxProcess {
        try await self.state.withLock { state in
            let createdState = try state.phase.createdState("execInContainer")

            guard let container = state.containers[containerID] else {
                throw ContainerizationError(
                    .notFound,
                    message: "container \(containerID) not found in pod"
                )
            }

            guard container.state == .started else {
                throw ContainerizationError(
                    .invalidState,
                    message: "container \(containerID) must be started to exec"
                )
            }

            var spec = try self.generateRuntimeSpec(
                containerID: containerID,
                config: container.config,
                rootfs: container.rootfs,
                seccomp: container.seccomp,
                purpose: .exec
            )
            // Inherit environment variables, working directory, user, capabilities, rlimits from container process.
            // Reset: process arguments, terminal, stdio as these are not supposed to be inherited.
            var config = container.config.process
            config.arguments = []
            config.terminal = false
            config.stdin = nil
            config.stdout = nil
            config.stderr = nil
            try configuration(&config)
            spec.process = config.toOCI()

            let stdio = IOUtil.setup(
                portAllocator: self.hostVsockPorts,
                stdin: config.stdin,
                stdout: config.stdout,
                stderr: config.stderr
            )
            let agent = try await createdState.vm.dialAgent()
            let process = LinuxProcess(
                processID,
                containerID: containerID,
                spec: spec,
                io: stdio,
                portAllocator: self.hostVsockPorts,
                ociRuntimePath: self.config.ociRuntimePath,
                agent: agent,
                vm: createdState.vm,
                logger: self.logger
            )
            return process
        }
    }

    /// List all container IDs in the pod.
    public func listContainers() async -> [String] {
        await self.state.withLock { state in
            Array(state.containers.keys)
        }
    }

    /// Get statistics for containers in the pod.
    public func statistics(containerIDs: [String]? = nil, categories: StatCategory = .all) async throws -> [ContainerStatistics] {
        let (createdState, ids) = try await self.state.withLock { state in
            let createdState = try state.phase.createdState("statistics")
            let ids = containerIDs ?? Array(state.containers.keys)
            return (createdState, ids)
        }

        let stats = try await createdState.vm.withAgent { agent in
            try await agent.containerStatistics(containerIDs: ids, categories: categories)
        }

        return stats
    }

    /// Dial a vsock port in the pod's VM.
    public func dialVsock(port: UInt32) async throws -> FileHandle {
        try await self.state.withLock { state in
            let createdState = try state.phase.createdState("dialVsock")
            return try await createdState.vm.dial(port)
        }
    }

    /// Provides scoped access to the underlying virtual machine instance.
    ///
    /// Most users should prefer the higher level APIs on ``LinuxPod``
    /// directly. This is intended for advanced use cases that need to interact
    /// with the virtual machine outside of the pod abstraction.
    public func withVirtualMachineInstance<T: Sendable>(
        _ fn: @Sendable (any VirtualMachineInstance) async throws -> T
    ) async throws -> T {
        let vm = try await self.state.withLock { state in
            try state.phase.createdState("withVirtualMachineInstance").vm
        }
        return try await fn(vm)
    }

    // Perform filesystem operations in a container.
    public func filesystemOperation(_ containerID: String, operation: FilesystemOperation, path: String) async throws {
        let vm = try await self.state.withLock { state in
            let createdState = try state.phase.createdState("filesystemOperation")

            guard let container = state.containers[containerID] else {
                throw ContainerizationError(
                    .notFound,
                    message: "container \(containerID) not found in pod"
                )
            }
            guard container.state == .started else {
                throw ContainerizationError(
                    .invalidState,
                    message: "container \(containerID) must be started to perform filesystem operations"
                )
            }

            return createdState.vm
        }

        try await vm.withAgent { agent in
            guard let vminitd = agent as? Vminitd else {
                throw ContainerizationError(.unsupported, message: "filesystemOperation requires Vminitd agent")
            }
            try await vminitd.filesystemOperation(operation: operation, path: path, containerID: containerID)
        }
    }

    /// Perform a filesystem operation on the pod volume `volumeName` at its mount point in the guest.
    public func filesystemOperation(volume volumeName: String, operation: FilesystemOperation) async throws {
        let vm = try await self.state.withLock { state in
            let createdState = try state.phase.createdState("filesystemOperation")
            var volume = self.config.volumes.first { $0.name == volumeName }
            if volume == nil {
                volume = state.attachedVolumes.first { $0.name == volumeName }
            }
            guard let volume else {
                throw ContainerizationError(
                    .notFound,
                    message: "pod volume \"\(volumeName)\" not found"
                )
            }

            switch volume.source {
            case .diskImage, .nbd:
                break
            case .tmpfs, .virtiofs:
                throw ContainerizationError(
                    .unsupported,
                    message: "filesystem operations are not supported on tmpfs or virtiofs volumes"
                )
            }
            return createdState.vm
        }

        try await vm.withAgent { agent in
            guard let vminitd = agent as? Vminitd else {
                throw ContainerizationError(.unsupported, message: "filesystemOperation requires Vminitd agent")
            }
            try await vminitd.filesystemOperation(operation: operation, path: Self.guestVolumePath(volumeName))
        }
    }

    /// Close a container's standard input to signal no more input is arriving.
    public func closeContainerStdin(_ containerID: String) async throws {
        try await self.state.withLock { state in
            guard let container = state.containers[containerID], let process = container.process else {
                throw ContainerizationError(
                    .notFound,
                    message: "container \(containerID) not found or not started"
                )
            }
            try await process.closeStdin()
        }
    }

    /// Relay a unix socket for a container.
    public func relayUnixSocket(_ containerID: String, socket: UnixSocketConfiguration) async throws {
        try await self.state.withLock { state in
            let createdState = try state.phase.createdState("relayUnixSocket")

            guard let _ = state.containers[containerID] else {
                throw ContainerizationError(
                    .notFound,
                    message: "container \(containerID) not found in pod"
                )
            }

            try await createdState.vm.withAgent { agent in
                try await self.relayUnixSocket(
                    socket: socket,
                    containerID: containerID,
                    relayManager: createdState.relayManager,
                    agent: agent
                )
            }
        }
    }

    private func relayUnixSocket(
        socket: UnixSocketConfiguration,
        containerID: String,
        relayManager: UnixSocketRelayManager,
        agent: any VirtualMachineAgent
    ) async throws {
        guard let relayAgent = agent as? SocketRelayAgent else {
            throw ContainerizationError(
                .unsupported,
                message: "VirtualMachineAgent does not support relaySocket surface"
            )
        }

        var socket = socket

        // Adjust paths to be relative to the container's rootfs
        let rootInGuest = URL(filePath: Self.guestRootfsPath(containerID))

        let port: UInt32
        if socket.direction == .into {
            // Held for the lifetime of the relay, so it is deliberately never
            // released — the relay manager outlives this call.
            port = self.hostVsockPorts.allocate()
            socket.destination = URL(filePath: Self.guestSocketStagingPath(socket.id))
        } else {
            port = self.guestVsockPorts.wrappingAdd(1, ordering: .relaxed).oldValue
            socket.source = rootInGuest.appending(path: socket.source.path)
        }

        try await relayManager.start(port: port, socket: socket)
        try await relayAgent.relaySocket(port: port, configuration: socket)
    }
}
