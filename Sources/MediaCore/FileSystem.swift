import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum FSError: Error, CustomStringConvertible, Equatable {
    case posix(op: String, path: String, code: Int32)
    case destinationExists(String)
    case unsafePathComponent(String)
    case notADirectory(String)
    case lockBusy(String)

    public var description: String {
        switch self {
        case let .posix(op, path, code):
            return "\(op)(\(path)) failed: \(String(cString: strerror(code))) [errno \(code)]"
        case .destinationExists(let p): return "Refusing to overwrite existing file: \(p)"
        case .unsafePathComponent(let c): return "Unsafe path component: \(c)"
        case .notADirectory(let p): return "Not a directory or is a symbolic link: \(p)"
        case .lockBusy(let p): return "In use by another iphone-media process: \(p)"
        }
    }

    public var isDiskFull: Bool {
        if case let .posix(_, _, code) = self { return code == ENOSPC || code == EDQUOT }
        return false
    }
}

enum Posix {
    static func error(_ op: String, _ path: String, _ code: Int32 = errno) -> FSError {
        .posix(op: op, path: path, code: code)
    }

    static func fileType(_ mode: mode_t) -> mode_t { mode & mode_t(S_IFMT) }
    static func isDirectory(_ mode: mode_t) -> Bool { fileType(mode) == mode_t(S_IFDIR) }
    static func isRegular(_ mode: mode_t) -> Bool { fileType(mode) == mode_t(S_IFREG) }

    static func lstatInfo(_ path: String) -> stat? {
        var st = stat()
        return lstat(path, &st) == 0 ? st : nil
    }

    static func statInfo(_ path: String) -> stat? {
        var st = stat()
        return stat(path, &st) == 0 ? st : nil
    }

    static func mtime(_ st: stat) -> (Int, Int) {
        #if canImport(Darwin)
        return (Int(st.st_mtimespec.tv_sec), Int(st.st_mtimespec.tv_nsec))
        #else
        return (Int(st.st_mtim.tv_sec), Int(st.st_mtim.tv_nsec))
        #endif
    }

    /// 파일 또는 디렉터리의 내용을 저장 장치에 동기화한다.
    /// full=true이면 Darwin에서 F_FULLFSYNC를 먼저 시도하고, 지원하지 않는 파일시스템이면 fsync로 대체한다.
    static func sync(_ url: URL, full: Bool) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw error("open", url.path) }
        defer { close(fd) }
        #if canImport(Darwin)
        if full && fcntl(fd, F_FULLFSYNC) == 0 { return }
        #endif
        if fsync(fd) != 0 {
            let code = errno
            // 일부 파일시스템은 디렉터리 fsync를 지원하지 않는다.
            if code == EINVAL || code == ENOTSUP || code == EBADF { return }
            throw error("fsync", url.path, code)
        }
    }

    /// 파일의 캐시된 페이지를 버려 다음 읽기가 저장 장치에서 이루어지게 한다. 내용은 바꾸지 않는다.
    /// 아직 기록되지 않은 페이지는 버리지 않고 먼저 기록한다(fsync, MS_SYNC).
    /// 드라이브 내부 캐시까지는 제어하지 못한다. 실패하면 false(읽기 자체는 계속 가능).
    static func dropCachedPages(fd: Int32, size: Int64) -> Bool {
        guard fsync(fd) == 0 else { return false }
        #if canImport(Darwin)
        // F_NOCACHE alone still returns pages that are already cached, so invalidate them first.
        var ok = fcntl(fd, F_NOCACHE, 1) != -1
        let window: Int64 = 1 << 30
        var offset: Int64 = 0
        while offset < size {
            let length = Int(min(window, size - offset))
            guard let map = mmap(nil, length, PROT_READ, MAP_SHARED, fd, off_t(offset)), map != MAP_FAILED else { return false }
            if msync(map, length, MS_SYNC | MS_INVALIDATE) != 0 { ok = false }
            munmap(map, length)
            offset += Int64(length)
        }
        return ok
        #else
        return posix_fadvise(fd, 0, 0, POSIX_FADV_DONTNEED) == 0
        #endif
    }

    /// 덮어쓰지 않는 원자적 이동. Darwin은 renamex_np(RENAME_EXCL),
    /// 지원하지 않으면 hard link + unlink(링크 생성 자체가 no-clobber)로 대체한다.
    static func moveNoClobber(from src: URL, to dst: URL) throws {
        #if canImport(Darwin)
        if renamex_np(src.path, dst.path, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        if code == EEXIST { throw FSError.destinationExists(dst.path) }
        if code != ENOTSUP && code != EINVAL { throw error("renamex_np", dst.path, code) }
        #endif
        if link(src.path, dst.path) != 0 {
            let code = errno
            if code == EEXIST { throw FSError.destinationExists(dst.path) }
            throw error("link", dst.path, code)
        }
        _ = unlink(src.path) // 남은 staging 파일은 이후 정리 단계에서 제거된다.
    }

    static func validateComponent(_ c: String) throws {
        if c.isEmpty || c == "." || c == ".." || c.contains("/") || c.contains("\0")
            || c.utf8.count > 255 {
            throw FSError.unsafePathComponent(c)
        }
    }

    /// root 아래에 구성 요소를 하나씩 만들며, 각 단계가 심볼릭 링크가 아닌 실제 디렉터리인지 확인한다.
    @discardableResult
    static func makeDirectories(root: URL, _ components: [String], mode: mode_t = 0o755) throws -> URL {
        var current = root
        for c in components {
            try validateComponent(c)
            current = current.appendingPathComponent(c, isDirectory: true)
            if mkdir(current.path, mode) != 0 && errno != EEXIST {
                throw error("mkdir", current.path)
            }
            guard let st = lstatInfo(current.path), isDirectory(st.st_mode) else {
                throw FSError.notADirectory(current.path)
            }
        }
        return current
    }

    /// root 기준 상대 경로를 검사하고 URL로 변환한다. 절대 경로, "..", 빈 요소는 거부.
    static func resolveInside(root: URL, relative: String) throws -> URL {
        if relative.hasPrefix("/") { throw FSError.unsafePathComponent(relative) }
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var url = root
        for p in parts {
            try validateComponent(p)
            url.appendPathComponent(p)
        }
        return url
    }

    /// 상대 경로의 상위 디렉터리들이 모두 실제 디렉터리인지(심볼릭 링크 없음) 확인한다.
    static func ensureNoSymlinkParents(root: URL, relative: String) throws {
        let parts = relative.split(separator: "/").map(String.init).dropLast()
        var url = root
        for p in parts {
            url.appendPathComponent(p)
            guard let st = lstatInfo(url.path), isDirectory(st.st_mode) else {
                throw FSError.notADirectory(url.path)
            }
        }
    }

    /// 임시 파일에 쓰고 동기화한 뒤 원자적으로 교체한다. 디렉터리도 동기화한다.
    static func writeDurably(_ data: Data, to url: URL, fullSync: Bool) throws {
        let dir = url.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString.prefix(8))")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw error("open", tmp.path) }
        do {
            try writeAll(fd: fd, data: data, path: tmp.path)
            #if canImport(Darwin)
            if !(fullSync && fcntl(fd, F_FULLFSYNC) == 0) {
                if fsync(fd) != 0 { throw error("fsync", tmp.path) }
            }
            #else
            if fsync(fd) != 0 { throw error("fsync", tmp.path) }
            #endif
            close(fd)
        } catch {
            close(fd)
            unlink(tmp.path)
            throw error
        }
        if rename(tmp.path, url.path) != 0 {
            let code = errno
            unlink(tmp.path)
            throw error("rename", url.path, code)
        }
        try sync(dir, full: fullSync)
    }

    static func writeAll(fd: Int32, data: Data, path: String) throws {
        try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            var offset = 0
            while offset < buf.count {
                let n = write(fd, base + offset, buf.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw error("write", path)
                }
                offset += n
            }
        }
    }

    static func realPath(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }
}

/// 동시 실행 방지용 advisory 파일 잠금(flock).
public final class FileLock {
    private let fd: Int32

    public init(url: URL, exclusive: Bool) throws {
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw Posix.error("open", url.path) }
        if flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) != 0 {
            close(fd)
            throw FSError.lockBusy(url.path)
        }
        self.fd = fd
    }

    deinit {
        flock(fd, LOCK_UN)
        close(fd)
    }
}
