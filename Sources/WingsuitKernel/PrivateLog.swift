import Foundation

/// Enforce owner-only permissions on new and existing logs. Never follow a
/// redirected log path or change the permissions of a hard-linked document.
package enum PrivateLog {
    package static func append(_ data: Data, to file: URL, header: String = "") {
        let fd = open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              (info.st_mode & S_IFMT) == S_IFREG, fchmod(fd, 0o600) == 0 else { return }
        if info.st_size == 0, !header.isEmpty {
            try? handle.write(contentsOf: Data(header.utf8) + data)
        } else {
            try? handle.write(contentsOf: data)
        }
    }
}
