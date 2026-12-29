import Darwin
import Foundation

/// Resolve a locally supplied archive directory through descriptors, never
/// following a user-created symlink. SQLite itself also opens with NOFOLLOW.
struct ArchivePath {
    let path: String
    let device: dev_t
    let inode: ino_t

    static func prepare(_ url: URL) throws -> ArchivePath {
        guard url.isFileURL, url.host?.isEmpty != false, url.path.hasPrefix("/"),
              !url.path.utf8.contains(0) else { throw ArchiveError.storage }
        let filename = url.lastPathComponent
        guard !filename.isEmpty, filename != "/", filename != ".", filename != ".." else {
            throw ArchiveError.storage
        }
        var parent = url.deletingLastPathComponent().path
        // The system-provided aliases /tmp and /var are the only symlinks
        // deliberately normalized. Temporary test directories use /var.
        if parent == "/tmp" || parent.hasPrefix("/tmp/") || parent == "/var" || parent.hasPrefix("/var/") {
            parent = "/private" + parent
        }
        let parts = parent.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains("."), !parts.contains("..") else { throw ArchiveError.storage }

        var directory = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw ArchiveError.storage }
        defer { close(directory) }
        for part in parts {
            var child = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if child < 0, errno == ENOENT {
                // A concurrent creator may win. Re-open and validate the actual object.
                if mkdirat(directory, part, 0o700) != 0 && errno != EEXIST { throw ArchiveError.storage }
                child = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard child >= 0 else { throw ArchiveError.storage }
            close(directory)
            directory = child
        }

        var parentStatus = stat()
        var volume = statfs()
        guard fstat(directory, &parentStatus) == 0, parentStatus.st_uid == geteuid(),
              parentStatus.st_mode & 0o022 == 0,
              fstatfs(directory, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw ArchiveError.storage
        }

        // A legitimate crash journal must remain intact for SQLite recovery;
        // reject only unsafe sidecar objects, never remove them automatically.
        for suffix in ["-journal", "-wal", "-shm"] {
            var sidecar = stat()
            if fstatat(directory, filename + suffix, &sidecar, AT_SYMLINK_NOFOLLOW) == 0 {
                guard regular(sidecar) else { throw ArchiveError.storage }
            } else if errno != ENOENT { throw ArchiveError.storage }
        }

        // Inspect before opening: a named pipe, symlink, or device is not a
        // database. O_NONBLOCK and a second fstat also cover replacement races.
        var before = stat()
        var descriptor: Int32
        if fstatat(directory, filename, &before, AT_SYMLINK_NOFOLLOW) == 0 {
            guard regular(before) else { throw ArchiveError.storage }
            descriptor = openat(directory, filename, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        } else {
            guard errno == ENOENT else { throw ArchiveError.storage }
            descriptor = openat(directory, filename, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if descriptor < 0 && errno == EEXIST {
                // Another instance created the same new profile after our stat.
                // Validate the winning object just as strictly as an existing DB.
                guard fstatat(directory, filename, &before, AT_SYMLINK_NOFOLLOW) == 0,
                      regular(before) else { throw ArchiveError.storage }
                descriptor = openat(directory, filename, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            }
        }
        guard descriptor >= 0 else { throw ArchiveError.storage }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, regular(status) else { throw ArchiveError.storage }
        if before.st_ino != 0 {
            guard before.st_dev == status.st_dev, before.st_ino == status.st_ino else { throw ArchiveError.storage }
        }
        guard fchmod(descriptor, 0o600) == 0 else { throw ArchiveError.storage }

        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard fcntl(descriptor, F_GETPATH, &resolved) == 0 else { throw ArchiveError.storage }
        let path = String(decoding: resolved.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard !path.isEmpty else { throw ArchiveError.storage }
        return ArchivePath(path: path, device: status.st_dev, inode: status.st_ino)
    }

    func matchesCurrentPath() -> Bool {
        var status = stat()
        return lstat(path, &status) == 0 && Self.regular(status) && status.st_dev == device && status.st_ino == inode
    }

    private static func regular(_ status: stat) -> Bool {
        status.st_mode & S_IFMT == S_IFREG && status.st_nlink == 1
            && status.st_uid == geteuid() && status.st_flags & UInt32(SF_DATALESS) == 0
    }
}
