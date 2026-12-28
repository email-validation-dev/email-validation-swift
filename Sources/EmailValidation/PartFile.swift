#if !os(Windows)
    import Foundation

    /// `download`'s own partial file, `<name>.<job id>.<shape>.part` beside the destination.
    ///
    /// The part is never opened through a link. Before any request it is checked by its own name (`lstat`): a symbolic
    /// link, a directory or any other non-file there is a file error, and nothing it points to is read or written. Only
    /// a part this user owns with no other name (one hard link) is continued; any other file there is replaced, never
    /// appended to. Every open carries `O_NOFOLLOW`. A new part is created by this call alone (`O_CREAT | O_EXCL`,
    /// which never follows a link) with mode `0600`; a continued one is made `0600` when it is resumed. Right after
    /// each open the open file itself (`fstat`) must be the file checked (device and inode, a regular file with one
    /// link, the same length); before the length check and before the move the name (`lstat`) must still be that file.
    ///
    /// This is the file for POSIX systems (macOS, iOS, tvOS, watchOS and Linux); Windows has `PartFileWindows.swift`.
    final class PartFile: @unchecked Sendable {
        /// A partial file that a cut download left is continued by the next call.
        static let continues = true

        /// The user whose partial files are continued; tests set it, nil means this process's own (`getuid()`).
        @TaskLocal static var userOverride: uid_t?

        let url: URL
        /// The length already downloaded, where the range starts: 0 to download from byte 0.
        let size: Int64
        private var identity: Identity?

        private init(_ url: URL, continued: Status?) {
            self.url = url
            self.size = continued?.size ?? 0
            self.identity = continued?.identity
        }

        /// Checks the part by its name before any request: a link or other non-file there is a file error. With
        /// `resume`, a non-empty part of this user's own with one name is continued; otherwise the download starts from
        /// byte 0 and the part is replaced only once an answer is there.
        static func check(_ url: URL, resume: Bool) throws -> PartFile {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return PartFile(url, continued: nil) }
                throw BulkJobs.fileError(url, errno)
            }
            let found = try Status(info, url)
            let user = userOverride ?? getuid()
            let continued = resume && found.size > 0 && found.links == 1 && found.owner == user
            return PartFile(url, continued: continued ? found : nil)
        }

        /// Opens the checked part to append: never through a link, and only the very file checked before the request
        /// (the same file, one name, the same length). A part an older version left readable by others is this user's
        /// only from now on.
        func append() throws -> FileHandle {
            let fd = open(url.path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw BulkJobs.fileError(url, errno) }
            do {
                let opened = try Self.status(of: fd, url)
                guard let identity, opened.identity == identity, opened.links == 1, opened.size == size else {
                    throw replaced()
                }
                guard fchmod(fd, 0o600) == 0 else { throw BulkJobs.fileError(url, errno) }
                return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            } catch {
                close(fd)
                throw error
            }
        }

        /// Creates a new part of this call's own with mode `0600`: whatever sits at its name is removed first (a link
        /// itself, never what it points to; never a directory), and the exclusive create fails rather than open a name
        /// that came back.
        func create() throws -> FileHandle {
            if unlink(url.path) != 0 && errno != ENOENT { throw BulkJobs.fileError(url, errno) }
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw BulkJobs.fileError(url, errno) }
            do {
                let created = try Self.status(of: fd, url)
                guard created.links == 1, created.size == 0 else { throw replaced() }
                guard fchmod(fd, 0o600) == 0 else { throw BulkJobs.fileError(url, errno) }  // whatever the umask
                identity = created.identity
                return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            } catch {
                close(fd)
                throw error
            }
        }

        /// The part's length, when its name is still the file this call wrote or checked (never a link); else an error.
        func checked() throws -> Int64 {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw BulkJobs.fileError(url, errno) }
            let now = try Status(info, url)
            guard let identity, now.identity == identity, now.links == 1 else { throw replaced() }
            return now.size
        }

        /// Before the move: the part, still the same file, takes the permission bits of a regular file at
        /// `destination`, so the move keeps them; otherwise it is readable by this user only, so a new file at
        /// `destination` is too. The bits are set on the open file (`fchmod`), never through a link, and the name is
        /// checked again afterwards.
        func seal(_ destination: URL) throws {
            var mode: mode_t = 0o600
            var target = stat()
            if lstat(destination.path, &target) == 0 && (target.st_mode & 0o170000) == 0o100000 {
                mode = target.st_mode & 0o7777
            }
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw BulkJobs.fileError(url, errno) }
            defer { close(fd) }
            let opened = try Self.status(of: fd, url)
            guard let identity, opened.identity == identity, opened.links == 1 else { throw replaced() }
            guard fchmod(fd, mode) == 0 else { throw BulkJobs.fileError(url, errno) }
            _ = try checked()
        }

        /// Deletes the part's name, best effort (its name only: never a directory and never what a link points to).
        func remove() {
            unlink(url.path)
        }

        private func replaced() -> CocoaError {
            CocoaError(
                .fileWriteUnknown,
                userInfo: [
                    NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: POSIXError(.ESTALE),
                    NSLocalizedFailureReasonErrorKey: "The partial file was replaced during the download.",
                ])
        }

        private static func status(of fd: Int32, _ url: URL) throws -> Status {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw BulkJobs.fileError(url, errno) }
            return try Status(info, url)
        }

        /// Device and inode: the same file under any name.
        struct Identity: Equatable {
            let device: UInt64
            let inode: UInt64
        }

        /// What one `lstat` or `fstat` of the part says; anything but a regular file is a file error.
        struct Status {
            let identity: Identity
            let size: Int64
            let links: UInt64
            let owner: uid_t

            init(_ info: stat, _ url: URL) throws {
                switch info.st_mode & 0o170000 {
                case 0o100000: break  // a regular file
                case 0o120000: throw BulkJobs.fileError(url, ELOOP)  // a symbolic link: what O_NOFOLLOW refuses
                case 0o040000: throw BulkJobs.fileError(url, EISDIR)
                default: throw BulkJobs.fileError(url, EINVAL)  // a FIFO, a device or a socket
                }
                identity = Identity(
                    device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(truncatingIfNeeded: info.st_ino))
                size = Int64(info.st_size)
                links = UInt64(truncatingIfNeeded: info.st_nlink)
                owner = info.st_uid
            }
        }
    }
#endif
