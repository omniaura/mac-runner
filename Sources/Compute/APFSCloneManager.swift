import Darwin
import Foundation

/// How an ephemeral VM disk snapshot was materialized on disk.
enum APFSCloneMethod: String, Codable, Sendable, Equatable {
    case apfsClonefile
    case sparseCopyFallback
}

/// Result of creating an ephemeral VM workspace with cloned disk image(s).
struct EphemeralVMSnapshot: Sendable, Equatable {
    let vmID: UUID
    let workspaceDirectory: URL
    let diskImageURL: URL
    let auxiliaryStorageURL: URL?
    let cloneMethod: APFSCloneMethod
}

/// Manages ephemeral APFS clone-on-write (`clonefile(2)`) VM disk snapshots
/// with automatic sparse-copy fallback, hard per-VM disk quota enforcement,
/// and guaranteed teardown cleanup.
struct APFSCloneManager: Sendable {
    static let defaultMaxDiskBytes: UInt64 = HostGuardrailPolicy.defaultMaxDiskBytesPerVM

    let rootDirectory: URL
    let defaultMaxDiskBytes: UInt64

    init(
        rootDirectory: URL = APFSCloneManager.defaultRootDirectory(),
        defaultMaxDiskBytes: UInt64 = APFSCloneManager.defaultMaxDiskBytes
    ) {
        self.rootDirectory = rootDirectory
        self.defaultMaxDiskBytes = max(1, defaultMaxDiskBytes)
    }

    static func defaultRootDirectory(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home
            .appendingPathComponent(".mac-runner", isDirectory: true)
            .appendingPathComponent("vms", isDirectory: true)
    }

    /// Creates an isolated workspace directory (`0o700`) for `vmID` and clones the base disk
    /// image (and optional auxiliary storage) using APFS CoW `clonefile(2)` (`CLONE_NOFOLLOW`)
    /// with `0o600` file permissions, enforcing `maxDiskBytes` (default 32 GiB) before and after cloning.
    func createEphemeralSnapshot(
        vmID: UUID,
        baseImageURL: URL,
        auxiliaryStorageTemplateURL: URL? = nil,
        forceFallbackCopy: Bool = false,
        maxDiskBytes: UInt64? = nil
    ) throws -> EphemeralVMSnapshot {
        let fm = FileManager.default
        let effectiveMaxDiskBytes = maxDiskBytes ?? defaultMaxDiskBytes
        try validateSourcePath(baseImageURL, label: "baseImagePath")

        // Pre-clone quota check on source image size to prevent cloning oversized images.
        let baseUsage = Self.itemDiskUsageBytes(at: baseImageURL)
        if baseUsage > effectiveMaxDiskBytes {
            throw MacOSVMError.diskQuotaExceeded(usedBytes: baseUsage, limitBytes: effectiveMaxDiskBytes)
        }

        try fm.createDirectory(
            at: rootDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rootDirectory.path)

        let workspaceDir = rootDirectory.appendingPathComponent(vmID.uuidString, isDirectory: true)
        try fm.createDirectory(
            at: workspaceDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: workspaceDir.path)

        let rawExt = baseImageURL.pathExtension
        let safeExt = (!rawExt.isEmpty && rawExt.count <= 16 &&
                       rawExt.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) })
            ? rawExt
            : "img"
        let destDiskURL = workspaceDir.appendingPathComponent("disk.\(safeExt)")

        let method: APFSCloneMethod
        do {
            method = try cloneItem(
                from: baseImageURL,
                to: destDiskURL,
                forceFallbackCopy: forceFallbackCopy
            )
            enforcePrivatePermissions(at: destDiskURL)
        } catch {
            try? fm.removeItem(at: workspaceDir)
            throw error
        }

        var auxDestURL: URL?
        if let auxTemplate = auxiliaryStorageTemplateURL {
            do {
                try validateSourcePath(auxTemplate, label: "auxiliaryStorageTemplatePath", missingAsInvalidProfile: true)
            } catch {
                try? fm.removeItem(at: workspaceDir)
                throw error
            }
            let destAux = workspaceDir.appendingPathComponent("auxiliary.img")
            do {
                _ = try cloneItem(from: auxTemplate, to: destAux, forceFallbackCopy: forceFallbackCopy)
                enforcePrivatePermissions(at: destAux)
                auxDestURL = destAux
            } catch {
                try? fm.removeItem(at: workspaceDir)
                throw error
            }
        }

        // Post-clone workspace disk quota verification (fail-closed: wipe immediately if over cap).
        let workspaceUsage = Self.workspaceDiskUsageBytes(at: workspaceDir)
        if workspaceUsage > effectiveMaxDiskBytes {
            try? fm.removeItem(at: workspaceDir)
            throw MacOSVMError.diskQuotaExceeded(usedBytes: workspaceUsage, limitBytes: effectiveMaxDiskBytes)
        }

        return EphemeralVMSnapshot(
            vmID: vmID,
            workspaceDirectory: workspaceDir,
            diskImageURL: destDiskURL,
            auxiliaryStorageURL: auxDestURL,
            cloneMethod: method
        )
    }

    /// Computes total disk usage (in bytes) of an ephemeral VM workspace without following symlinks.
    /// Uses `max(st_size, st_blocks * 512)` per regular file so both real writes and sparse-file
    /// expansions count against the hard per-VM APFS disk quota.
    func workspaceDiskUsageBytes(for vmID: UUID) -> UInt64 {
        let workspaceDir = rootDirectory.appendingPathComponent(vmID.uuidString, isDirectory: true)
        return Self.workspaceDiskUsageBytes(at: workspaceDir)
    }

    /// Verifies that `vmID`'s workspace stays within `maxDiskBytes`, returning current bytes used
    /// or throwing `MacOSVMError.diskQuotaExceeded` if breached.
    @discardableResult
    func enforceDiskQuota(for vmID: UUID, maxDiskBytes: UInt64? = nil) throws -> UInt64 {
        let limit = maxDiskBytes ?? defaultMaxDiskBytes
        let used = workspaceDiskUsageBytes(for: vmID)
        if used > limit {
            throw MacOSVMError.diskQuotaExceeded(usedBytes: used, limitBytes: limit)
        }
        return used
    }

    static func workspaceDiskUsageBytes(at directoryURL: URL) -> UInt64 {
        var st = stat()
        guard lstat(directoryURL.path, &st) == 0 else { return 0 }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK { return 0 }
        if fileType == S_IFREG {
            return regularFileFootprintBytes(st)
        }
        guard fileType == S_IFDIR else { return 0 }

        guard let children = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            // Fail closed: an unreadable directory subtree must never silently count as 0 bytes.
            return UInt64.max
        }

        var total: UInt64 = 0
        for child in children {
            let usage = workspaceDiskUsageBytes(at: child)
            let (sum, overflow) = total.addingReportingOverflow(usage)
            total = overflow ? UInt64.max : sum
        }
        return total
    }

    private static func itemDiskUsageBytes(at url: URL) -> UInt64 {
        workspaceDiskUsageBytes(at: url)
    }

    private static func regularFileFootprintBytes(_ st: stat) -> UInt64 {
        let logical = st.st_size > 0 ? UInt64(st.st_size) : 0
        let allocated = st.st_blocks > 0 ? UInt64(st.st_blocks) * 512 : 0
        return max(logical, allocated)
    }

    /// Validates that a source image/template path is absolute, contains no traversal or NUL bytes,
    /// exists, and is NOT a symlink or special device file (`lstat`).
    private func validateSourcePath(
        _ url: URL,
        label: String,
        missingAsInvalidProfile: Bool = false
    ) throws {
        let path = url.path
        guard path.hasPrefix("/"),
              !path.contains("\0"),
              !url.pathComponents.contains("..") else {
            throw MacOSVMError.invalidProfile("\(label) must be an absolute path without '..' traversal")
        }
        var st = stat()
        guard lstat(path, &st) == 0 else {
            if missingAsInvalidProfile {
                throw MacOSVMError.invalidProfile("Auxiliary storage template not found at '\(path)'")
            }
            throw MacOSVMError.baseImageNotFound(path)
        }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw MacOSVMError.invalidProfile("Refusing symlink for \(label) at '\(path)'")
        }
        guard fileType == S_IFREG || fileType == S_IFDIR else {
            throw MacOSVMError.invalidProfile("\(label) at '\(path)' must be a regular file or bundle directory")
        }
    }

    private func enforcePrivatePermissions(at url: URL) {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFREG {
            _ = Darwin.chmod(url.path, 0o600)
        } else if fileType == S_IFDIR {
            _ = Darwin.chmod(url.path, 0o700)
        }
    }

    /// Clones a file or bundle using Darwin `clonefile(2)` (`CLONE_NOFOLLOW`) on APFS, falling back to
    /// `FileManager.copyItem` if `clonefile` is unsupported (e.g., cross-device EXDEV or non-APFS).
    func cloneItem(
        from source: URL,
        to destination: URL,
        forceFallbackCopy: Bool = false
    ) throws -> APFSCloneMethod {
        let fm = FileManager.default
        var srcStat = stat()
        guard lstat(source.path, &srcStat) == 0, (srcStat.st_mode & S_IFMT) != S_IFLNK else {
            throw MacOSVMError.cloneFailed(
                source: source.path,
                destination: destination.path,
                reason: "Refusing to clone missing or symlinked source"
            )
        }
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }

        if !forceFallbackCopy {
            let rc = source.path.withCString { srcPtr in
                destination.path.withCString { dstPtr in
                    clonefile(srcPtr, dstPtr, UInt32(CLONE_NOFOLLOW))
                }
            }
            if rc == 0 {
                enforcePrivatePermissions(at: destination)
                return .apfsClonefile
            }
            let err = errno
            // Fall back to regular copy on cross-device, unsupported filesystem, or permission edge cases.
            if err != EXDEV && err != ENOTSUP && err != EOPNOTSUPP && err != EINVAL {
                // Still attempt fallback copy once before failing, in case of sandboxed volumes.
                do {
                    try fm.copyItem(at: source, to: destination)
                    enforcePrivatePermissions(at: destination)
                    return .sparseCopyFallback
                } catch {
                    throw MacOSVMError.cloneFailed(
                        source: source.path,
                        destination: destination.path,
                        reason: "clonefile errno=\(err) (\(String(cString: strerror(err)))); fallback copy failed: \(error.localizedDescription)"
                    )
                }
            }
        }

        do {
            try fm.copyItem(at: source, to: destination)
            enforcePrivatePermissions(at: destination)
            return .sparseCopyFallback
        } catch {
            throw MacOSVMError.cloneFailed(
                source: source.path,
                destination: destination.path,
                reason: error.localizedDescription
            )
        }
    }

    /// Overwrites ephemeral VM disk headers/metadata, `VZMacAuxiliaryStorage` (EFI/NVRAM),
    /// machine identifier files, and temp files with zeros using `O_NOFOLLOW` + `fsync` before
    /// unlinking. Strictly enforces canonical containment inside `rootDirectory` and NEVER
    /// follows symlinks inside or outside the VM workspace.
    func secureWipe(
        at url: URL,
        maxFullWipeBytes: UInt64 = 16 * 1_048_576,
        headerWipeBytes: Int = 4 * 1_048_576
    ) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return }

        let resolvedRoot = rootDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        let fileType = st.st_mode & S_IFMT

        // Never follow a symlink at the top-level target path.
        if fileType == S_IFLNK {
            let parentResolved = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
            guard parentResolved == resolvedRoot || parentResolved.hasPrefix(resolvedRoot + "/") else {
                throw MacOSVMError.cleanupFailed(
                    path: url.path,
                    reason: "Refusing to wipe symlink outside VM root '\(resolvedRoot)'"
                )
            }
            // Unlink only the symlink entry itself; never touch or zeroize its target.
            guard Darwin.unlink(url.path) == 0 else {
                throw MacOSVMError.cleanupFailed(
                    path: url.path,
                    reason: "Failed to unlink symlink (errno \(errno))"
                )
            }
            return
        }

        let resolvedTarget = url.standardizedFileURL.resolvingSymlinksInPath().path
        guard resolvedTarget.hasPrefix(resolvedRoot + "/") else {
            throw MacOSVMError.cleanupFailed(
                path: url.path,
                reason: "Refusing to secureWipe path outside VM root '\(resolvedRoot)'"
            )
        }

        if fileType == S_IFDIR {
            try secureWipeDirectoryContents(
                at: url,
                canonicalBoundary: resolvedTarget,
                maxFullWipeBytes: maxFullWipeBytes,
                headerWipeBytes: headerWipeBytes
            )
            if Darwin.rmdir(url.path) != 0 && errno != ENOENT {
                try FileManager.default.removeItem(at: url)
            }
        } else if fileType == S_IFREG {
            try zeroizeAndUnlinkFile(
                at: url,
                maxFullWipeBytes: maxFullWipeBytes,
                headerWipeBytes: headerWipeBytes
            )
        } else {
            // Non-regular special node inside workspace: unlink without opening.
            _ = Darwin.unlink(url.path)
        }
    }

    private func secureWipeDirectoryContents(
        at directoryURL: URL,
        canonicalBoundary: String,
        maxFullWipeBytes: UInt64,
        headerWipeBytes: Int
    ) throws {
        let fm = FileManager.default
        // Include hidden/temp files (options: []) so zero residual state can survive.
        let children = try fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: []
        )

        for child in children {
            var childStat = stat()
            guard lstat(child.path, &childStat) == 0 else { continue }
            let childType = childStat.st_mode & S_IFMT

            // Symlinks inside a workspace MUST NEVER be followed or zeroized — unlink the link only.
            if childType == S_IFLNK {
                _ = Darwin.unlink(child.path)
                continue
            }

            let resolvedChild = child.standardizedFileURL.resolvingSymlinksInPath().path
            guard resolvedChild.hasPrefix(canonicalBoundary + "/") else {
                throw MacOSVMError.cleanupFailed(
                    path: child.path,
                    reason: "Refusing to wipe entry escaping workspace boundary '\(canonicalBoundary)'"
                )
            }

            if childType == S_IFDIR {
                try secureWipeDirectoryContents(
                    at: child,
                    canonicalBoundary: canonicalBoundary,
                    maxFullWipeBytes: maxFullWipeBytes,
                    headerWipeBytes: headerWipeBytes
                )
                if Darwin.rmdir(child.path) != 0 && errno != ENOENT {
                    try fm.removeItem(at: child)
                }
            } else if childType == S_IFREG {
                // Always fully zeroize auxiliary storage (EFI/NVRAM), machine identifiers, and temp files.
                let lowerName = child.lastPathComponent.lowercased()
                let isSensitiveMetadata = lowerName.contains("auxiliary") ||
                    lowerName.contains("nvram") ||
                    lowerName.contains("machine") ||
                    lowerName.hasSuffix(".tmp")
                let effectiveFullWipeCap = isSensitiveMetadata ? max(maxFullWipeBytes, 64 * 1_048_576) : maxFullWipeBytes
                try zeroizeAndUnlinkFile(
                    at: child,
                    maxFullWipeBytes: effectiveFullWipeCap,
                    headerWipeBytes: headerWipeBytes
                )
            } else {
                _ = Darwin.unlink(child.path)
            }
        }
    }

    /// Zeroizes a regular file opened strictly with `O_RDWR | O_NOFOLLOW | O_CLOEXEC`, flushes
    /// via `fsync` + `F_FULLFSYNC`, closes the descriptor, and unlinks the file.
    private func zeroizeAndUnlinkFile(at fileURL: URL, maxFullWipeBytes: UInt64, headerWipeBytes: Int) throws {
        // Ensure owner write bit so read-only temp/NVRAM files can still be zeroized before unlink.
        var preStat = stat()
        if lstat(fileURL.path, &preStat) == 0 {
            if (preStat.st_mode & S_IFMT) == S_IFLNK {
                _ = Darwin.unlink(fileURL.path)
                return
            }
            if (preStat.st_mode & S_IWUSR) == 0 {
                _ = Darwin.chmod(fileURL.path, 0o600)
            }
        }

        let fd = Darwin.open(fileURL.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ELOOP {
                // Swapped with symlink in TOCTOU window: unlink link only, do NOT follow.
                _ = Darwin.unlink(fileURL.path)
                return
            }
            if errno == ENOENT { return }
            throw MacOSVMError.cleanupFailed(
                path: fileURL.path,
                reason: "Failed to open file for secure wipe (errno \(errno))"
            )
        }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            _ = Darwin.unlink(fileURL.path)
            return
        }

        let fileSize = st.st_size > 0 ? UInt64(st.st_size) : 0
        if fileSize > 0 {
            let chunkSize = 65_536
            let zeroChunk = [UInt8](repeating: 0, count: chunkSize)

            let bytesToZeroAtStart: UInt64 = fileSize <= maxFullWipeBytes
                ? fileSize
                : min(fileSize, UInt64(max(chunkSize, headerWipeBytes)))

            _ = Darwin.lseek(fd, 0, SEEK_SET)
            var remaining = bytesToZeroAtStart
            while remaining > 0 {
                let toWrite = Int(min(UInt64(chunkSize), remaining))
                let written = zeroChunk.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    var offset = 0
                    while offset < toWrite {
                        let n = Darwin.write(fd, base.advanced(by: offset), toWrite - offset)
                        if n < 0 {
                            if errno == EINTR { continue }
                            return -1
                        }
                        if n == 0 { return -1 }
                        offset += n
                    }
                    return offset
                }
                if written < 0 {
                    Darwin.close(fd)
                    throw MacOSVMError.cleanupFailed(
                        path: fileURL.path,
                        reason: "Write failed during secure wipe (errno \(errno))"
                    )
                }
                remaining -= UInt64(written)
            }

            // For large disk images, also zeroize the trailing 64 KiB (GPT backup header / APFS footer).
            if fileSize > bytesToZeroAtStart {
                let tailBytes = Int(min(UInt64(chunkSize), fileSize - bytesToZeroAtStart))
                _ = Darwin.lseek(fd, off_t(fileSize - UInt64(tailBytes)), SEEK_SET)
                zeroChunk.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        var offset = 0
                        while offset < tailBytes {
                            let n = Darwin.write(fd, base.advanced(by: offset), tailBytes - offset)
                            if n <= 0 {
                                if n < 0 && errno == EINTR { continue }
                                break
                            }
                            offset += n
                        }
                    }
                }
            }

            _ = Darwin.fsync(fd)
            _ = Darwin.fcntl(fd, F_FULLFSYNC)
        }

        Darwin.close(fd)
        if Darwin.unlink(fileURL.path) != 0 && errno != ENOENT {
            throw MacOSVMError.cleanupFailed(
                path: fileURL.path,
                reason: "Failed to unlink zeroized file (errno \(errno))"
            )
        }
    }

    /// Cleanly wipes an ephemeral VM workspace directory on teardown.
    ///
    /// Guards against removing any path outside `rootDirectory`.
    func wipeEphemeralWorkspace(for vmID: UUID, secureWipe: Bool = false) throws {
        let workspaceDir = rootDirectory.appendingPathComponent(vmID.uuidString, isDirectory: true)
        try wipeWorkspaceDirectory(workspaceDir, secureWipe: secureWipe)
    }

    /// Cleanly wipes a workspace directory after validating it lives inside `rootDirectory`
    /// and is not a symlink escaping outside `rootDirectory`.
    func wipeWorkspaceDirectory(_ directory: URL, secureWipe: Bool = false) throws {
        let resolvedRoot = rootDirectory.standardizedFileURL.resolvingSymlinksInPath().path

        var st = stat()
        guard lstat(directory.path, &st) == 0 else {
            if errno == ENOENT { return }
            throw MacOSVMError.cleanupFailed(
                path: directory.path,
                reason: "lstat failed (errno \(errno))"
            )
        }

        // If the workspace path itself was replaced with a symlink, verify its parent is inside
        // rootDirectory and unlink ONLY the symlink without touching its target.
        if (st.st_mode & S_IFMT) == S_IFLNK {
            let parentResolved = directory.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
            guard parentResolved == resolvedRoot || parentResolved.hasPrefix(resolvedRoot + "/") else {
                throw MacOSVMError.cleanupFailed(
                    path: directory.path,
                    reason: "Refusing to wipe symlink outside VM root '\(resolvedRoot)'"
                )
            }
            guard Darwin.unlink(directory.path) == 0 else {
                throw MacOSVMError.cleanupFailed(
                    path: directory.path,
                    reason: "Failed to unlink workspace symlink (errno \(errno))"
                )
            }
            return
        }

        let resolvedTarget = directory.standardizedFileURL.resolvingSymlinksInPath().path
        guard resolvedTarget.hasPrefix(resolvedRoot + "/") else {
            throw MacOSVMError.cleanupFailed(
                path: directory.path,
                reason: "Refusing to wipe path outside VM root '\(resolvedRoot)'"
            )
        }

        let fm = FileManager.default
        do {
            if secureWipe {
                try self.secureWipe(at: directory)
            } else {
                try fm.removeItem(at: directory)
            }
        } catch {
            throw MacOSVMError.cleanupFailed(path: directory.path, reason: error.localizedDescription)
        }
    }

    /// Removes orphaned ephemeral VM directories not referenced by `knownVMIDs`.
    /// Defaults to `secureWipe: true` so crash-recovery orphans have headers/metadata zeroized before unlink.
    @discardableResult
    func sweepOrphanedWorkspaces(keeping knownVMIDs: Set<UUID>, secureWipe: Bool = true) throws -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDirectory.path) else { return [] }
        let entries = try fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )

        var removed: [URL] = []
        for entry in entries {
            guard let uuid = UUID(uuidString: entry.lastPathComponent),
                  !knownVMIDs.contains(uuid) else {
                continue
            }
            try wipeWorkspaceDirectory(entry, secureWipe: secureWipe)
            removed.append(entry)
        }
        return removed
    }
}
