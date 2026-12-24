import Darwin
import Foundation

/// Ownership repair for directories an unprivileged user can write to.
///
/// `chown -R` run as root is unsafe there: it re-owns the inode behind every hard link it meets,
/// and macOS lets any user hard-link a root-owned file into a directory they control.
///
/// Checking the link count is not enough on its own. A user who unlinks the planted name after it is
/// opened drops the count back to one while the descriptor still refers to the outside file. So a
/// directory is first made unwritable to everyone but the caller: an entry opened after that cannot
/// be removed, and a count of one then proves it is the file's only name.
enum SafeOwnership {
    /// Deeper directories are reported as skipped, so a planted chain cannot exhaust the stack.
    static let maxDepth = 32

    /// Recursively gives `path` to `uid:gid`, acting only on descriptors opened with `O_NOFOLLOW`.
    /// Symlinks, special files, and files with more than one hard link are left untouched.
    /// - Parameter willInspect: Test hook, called after a file is opened and before it is checked.
    /// - Returns: Paths that were skipped or could not be changed.
    static func restore(
        at path: String,
        uid: uid_t,
        gid: gid_t,
        willInspect: @escaping (String) -> Void = { _ in }
    ) -> [String] {
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return [path] }
        defer { Darwin.close(fd) }
        var walk = Walk(uid: uid, gid: gid, willInspect: willInspect)
        walk.restoreDirectory(fd, path: path, depth: 0)
        return walk.skipped
    }

    /// Repairs `path` for `username` and that account's primary group.
    static func restore(at path: String, username: String) -> [String] {
        guard UserIsolationService.isValidUsername(username), let entry = getpwnam(username) else { return [path] }
        return restore(at: path, uid: entry.pointee.pw_uid, gid: entry.pointee.pw_gid)
    }

    private struct Walk {
        let uid: uid_t
        let gid: gid_t
        let willInspect: (String) -> Void
        var skipped: [String] = []

        mutating func restoreDirectory(_ fd: Int32, path: String, depth: Int) {
            var info = stat()
            guard depth < SafeOwnership.maxDepth, fstat(fd, &info) == 0, let names = Self.entries(of: fd) else {
                skipped.append(path)
                return
            }

            // Lock only when a file needs repair, so a correct tree is never disturbed.
            if names.contains(where: { needsRepair($0, in: fd) }) {
                let isLocked = Self.lock(fd, mode: info.st_mode)
                // List again: entries may have been swapped before the lock took hold.
                for name in Self.entries(of: fd) ?? [] where needsRepair(name, in: fd) {
                    let child = path + "/" + name
                    if !isLocked || !repairFile(name, in: fd, path: child) { skipped.append(child) }
                }
                if fchmod(fd, info.st_mode & 0o7777) != 0 { skipped.append(path) }
            }
            if fchown(fd, uid, gid) != 0 { skipped.append(path) }

            for name in Self.entries(of: fd) ?? [] {
                let child = path + "/" + name
                var entry = stat()
                guard fstatat(fd, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                switch entry.st_mode & S_IFMT {
                case S_IFREG:
                    continue
                case S_IFDIR where entry.st_dev == info.st_dev:
                    let childFD = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard childFD >= 0 else {
                        skipped.append(child)
                        continue
                    }
                    restoreDirectory(childFD, path: child, depth: depth + 1)
                    Darwin.close(childFD)
                default:
                    skipped.append(child)
                }
            }
        }

        private func needsRepair(_ name: String, in fd: Int32) -> Bool {
            var info = stat()
            return fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0
                && info.st_mode & S_IFMT == S_IFREG
                && (info.st_uid != uid || info.st_gid != gid)
        }

        /// `directory` must be locked.
        private func repairFile(_ name: String, in directory: Int32, path: String) -> Bool {
            let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { Darwin.close(fd) }
            willInspect(path)
            var info = stat()
            return fstat(fd, &info) == 0
                && info.st_mode & S_IFMT == S_IFREG
                && info.st_nlink == 1
                && fchown(fd, uid, gid) == 0
        }

        /// Leaves only the caller able to change the directory. An ACL can grant write access
        /// regardless of owner and mode, so a directory with an "allow" entry is refused. "Deny"
        /// entries, which macOS puts on folders such as `~/Library`, are harmless.
        private static func lock(_ fd: Int32, mode: mode_t) -> Bool {
            guard fchown(fd, geteuid(), gid_t.max) == 0, fchmod(fd, mode & 0o7777 & ~0o222) == 0 else { return false }
            errno = 0
            guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return errno == ENOENT }
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            var entry: acl_entry_t?
            var position = ACL_FIRST_ENTRY
            while acl_get_entry(acl, position.rawValue, &entry) == 0, let current = entry {
                var tag = ACL_UNDEFINED_TAG
                guard acl_get_tag_type(current, &tag) == 0, tag == ACL_EXTENDED_DENY else { return false }
                position = ACL_NEXT_ENTRY
            }
            return true
        }

        private static func entries(of fd: Int32) -> [String]? {
            // A fresh open file description, so repeated listings do not share a read offset.
            let copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard copy >= 0 else { return nil }
            guard let stream = fdopendir(copy) else {
                Darwin.close(copy)
                return nil
            }
            defer { closedir(stream) }
            var names: [String] = []
            while let entry = readdir(stream) {
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
                }
                if name != ".", name != ".." { names.append(name) }
            }
            return names
        }
    }
}
