import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 대상 볼륨의 식별 정보. 쓰기·삭제 직전에 다시 비교한다.
public struct VolumeIdentity: Codable, Equatable, Sendable {
    public var volumeUUID: String?
    public var deviceID: UInt64
    public var mountPoint: String?
    public var fileSystem: String?
}

public enum VolumeGuard {
    /// 대상 경로를 준비하고 정규화된 절대 경로를 반환한다.
    /// /Volumes/<이름> 아래라면 그 볼륨이 실제로 마운트되어 있는지(시스템 디스크와 다른 장치인지) 확인해,
    /// SSD가 빠진 상태에서 같은 경로가 시스템 디스크에 만들어지는 상황을 막는다.
    public static func prepareRoot(_ path: String, create: Bool) throws -> URL {
        let std = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
        try checkMount(std)
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: std, isDirectory: &isDir) {
            guard create else { throw MediaError.destination("Destination path does not exist: \(std)") }
            do {
                try FileManager.default.createDirectory(atPath: std, withIntermediateDirectories: true)
            } catch {
                throw MediaError.destination("Failed to create destination path: \(std): \(error.localizedDescription)")
            }
        } else if !isDir.boolValue {
            throw MediaError.destination("Destination path is not a directory: \(std)")
        }
        guard let real = Posix.realPath(std) else { throw MediaError.destination("Cannot resolve path: \(std)") }
        if access(real, W_OK) != 0 { throw MediaError.destination("No write permission: \(real)") }
        return URL(fileURLWithPath: real, isDirectory: true)
    }

    /// /Volumes/<이름> 아래 경로라면 해당 볼륨이 실제 마운트(시스템 디스크와 다른 장치)인지 확인한다.
    public static func checkMount(_ path: String) throws {
        let std = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
        let parts = std.split(separator: "/").map(String.init)
        guard parts.count >= 2 && parts[0] == "Volumes" else { return }
        let mount = "/Volumes/" + parts[1]
        guard let mountSt = Posix.statInfo(mount), Posix.isDirectory(mountSt.st_mode) else {
            throw MediaError.destination("Volume is not mounted: \(mount)")
        }
        guard let rootSt = Posix.statInfo("/") else { throw MediaError.destination("Cannot read information for /") }
        if mountSt.st_dev == rootSt.st_dev {
            throw MediaError.destination("\(mount) is on the same device as the system disk. The external volume may be disconnected, or this is a system volume link. Specify the real path.")
        }
    }

    public static func identify(_ root: URL) throws -> VolumeIdentity {
        guard let st = Posix.statInfo(root.path), Posix.isDirectory(st.st_mode) else {
            throw MediaError.destination("Cannot verify destination root: \(root.path)")
        }
        var uuid: String?
        var mount: String?
        #if os(macOS)
        if let values = try? root.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey]) {
            uuid = values.volumeUUIDString
            mount = values.volume?.path
        }
        #endif
        return VolumeIdentity(volumeUUID: uuid, deviceID: UInt64(st.st_dev), mountPoint: mount,
                              fileSystem: fileSystemName(root.path))
    }

    /// 쓰기/삭제 직전 호출. 볼륨이 바뀌었거나 사라졌으면 즉시 중단한다.
    public static func check(_ root: URL, expected: VolumeIdentity) throws {
        let now: VolumeIdentity
        do { now = try identify(root) } catch {
            throw MediaError.destination("Destination volume disappeared: \(root.path)")
        }
        if now.deviceID != expected.deviceID {
            throw MediaError.destination("Destination volume device ID changed (possible disconnect/reconnect): \(root.path)")
        }
        if let a = expected.volumeUUID, let b = now.volumeUUID, a != b {
            throw MediaError.destination("Destination volume UUID changed: \(a) → \(b)")
        }
        if expected.volumeUUID != nil && now.volumeUUID == nil {
            throw MediaError.destination("Cannot re-verify destination volume UUID")
        }
    }

    public static func availableBytes(_ root: URL) -> Int64? {
        #if os(macOS)
        if let v = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let n = v.volumeAvailableCapacityForImportantUsage {
            return n
        }
        #endif
        var s = statvfs()
        guard statvfs(root.path, &s) == 0 else { return nil }
        return Int64(s.f_bavail) * Int64(s.f_frsize)
    }

    public static func fileSystemName(_ path: String) -> String? {
        #if canImport(Darwin)
        var s = statfs()
        guard statfs(path, &s) == 0 else { return nil }
        return withUnsafeBytes(of: &s.f_fstypename) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        #else
        return nil // macOS 외 플랫폼에서는 확인하지 않음(테스트용)
        #endif
    }

    /// 파일시스템별 최대 파일 크기 한계(알려진 경우).
    public static func maxFileSize(fileSystem: String?) -> Int64? {
        switch fileSystem?.lowercased() {
        case "msdos", "fat32", "0x4d44": return 4 * 1024 * 1024 * 1024 - 1
        default: return nil
        }
    }
}
