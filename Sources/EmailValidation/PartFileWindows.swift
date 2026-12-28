#if os(Windows)
    import Foundation
    import WinSDK
    import ucrt

    /// `download`'s own partial file on Windows: always a new file, `<UUID>.<name>.<job id>.<shape>.part` beside the
    /// destination.
    ///
    /// Whose file a leftover is cannot be told here as on the POSIX systems (`PartFile.swift`), so none is ever
    /// continued or touched. The new file is created by this call alone (`_O_EXCL`), no other program can open, replace
    /// or delete it while it is written (`_SH_DENYRW`), and it is deleted when the call fails.
    final class PartFile: @unchecked Sendable {
        /// A cut download starts again from byte 0.
        static let continues = false

        let url: URL
        /// Where the download starts: always byte 0.
        let size: Int64 = 0

        private init(_ url: URL) {
            self.url = url
        }

        /// Chooses the new file's name; nothing that exists is looked at, so `resume` changes nothing.
        static func check(_ url: URL, resume: Bool) throws -> PartFile {
            // `Foundation.`, because the Windows headers have a `UUID` too
            let name = "\(Foundation.UUID().uuidString).\(url.lastPathComponent)"
            return PartFile(url.deletingLastPathComponent().appendingPathComponent(name))
        }

        /// Never reached, because `size` is 0: there is nothing to append to.
        func append() throws -> FileHandle {
            throw BulkJobs.fileError(url, EINVAL)
        }

        /// Creates the file; a name that exists already is a file error.
        func create() throws -> FileHandle {
            var fd: Int32 = -1
            let code = url.path.withCString(encodedAs: UTF16.self) { name in
                _wsopen_s(
                    &fd, name, _O_WRONLY | _O_CREAT | _O_EXCL | _O_BINARY | _O_NOINHERIT, _SH_DENYRW,
                    _S_IREAD | _S_IWRITE)
            }
            guard code == 0, fd >= 0 else { throw BulkJobs.fileError(url, code) }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }

        /// The part's length. A name that is gone, or that is no regular file (a link, a directory), is a file error.
        func checked() throws -> Int64 {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw BulkJobs.fileError(url, EINVAL)
            }
            return BulkJobs.fileSize(url)
        }

        /// Before the move: the part must still be a regular file. Windows has no permission bits to take over.
        func seal(_ destination: URL) throws {
            _ = try checked()
        }

        /// Deletes the part, best effort (its name only: never a directory and never what a link points to).
        func remove() {
            _ = url.path.withCString(encodedAs: UTF16.self) { DeleteFileW($0) }
        }
    }

    extension BulkJobs {
        /// Moves `part` onto `destination` in one step, replacing a file there.
        static func move(_ part: URL, onto destination: URL) throws {
            let moved = part.path.withCString(encodedAs: UTF16.self) { from in
                destination.path.withCString(encodedAs: UTF16.self) { to in
                    MoveFileExW(from, to, DWORD(MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
                }
            }
            guard moved else { throw fileError(destination, EIO) }
        }

        /// Settles the destination before any request: only a regular file there is replaced. A link is not followed
        /// here: it throws a file error, as a directory does.
        static func destination(_ fileURL: URL) throws -> URL {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else {
                return fileURL  // nothing there (or not readable: writing the partial file reports it)
            }
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw fileError(fileURL, EINVAL) }
            return fileURL
        }
    }
#endif
