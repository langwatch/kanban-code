import Foundation

/// Size, date and kind of a path from one `lstat`.
///
/// `FileManager.attributesOfItem` also looks up the names of the owner and the
/// group, which on Linux reads /etc/passwd and /etc/group for every call. The
/// scans that run every few seconds over thousands of files read this instead.
/// Like `attributesOfItem`, a symbolic link is described itself, not followed.
public struct FileFacts: Equatable, Sendable {
    public enum Kind: Sendable { case file, directory, symlink, other }

    public let kind: Kind
    public let size: Int
    public let modified: Date
    public let inode: UInt64
    /// The permission bits.
    public let mode: Int

    /// Nil when nothing is at the path.
    public init?(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let time = info.st_mtimespec
        #else
        let time = info.st_mtim
        #endif
        switch info.st_mode & S_IFMT {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .directory
        case S_IFLNK: kind = .symlink
        default: kind = .other
        }
        size = Int(info.st_size)
        modified = Date(timeIntervalSinceReferenceDate:
            Double(time.tv_sec) - Date.timeIntervalBetween1970AndReferenceDate + 1.0e-9 * Double(time.tv_nsec))
        inode = UInt64(info.st_ino)
        mode = Int(info.st_mode & 0o7777)
    }
}
