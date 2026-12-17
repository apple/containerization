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

#if os(Linux)

import CoreCgroup
import CoreSystem
import CoreOCI
import CoreShim
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import SystemPackage

#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

struct RunCommand {
    /// Path to an OCI bundle.
    let bundlePath: String

    func run() throws {
        do {
            let spec: CoreOCI.Spec
            do {
                let bundle = try CoreOCI.Bundle.load(path: URL(filePath: bundlePath))
                spec = try bundle.loadConfig()
            } catch {
                throw App.Failure(message: "failed to load OCI bundle at \(bundlePath): \(error)")
            }
            try execInNamespace(spec: spec)
        } catch {
            App.writeError(error)
            throw error
        }
    }

    private func childRootSetup(
        rootfs: CoreOCI.Root,
        mounts: [CoreOCI.Mount],
        devices: [CoreOCI.LinuxDevice]
    ) throws {
        // setup rootfs
        try prepareRoot(rootfs: rootfs.path)
        try mountRootfs(rootfs: rootfs.path, mounts: mounts, devices: devices)
        try setDevSymlinks(rootfs: rootfs.path)

        try pivotRoot(rootfs: rootfs.path)

        // Remount ro if requested.
        if rootfs.readonly {
            try self.remountRootfsReadOnly()
        }

        try reOpenDevNull()
    }

    /// Mask paths per OCI `linux.maskedPaths`. Files (and any non-directory)
    /// get `/dev/null` bind-mounted on top; directories get an empty read-only
    /// tmpfs. Missing paths are skipped silently — matches runc's `maskPath`.
    private func applyMaskedPaths(_ paths: [String]) throws {
        for path in paths {
            var st = stat()
            if unsafe stat(path, &st) != 0 {
                if errno == ENOENT {
                    continue
                }
                throw App.Errno(stage: "stat(\(path)) for mask")
            }

            if (st.st_mode & S_IFMT) == S_IFDIR {
                // Match runc: mask directories with a read-only tmpfs. MS_RDONLY
                // is what actually prevents writes into the masked dir; a
                // `size=0k` option would be a no-op (the kernel treats tmpfs
                // size=0 as "no limit", not an empty filesystem).
                guard unsafe mount("tmpfs", path, "tmpfs", UInt(MS_RDONLY | MS_NOSUID | MS_NODEV | MS_NOEXEC), nil) == 0 else {
                    throw App.Errno(stage: "mount(tmpfs mask \(path))")
                }
            } else {
                guard unsafe mount("/dev/null", path, "bind", UInt(MS_BIND), nil) == 0 else {
                    throw App.Errno(stage: "mount(bind /dev/null -> \(path))")
                }
            }
        }
    }

    /// Make paths read-only per OCI `linux.readonlyPaths` by bind-mounting
    /// each onto itself and remounting with `MS_RDONLY` plus the path's
    /// existing `statfs` flags (e.g. nosuid, nodev, noexec). Missing paths are
    /// skipped silently — matches runc's `readonlyPath`.
    private func applyReadonlyPaths(_ paths: [String]) throws {
        for path in paths {
            var st = stat()
            if unsafe stat(path, &st) != 0 {
                if errno == ENOENT {
                    continue
                }
                throw App.Errno(stage: "stat(\(path)) for readonly")
            }

            guard unsafe mount(path, path, "", UInt(MS_BIND | MS_REC), nil) == 0 else {
                throw App.Errno(stage: "mount(bind \(path))")
            }

            var s = statfs()
            guard unsafe statfs(path, &s) == 0 else {
                throw App.Errno(stage: "statfs(\(path))")
            }
            let flags = UInt(MS_BIND | MS_REMOUNT | MS_RDONLY) | UInt(s.f_flags)

            guard unsafe mount("", path, "", flags, "") == 0 else {
                throw App.Errno(stage: "mount remount-ro \(path)")
            }
        }
    }

    private func remountRootfsReadOnly() throws {
        var flags = UInt(MS_BIND | MS_REMOUNT | MS_RDONLY)

        let ret = unsafe mount("", "/", "", flags, "")
        if ret == 0 {
            return
        }

        var s = statfs()
        guard unsafe statfs("/", &s) == 0 else {
            throw App.Errno(stage: "statfs(/)")
        }
        flags |= UInt(s.f_flags)

        guard unsafe mount("", "/", "", flags, "") == 0 else {
            throw App.Errno(stage: "mount rootfs ro")
        }
    }

    private func childSetup(
        spec: CoreOCI.Spec,
        ackPipe: FileDescriptor,
        syncPipe: FileDescriptor
    ) throws {
        guard let process = spec.process else {
            throw App.Failure(message: "no process configuration found in runtime spec")
        }
        guard let root = spec.root else {
            throw App.Failure(message: "no root found in runtime spec")
        }

        try App.waitForAck(App.ackPid, on: ackPipe)

        guard unshare(CLONE_NEWCGROUP) == 0 else {
            throw App.Errno(stage: "unshare(cgroup)")
        }

        guard setsid() != -1 else {
            throw App.Errno(stage: "setsid()")
        }

        try childRootSetup(rootfs: root, mounts: spec.mounts, devices: spec.linux?.devices ?? [])

        if process.terminal {
            let pty = try App.setupConsole(syncPipe: syncPipe, ackPipe: ackPipe)
            try mountConsole(path: pty.slavePath)
            try pty.close()
        }

        if !spec.hostname.isEmpty {
            let errCode = spec.hostname.withCString { ptr in
                unsafe sethostname(ptr, spec.hostname.utf8.count)
            }
            guard errCode == 0 else {
                throw App.Errno(stage: "sethostname()")
            }
        }

        // Apply sysctls from the OCI spec.
        if let sysctls = spec.linux?.sysctl {
            for (key, value) in sysctls {
                let path = "/proc/sys/" + key.replacing(".", with: "/")
                let fd = unsafe open(path, O_WRONLY)
                guard fd >= 0 else {
                    throw App.Errno(stage: "sysctl open(\(path))")
                }
                defer { close(fd) }
                let bytes = Array(value.utf8)
                let written = unsafe write(fd, bytes, bytes.count)
                guard written == bytes.count else {
                    throw App.Errno(stage: "sysctl write(\(key)=\(value))")
                }
            }
        }

        // Apply OCI maskedPaths/readonlyPaths AFTER sysctls (writes to
        // /proc/sys/* would otherwise fail once /proc/sys is remounted ro)
        // and BEFORE the user/capability change (mount() requires
        // CAP_SYS_ADMIN, which we still have here as root). Mask runs first
        // so a path appearing in both lists is hidden, not just locked.
        try self.applyMaskedPaths(spec.linux?.maskedPaths ?? [])
        try self.applyReadonlyPaths(spec.linux?.readonlyPaths ?? [])

        try App.dropPrivilegesAndExec(process)
    }

    private func setupNamespaces(namespaces: [CoreOCI.LinuxNamespace]?) throws -> Int32 {
        var unshareFlags: Int32 = 0

        // Map namespace types to their corresponding CLONE flags
        let nsTypeToFlag: [CoreOCI.LinuxNamespaceType: Int32] = [
            .pid: CLONE_NEWPID,
            .mount: CLONE_NEWNS,
            .uts: CLONE_NEWUTS,
            .ipc: CLONE_NEWIPC,
            .user: CLONE_NEWUSER,
            .cgroup: CLONE_NEWCGROUP,
        ]

        guard let namespaces = namespaces else {
            return CLONE_NEWPID | CLONE_NEWNS | CLONE_NEWUTS
        }

        for ns in namespaces {
            guard let flag = nsTypeToFlag[ns.type] else {
                continue
            }

            if ns.path.isEmpty {
                unshareFlags |= flag
            } else {
                let fd = unsafe open(ns.path, O_RDONLY | O_CLOEXEC)
                guard fd >= 0 else {
                    throw App.Errno(stage: "open(\(ns.path))")
                }
                defer { close(fd) }

                guard setns(fd, flag) == 0 else {
                    throw App.Errno(stage: "setns(\(ns.path))")
                }
            }
        }

        return unshareFlags
    }

    private func execInNamespace(spec: CoreOCI.Spec) throws {
        let syncPipe = FileDescriptor(rawValue: 3)
        let ackPipe = FileDescriptor(rawValue: 4)

        let unshareFlags = try setupNamespaces(namespaces: spec.linux?.namespaces)

        guard unshare(unshareFlags) == 0 else {
            throw App.Errno(stage: "unshare(\(unshareFlags))")
        }

        let processID = fork()
        guard processID != -1 else {
            try? syncPipe.close()
            try? ackPipe.close()
            throw App.Errno(stage: "fork")
        }

        if processID == 0 {  // child
            try childSetup(spec: spec, ackPipe: ackPipe, syncPipe: syncPipe)
        } else {  // parent process
            // Setup cgroup before child enters cgroup namespace
            if let linux = spec.linux {
                let cgroupPath = linux.cgroupsPath
                if !cgroupPath.isEmpty {
                    let cgroupManager = try Cgroup2Manager.load(group: FilePath(cgroupPath))

                    if let resources = linux.resources {
                        try cgroupManager.applyResources(resources: resources)
                    }

                    try cgroupManager.addProcess(pid: processID)
                }
            }

            // Send our child's pid before we exit.
            try App.send(processID, on: syncPipe)
        }
    }

    /// Mounts the spec mounts and devices into the rootfs and points /dev/ptmx at /dev/pts/ptmx.
    private func mountRootfs(rootfs: String, mounts: [CoreOCI.Mount], devices: [CoreOCI.LinuxDevice]) throws {
        for m in mounts {
            let osMount = CoreSystem.Mount(type: m.type, source: m.source, target: m.destination, options: m.options)
            try osMount.mount(root: rootfs)
        }
        try bindDevices(rootfs: rootfs, devices: devices)

        let ptmx = rootfs + "/dev/ptmx"
        // A tmpfs /dev has no ptmx to remove.
        if unsafe remove(ptmx) != 0 && errno != ENOENT {
            throw App.Errno(stage: "remove(ptmx)")
        }
        guard unsafe symlink("pts/ptmx", ptmx) == 0 else {
            throw App.Errno(stage: "symlink(pts/ptmx)")
        }
    }

    /// Bind-mounts each guest device node at the same path in the rootfs,
    /// resolved within the rootfs, then remounts the bind read-only, nosuid
    /// and noexec. Writes to a device node do not need a writable mount.
    private func bindDevices(rootfs: String, devices: [CoreOCI.LinuxDevice]) throws {
        for device in devices {
            let bind = CoreSystem.Mount(type: "none", source: device.path, target: device.path, options: ["bind", "ro", "nosuid", "noexec"])
            do {
                try bind.mount(root: rootfs)
            } catch {
                throw App.Failure(message: "bind device \(device.path): \(error)")
            }
        }
    }

    private func prepareRoot(rootfs: String) throws {
        guard unsafe mount("", "/", "", UInt(MS_SLAVE | MS_REC), nil) == 0 else {
            throw App.Errno(stage: "mount(slave|rec)")
        }

        guard unsafe mount(rootfs, rootfs, "bind", UInt(MS_BIND | MS_REC), nil) == 0 else {
            throw App.Errno(stage: "mount(bind|rec)")
        }
    }

    private func setDevSymlinks(rootfs: String) throws {
        let links: [(src: String, dst: String)] = [
            ("/proc/self/fd", "/dev/fd"),
            ("/proc/self/fd/0", "/dev/stdin"),
            ("/proc/self/fd/1", "/dev/stdout"),
            ("/proc/self/fd/2", "/dev/stderr"),
            ("/dev/rtc0", "/dev/rtc"),
        ]

        let rootfsURL = URL(fileURLWithPath: rootfs)
        for (src, dst) in links {
            let dest = rootfsURL.appendingPathComponent(dst)
            guard unsafe symlink(src, dest.path) == 0 else {
                if errno == EEXIST {
                    continue
                }
                throw App.Errno(stage: "symlink(\(src) -> \(dest.path))")
            }
        }
    }

    private func reOpenDevNull() throws {
        let file = unsafe open("/dev/null", O_RDWR)
        guard file != -1 else {
            throw App.Errno(stage: "open(/dev/null)")
        }
        defer { close(file) }

        var devNullStat = stat()
        try withUnsafeMutablePointer(to: &devNullStat) { pointer in
            guard unsafe fstat(file, pointer) == 0 else {
                throw App.Errno(stage: "fstat(/dev/null)")
            }
        }

        for fd: Int32 in 0...2 {
            var fdStat = stat()
            try withUnsafeMutablePointer(to: &fdStat) { pointer in
                guard unsafe fstat(fd, pointer) == 0 else {
                    throw App.Errno(stage: "fstat(fd)")
                }
            }

            if fdStat.st_rdev == devNullStat.st_rdev {
                guard dup3(file, fd, 0) != -1 else {
                    throw App.Errno(stage: "dup3(null)")
                }
            }
        }
    }

    /// Pivots the rootfs of the calling process in the namespace to the provided
    /// rootfs in the argument.
    ///
    /// The pivot_root(".", ".") and unmount old root approach is exactly the same
    /// as runc's pivot root implementation in:
    /// https://github.com/opencontainers/runc/blob/main/libcontainer/rootfs_linux.go
    private func pivotRoot(rootfs: String) throws {
        let oldRoot = unsafe open("/", O_RDONLY | O_DIRECTORY)
        if oldRoot <= 0 {
            throw App.Errno(stage: "open(oldroot)")
        }
        defer { close(oldRoot) }

        let newRoot = unsafe open(rootfs, O_RDONLY | O_DIRECTORY)
        if newRoot <= 0 {
            throw App.Errno(stage: "open(newroot)")
        }
        defer { close(newRoot) }

        // change cwd to the new root
        guard fchdir(newRoot) == 0 else {
            throw App.Errno(stage: "fchdir(newroot)")
        }
        guard unsafe CZ_pivot_root(".", ".") == 0 else {
            throw App.Errno(stage: "pivot_root()")
        }
        // change cwd to the old root
        guard fchdir(oldRoot) == 0 else {
            throw App.Errno(stage: "fchdir(oldroot)")
        }
        // mount old root rslave so that unmount doesn't propagate back to outside
        // the namespace
        guard unsafe mount("", ".", "", UInt(MS_SLAVE | MS_REC), nil) == 0 else {
            throw App.Errno(stage: "mount(., slave|rec)")
        }
        // unmount old root
        guard unsafe umount2(".", Int32(MNT_DETACH)) == 0 else {
            throw App.Errno(stage: "umount(.)")
        }
        // switch cwd to the new root
        guard unsafe chdir("/") == 0 else {
            throw App.Errno(stage: "chdir(/)")
        }
    }

    private func mountConsole(path: String) throws {
        let console = "/dev/console"
        if unsafe access(console, F_OK) != 0 {
            let fd = unsafe open(console, O_RDWR | O_CREAT, mode_t(UInt16(0o600)))
            guard fd != -1 else {
                throw App.Errno(stage: "open(/dev/console)")
            }
            close(fd)
        }

        guard unsafe mount(path, console, "bind", UInt(MS_BIND), nil) == 0 else {
            throw App.Errno(stage: "mount(console)")
        }
    }
}

#endif
