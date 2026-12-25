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

import ContainerizationArchive
import ContainerizationExtras
import ContainerizationOS
import Foundation
import SystemPackage

private typealias Hardlinks = [FilePath: FilePath]

extension EXT4.Formatter {
    /// Unpack the provided archive on to the ext4 filesystem.
    ///
    /// `progress` receives the size of each unpacked file, and no totals.
    public func unpack(reader: ArchiveReader, progress: ProgressHandler? = nil) async throws {
        try await self.unpackEntries(reader: reader, progress: progress)
    }

    /// Unpack the provided archive on to the ext4 filesystem.
    ///
    /// `progress` receives the bytes read from the archive file. They add up to `archiveSize`, which the
    /// caller includes in the total it reports.
    package func unpack(reader: ArchiveReader, archiveSize: Int64, progress: ProgressHandler?) async throws {
        try await self.unpackEntries(reader: reader, archiveSize: archiveSize, progress: progress)
    }

    /// Unpack an archive at the source URL on to the ext4 filesystem.
    ///
    /// `progress` receives the size of the archive file as the total, and then the bytes read from it.
    public func unpack(
        source: URL,
        format: ContainerizationArchive.Format = .paxRestricted,
        compression: ContainerizationArchive.Filter = .gzip,
        progress: ProgressHandler? = nil
    ) async throws {
        let reader = try ArchiveReader(
            format: format,
            filter: compression,
            file: source
        )
        let archiveSize = try reader.fileSize()
        if let progress {
            await progress([.addTotalSize(archiveSize)])
        }
        try await self.unpackEntries(reader: reader, archiveSize: archiveSize, progress: progress)
    }

    /// Scan archive headers to count the total number of bytes in regular files
    /// and the total number of entries. This reads and decompresses the whole archive.
    public static func scanArchiveHeaders(
        format: ContainerizationArchive.Format,
        filter: ContainerizationArchive.Filter,
        file: URL
    ) throws -> (size: Int64, items: Int) {
        let reader = try ArchiveReader(format: format, filter: filter, file: file)
        var totalSize: Int64 = 0
        var totalItems: Int = 0
        for (entry, _) in reader.makeStreamingIterator() {
            try Task.checkCancellation()
            guard entry.path != nil else { continue }
            totalItems += 1
            if entry.fileType == .regular, entry.hardlink == nil, let size = entry.size {
                totalSize += Int64(size)
            }
        }
        try reader.throwIfStreamFailed()
        return (size: totalSize, items: totalItems)
    }

    /// Core unpack logic. When `progress` is nil the handler calls are skipped.
    /// The reported sizes are bytes read from the archive file if `archiveSize` is set, and file sizes otherwise.
    private func unpackEntries(reader: ArchiveReader, archiveSize: Int64? = nil, progress: ProgressHandler?) async throws {
        var hardlinks: Hardlinks = [:]
        // Allocate a single 128KiB reusable buffer for all files to minimize allocations
        // and reduce the number of read calls to libarchive.
        let bufferSize = 128 * 1024
        let reusableBuffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: bufferSize)
        defer { reusableBuffer.deallocate() }

        var reportedBytes: Int64 = 0
        for (entry, streamReader) in reader.makeStreamingIterator() {
            try Task.checkCancellation()
            if let progress, let archiveSize {
                let bytesRead = min(try reader.bytesRead(), archiveSize)
                if bytesRead > reportedBytes {
                    await progress([.addSize(bytesRead - reportedBytes)])
                    reportedBytes = bytesRead
                }
            }
            guard let pathEntry = entry.path else {
                continue
            }

            let path = try preProcessPath(s: pathEntry)

            if path.base.hasPrefix(".wh.") {
                if path.base == ".wh..wh..opq" {  // whiteout directory
                    do {
                        try self.unlink(path: path.dir, directoryWhiteout: true)
                    } catch EXT4.Formatter.Error.notDirectory {
                        // marked path is not a directory, so there is nothing to clear
                    }
                    if let progress {
                        await progress([.addItems(1)])
                    }
                    continue
                }
                let startIndex = path.base.index(path.base.startIndex, offsetBy: ".wh.".count)
                let filePath = String(path.base[startIndex...])
                let dir: FilePath = path.dir
                try self.unlink(path: dir.join(filePath))
                if let progress {
                    await progress([.addItems(1)])
                }
                continue
            }

            if let hardlink = entry.hardlink {
                hardlinks[path] = try preProcessPath(s: hardlink)
                if let progress {
                    await progress([.addItems(1)])
                }
                continue
            }
            let ts = FileTimestamps(
                access: entry.contentAccessDate, modification: entry.modificationDate, creation: entry.creationDate)
            switch entry.fileType {
            case .directory:
                try self.create(
                    path: path, mode: EXT4.Inode.Mode(.S_IFDIR, UInt16(entry.permissions)), ts: ts, uid: entry.owner,
                    gid: entry.group,
                    xattrs: entry.xattrs)
            case .regular:
                try self.create(
                    path: path, mode: EXT4.Inode.Mode(.S_IFREG, UInt16(entry.permissions)), ts: ts, buf: streamReader,
                    uid: entry.owner,
                    gid: entry.group, xattrs: entry.xattrs, fileBuffer: reusableBuffer)

                if let progress, archiveSize == nil, let size = entry.size {
                    await progress([.addSize(Int64(size))])
                }
            case .symbolicLink:
                var symlinkTarget: FilePath?
                if let target = entry.symlinkTarget {
                    symlinkTarget = FilePath(target)
                }
                try self.create(
                    path: path, link: symlinkTarget, mode: EXT4.Inode.Mode(.S_IFLNK, UInt16(entry.permissions)), ts: ts,
                    uid: entry.owner,
                    gid: entry.group, xattrs: entry.xattrs)
            default:
                if let progress {
                    await progress([.addItems(1)])
                }
                continue
            }

            if let progress {
                await progress([.addItems(1)])
            }
        }
        try reader.throwIfStreamFailed()
        guard hardlinks.acyclic else {
            throw UnpackError.circularLinks
        }
        for (path, _) in hardlinks {
            if let resolvedTarget = try hardlinks.resolve(path) {
                try self.link(link: path, target: resolvedTarget)
            }
        }
        // The last file and any padding after it have not been reported yet.
        if let progress, let archiveSize, archiveSize > reportedBytes {
            await progress([.addSize(archiveSize - reportedBytes)])
        }
    }

    private func preProcessPath(s: String) throws -> FilePath {
        // Normalize as a relative path (root stripped) before checking: lexicallyNormalized()
        // silently clamps an unresolvable leading ".." to "/" on an already-absolute path,
        // which would hide a traversal attempt instead of surfacing it as a leading
        // .parentDirectory component. Any ".." that survives normalization of the relative
        // form is a genuine attempt to escape above the image root.
        let relative = FilePath(root: nil, FilePath(s).components).lexicallyNormalized()
        if relative.components.first?.kind == .parentDirectory {
            throw UnpackError.pathTraversal(s)
        }
        return FilePath("/").pushing(relative)
    }
}

/// Common errors for unpacking an archive onto an ext4 filesystem.
public enum UnpackError: Swift.Error, CustomStringConvertible, Sendable, Equatable {
    /// The name is invalid.
    case invalidName(_ name: String)
    /// A circular link is found.
    case circularLinks
    /// The path attempts to traverse above the image root.
    case pathTraversal(_ path: String)

    /// The description of the error.
    public var description: String {
        switch self {
        case .invalidName(let name):
            return "'\(name)' is an invalid name"
        case .circularLinks:
            return "circular links found"
        case .pathTraversal(let path):
            return "'\(path)' attempts to traverse above the image root"
        }
    }
}

extension Hardlinks {
    fileprivate var acyclic: Bool {
        for (_, target) in self {
            var visited: Set<FilePath> = [target]
            var next = target
            while let item = self[next] {
                if visited.contains(item) {
                    return false
                }
                next = item
                visited.insert(next)
            }
        }
        return true
    }

    fileprivate func resolve(_ key: FilePath) throws -> FilePath? {
        let target = self[key]
        guard let target else {
            return nil
        }
        var next = target
        var visited: Set<FilePath> = [next]
        while let item = self[next] {
            if visited.contains(item) {
                throw UnpackError.circularLinks
            }
            next = item
            visited.insert(next)
        }
        return next
    }
}
