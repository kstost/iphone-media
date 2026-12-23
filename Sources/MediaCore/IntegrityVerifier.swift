import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct FileDigest: Codable, Equatable, Sendable {
    public let bytes: Int64
    public let sha256: String

    public init(bytes: Int64, sha256: String) {
        self.bytes = bytes
        self.sha256 = sha256
    }
}

public enum VerificationError: Error, CustomStringConvertible, Equatable {
    case notRegularFile(String)
    case sizeMismatch(expected: Int64, actual: Int64)
    case invalidExpectedSize
    case changedDuringRead(String)
    case io(String)

    public var description: String {
        switch self {
        case .notRegularFile(let p): return "Not a regular file (or a symbolic link): \(p)"
        case let .sizeMismatch(e, a): return "Size mismatch: expected \(e), actual \(a)"
        case .invalidExpectedSize: return "Invalid expected size"
        case .changedDuringRead(let p): return "File changed during verification: \(p)"
        case .io(let m): return "Read error: \(m)"
        }
    }
}

/// 검증 수준 (명세 9.1).
public enum VerificationLevel: String, Codable, Comparable, Sendable {
    case v0 = "V0"   // 완료 콜백만
    case v1 = "V1"   // 크기 일치 + 로컬 해시
    case v2 = "V2"   // 최종 파일 재읽기 해시 일치 + 기록 영속화
    case v3 = "V3"   // 소스 직접 읽기/독립 재다운로드 해시가 최종 백업과 일치

    private var rank: Int { ["V0": 0, "V1": 1, "V2": 2, "V3": 3][rawValue]! }
    public static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
}

public enum IntegrityVerifier {
    public static let chunkSize = 4 * 1024 * 1024

    /// 4 MiB 단위 스트리밍 SHA-256. O_NOFOLLOW로 열고, 읽기 전후 fstat과 경로 lstat을 비교해
    /// 검증 도중 변경·교체가 감지되면 실패한다.
    /// fromDisk: 방금 쓴 내용이 메모리 캐시에서 되돌아오지 않도록 캐시를 비우고 저장 장치에서 읽는다.
    public static func digestFile(at url: URL, expectedBytes: Int64? = nil, fromDisk: Bool = false) throws -> FileDigest {
        if let expectedBytes, expectedBytes <= 0 { throw VerificationError.invalidExpectedSize }
        let path = url.path
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ELOOP { throw VerificationError.notRegularFile(path) }
            throw VerificationError.io("\(path): \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }

        var before = stat()
        guard fstat(fd, &before) == 0 else { throw VerificationError.io("fstat \(path)") }
        guard Posix.isRegular(before.st_mode) else { throw VerificationError.notRegularFile(path) }

        if fromDisk && !Posix.dropCachedPages(fd: fd, size: Int64(before.st_size)) {
            logDetail("could not clear the file cache for \(path); the re-read may come from memory")
        }

        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16)
        defer { buffer.deallocate() }
        var hasher = SHA256Hasher()
        var total: Int64 = 0
        while true {
            let n = read(fd, buffer, chunkSize)
            if n < 0 {
                if errno == EINTR { continue }
                throw VerificationError.io("read \(path): \(String(cString: strerror(errno)))")
            }
            if n == 0 { break }
            hasher.update(UnsafeRawBufferPointer(start: buffer, count: n))
            total += Int64(n)
        }

        var after = stat()
        guard fstat(fd, &after) == 0 else { throw VerificationError.io("fstat \(path)") }
        guard let current = Posix.lstatInfo(path) else { throw VerificationError.changedDuringRead(path) }
        if before.st_size != after.st_size || before.st_ino != after.st_ino
            || Posix.mtime(before) != Posix.mtime(after)
            || Int64(after.st_size) != total
            || current.st_ino != after.st_ino || current.st_dev != after.st_dev {
            throw VerificationError.changedDuringRead(path)
        }
        if let expectedBytes, expectedBytes != total {
            throw VerificationError.sizeMismatch(expected: expectedBytes, actual: total)
        }
        return FileDigest(bytes: total, sha256: hasher.finalizeHex())
    }

    /// 메인 액터를 막지 않도록 분리된 작업에서 해시를 계산한다.
    public static func digestOffMain(at url: URL, expectedBytes: Int64? = nil, fromDisk: Bool = false) async throws -> FileDigest {
        try await offMain { try digestFile(at: url, expectedBytes: expectedBytes, fromDisk: fromDisk) }
    }
}

/// Tie a verified digest to the file still present at the recorded path.
/// Recheck the whole group after all asynchronous work and the intent log sync.
struct BackupIdentity {
    let relativePath: String
    let url: URL
    private let original: stat

    init(root: URL, relativePath: String, digest: FileDigest) throws {
        self.relativePath = relativePath
        url = try Posix.resolveInside(root: root, relative: relativePath)
        try Posix.ensureNoSymlinkParents(root: root, relative: relativePath)
        guard let info = Posix.lstatInfo(url.path), Posix.isRegular(info.st_mode),
              Int64(info.st_size) == digest.bytes else { throw VerificationError.changedDuringRead(url.path) }
        original = info
    }

    func validate(root: URL) throws {
        try Posix.ensureNoSymlinkParents(root: root, relative: relativePath)
        guard let current = Posix.lstatInfo(url.path), Posix.isRegular(current.st_mode),
              current.st_dev == original.st_dev, current.st_ino == original.st_ino,
              current.st_size == original.st_size, Posix.mtime(current) == Posix.mtime(original),
              Self.ctime(current) == Self.ctime(original) else { throw VerificationError.changedDuringRead(url.path) }
    }

    private static func ctime(_ info: stat) -> (Int, Int) {
        #if canImport(Darwin)
        let value = info.st_ctimespec
        #else
        let value = info.st_ctim
        #endif
        return (Int(value.tv_sec), Int(value.tv_nsec))
    }
}
