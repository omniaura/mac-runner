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
/// with automatic sparse-copy fallback and guaranteed teardown cleanup.
struct APFSCloneManager: Sendable {
    let rootDirectory: URL

    init(rootDirectory: URL = APFSCloneManager.defaultRootDirectory()) {
        self.rootDirectory = rootDirectory
    }

    static func defaultRootDirectory(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home
            .appendingPathComponent(".mac-runner", isDirectory: true)
            .appendingPathComponent("vms", isDirectory: true)
    }

    /// Creates an isolated workspace directory for `vmID` and clones the base disk
    /// image (and optional auxiliary storage) using APFS CoW `clonefile(2)`.
    func createEphemeralSnapshot(
        vmID: UUID,
        baseImageURL: URL,
        auxiliaryStorageTemplateURL: URL? = nil,
        forceFallbackCopy: Bool = false
    ) throws -> EphemeralVMSnapshot {
        let fm = FileManager.default
        guard fm.fileExists(atPath: baseImageURL.path) else {
            throw MacOSVMError.baseImageNotFound(baseImageURL.path)
        }

        let workspaceDir = rootDirectory.appendingPathComponent(vmID.uuidString, isDirectory: true)
        try fm.createDirectory(at: workspaceDir, withIntermediateDirectories: true)

        let diskExt = baseImageURL.pathExtension.isEmpty ? "img" : baseImageURL.pathExtension
        let destDiskURL = workspaceDir.appendingPathComponent("disk.\(diskExt)")

        let method: APFSCloneMethod
        do {
            method = try cloneItem(
                from: baseImageURL,
                to: destDiskURL,
                forceFallbackCopy: forceFallbackCopy
            )
        } catch {
            try? fm.removeItem(at: workspaceDir)
            throw error
        }

        var auxDestURL: URL?
        if let auxTemplate = auxiliaryStorageTemplateURL {
            guard fm.fileExists(atPath: auxTemplate.path) else {
                try? fm.removeItem(at: workspaceDir)
                throw MacOSVMError.invalidProfile("Auxiliary storage template not found at '\(auxTemplate.path)'")
            }
            let destAux = workspaceDir.appendingPathComponent("auxiliary.img")
            do {
                _ = try cloneItem(from: auxTemplate, to: destAux, forceFallbackCopy: forceFallbackCopy)
                auxDestURL = destAux
            } catch {
                try? fm.removeItem(at: workspaceDir)
                throw error
            }
        }

        return EphemeralVMSnapshot(
            vmID: vmID,
            workspaceDirectory: workspaceDir,
            diskImageURL: destDiskURL,
            auxiliaryStorageURL: auxDestURL,
            cloneMethod: method
        )
    }

    /// Clones a file or bundle using Darwin `clonefile(2)` on APFS, falling back to
    /// `FileManager.copyItem` if `clonefile` is unsupported (e.g., cross-device EXDEV or non-APFS).
    func cloneItem(
        from source: URL,
        to destination: URL,
        forceFallbackCopy: Bool = false
    ) throws -> APFSCloneMethod {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }

        if !forceFallbackCopy {
            let rc = source.path.withCString { srcPtr in
                destination.path.withCString { dstPtr in
                    clonefile(srcPtr, dstPtr, 0)
                }
            }
            if rc == 0 {
                return .apfsClonefile
            }
            let err = errno
            // Fall back to regular copy on cross-device, unsupported filesystem, or permission edge cases.
            if err != EXDEV && err != ENOTSUP && err != EOPNOTSUPP && err != EINVAL {
                // Still attempt fallback copy once before failing, in case of sandboxed volumes.
                do {
                    try fm.copyItem(at: source, to: destination)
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
            return .sparseCopyFallback
        } catch {
            throw MacOSVMError.cloneFailed(
                source: source.path,
                destination: destination.path,
                reason: error.localizedDescription
            )
        }
    }

    /// Cleanly wipes an ephemeral VM workspace directory on teardown.
    ///
    /// Guards against removing any path outside `rootDirectory`.
    func wipeEphemeralWorkspace(for vmID: UUID) throws {
        let workspaceDir = rootDirectory.appendingPathComponent(vmID.uuidString, isDirectory: true)
        try wipeWorkspaceDirectory(workspaceDir)
    }

    /// Cleanly wipes a workspace directory after validating it lives inside `rootDirectory`.
    func wipeWorkspaceDirectory(_ directory: URL) throws {
        let resolvedRoot = rootDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        let resolvedTarget = directory.standardizedFileURL.resolvingSymlinksInPath().path

        guard resolvedTarget.hasPrefix(resolvedRoot + "/") else {
            throw MacOSVMError.cleanupFailed(
                path: directory.path,
                reason: "Refusing to wipe path outside VM root '\(resolvedRoot)'"
            )
        }

        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        do {
            try fm.removeItem(at: directory)
        } catch {
            throw MacOSVMError.cleanupFailed(path: directory.path, reason: error.localizedDescription)
        }
    }

    /// Removes orphaned ephemeral VM directories not referenced by `knownVMIDs`.
    @discardableResult
    func sweepOrphanedWorkspaces(keeping knownVMIDs: Set<UUID>) throws -> [URL] {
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
            try wipeWorkspaceDirectory(entry)
            removed.append(entry)
        }
        return removed
    }
}
