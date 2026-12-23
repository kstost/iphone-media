import Foundation

// MARK: - 종료 코드 (명세 12장)

public enum ExitCode: Int32, Sendable {
    case success = 0
    case usage = 2
    case device = 3
    case catalog = 4
    case transfer = 5
    case destination = 6
    case deletion = 7
    case interrupted = 130
}

// MARK: - 오류

public enum MediaError: Error, CustomStringConvertible, Equatable {
    case usage(String)
    case device(String)
    /// iPhone이 잠겨 있어 접근이 거부됨(잠금 해제 후 재시도 가능)
    case locked(String)
    case authorization(String)
    case catalog(String)
    case transfer(String)
    case verification(String)
    case destination(String)
    case deletion(String)
    case timeout(String)
    case cancelled
    case unsupportedPlatform

    public var exitCode: ExitCode {
        switch self {
        case .usage: return .usage
        case .device, .locked, .authorization, .timeout, .unsupportedPlatform: return .device
        case .catalog: return .catalog
        case .transfer, .verification: return .transfer
        case .destination: return .destination
        case .deletion: return .deletion
        case .cancelled: return .interrupted
        }
    }

    public var description: String {
        switch self {
        case .usage(let m): return "Invalid arguments: \(m)"
        case .device(let m): return "Device error: \(m)"
        case .locked(let m): return "iPhone locked: \(m)"
        case .authorization(let m): return "Permission error: \(m)"
        case .catalog(let m): return "Catalog error: \(m)"
        case .transfer(let m): return "Copy error: \(m)"
        case .verification(let m): return "Verification error: \(m)"
        case .destination(let m): return "Destination volume/record error: \(m)"
        case .deletion(let m): return "Deletion blocked/failed: \(m)"
        case .timeout(let stage): return "Timed out: \(stage)"
        case .cancelled: return "Cancelled by user"
        case .unsupportedPlatform:
            return "ImageCaptureCore is not available on this platform. Device commands work only on macOS."
        }
    }
}

// MARK: - 장치

public struct DeviceInfo: Codable, Equatable, Sendable {
    /// ImageCaptureCore가 보고한 장치 식별 문자열(uuidString). 없으면 nil.
    public var rawID: String?
    public var name: String
    /// rawID에서 파생한 경로용 키(SHA-256 앞 12자리). rawID가 없으면 세션 한정 임시 키.
    public var deviceKey: String
    /// rawID가 있어 재연결 간 같은 기기로 볼 수 있는지 여부. false면 삭제 금지.
    public var hasStableID: Bool
    public var productKind: String?
    public var transport: String?
    public var usbLocationID: Int?

    public init(rawID: String?, name: String, productKind: String? = nil,
                transport: String? = nil, usbLocationID: Int? = nil) {
        self.rawID = rawID
        self.name = name
        self.productKind = productKind
        self.transport = transport
        self.usbLocationID = usbLocationID
        if let rawID, !rawID.isEmpty {
            self.deviceKey = String(SHA256Hasher.hex(of: Data(rawID.utf8)).prefix(12))
            self.hasStableID = true
        } else {
            self.deviceKey = "tmp" + String(SHA256Hasher.hex(of: Data(UUID().uuidString.utf8)).prefix(9))
            self.hasStableID = false
        }
    }

    /// 승인 문구 등에 쓰는 짧은 식별자(대문자 4자리).
    public var shortID: String { String(deviceKey.suffix(4)).uppercased() }
}

// MARK: - 소스 파일 (현재 세션 스냅샷의 값 타입)

public struct SourceFile: Codable, Equatable, Sendable {
    /// 세션 한정 핸들. "<세션 세대>#<번호>" 형식. 다른 세션에서는 무효.
    public var handle: String
    public var name: String
    public var folderPath: [String]
    /// 장치가 보고한 크기. 0 이하/미상이면 nil.
    public var size: Int64?
    public var creationDate: Date?
    public var modificationDate: Date?
    public var uti: String?
    public var ptpObjectHandle: UInt32?
    public var fingerprint: String?
    public var groupUUID: String?
    public var relatedUUID: String?
    public var pairedRawHandle: String?
    public var sidecarHandles: [String]
    /// mediaFiles 목록이 아닌 sidecarFiles로만 발견된 항목.
    public var isSidecarOnly: Bool
    /// The iPhone lists this file over PTP but ImageCaptureCore does not deliver it.
    /// Copied with PTP GetObject; its group is never deleted.
    public var isDeviceOnly: Bool

    public init(handle: String, name: String, folderPath: [String] = [], size: Int64?,
                creationDate: Date? = nil, modificationDate: Date? = nil, uti: String? = nil,
                ptpObjectHandle: UInt32? = nil, fingerprint: String? = nil,
                groupUUID: String? = nil, relatedUUID: String? = nil,
                pairedRawHandle: String? = nil, sidecarHandles: [String] = [],
                isSidecarOnly: Bool = false, isDeviceOnly: Bool = false) {
        self.handle = handle
        self.name = name
        self.folderPath = folderPath
        self.size = size
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.uti = uti
        self.ptpObjectHandle = ptpObjectHandle
        self.fingerprint = fingerprint
        self.groupUUID = groupUUID
        self.relatedUUID = relatedUUID
        self.pairedRawHandle = pairedRawHandle
        self.sidecarHandles = sidecarHandles
        self.isSidecarOnly = isSidecarOnly
        self.isDeviceOnly = isDeviceOnly
    }

    /// 보조 식별 키. 파일명·크기·날짜는 반복될 수 있으므로 단독으로 동일성을 증명하지 않는다.
    public var identityKey: String {
        let date = creationDate.map { String(Int64(($0.timeIntervalSince1970 * 1000).rounded())) } ?? "-"
        let sizeText = size.map(String.init) ?? "-"
        return (folderPath + [name]).joined(separator: "/") + "|" + sizeText + "|" + date
    }
}

// MARK: - 출력

/// 표준 출력은 결과/JSON, 표준 오류는 진행률/진단.
public protocol Output: AnyObject {
    func result(_ text: String)
    func info(_ text: String)
}

public final class StandardOutput: Output {
    public init() {}
    public func result(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }
    public func info(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
}

// MARK: - 형식 도우미

public enum Format {
    public static func bytes(_ n: Int64?) -> String {
        guard let n else { return "?" }
        let units = ["B", "KB", "MB", "GB", "TB"]
        var v = Double(n)
        var i = 0
        while v >= 1000 && i < units.count - 1 { v /= 1000; i += 1 }
        return i == 0 ? "\(n) B" : String(format: "%.1f %@", v, units[i])
    }

    public static func seconds(_ t: TimeInterval) -> String { String(format: "%.1fs", t) }

    public static func jsonString<T: Encodable>(_ value: T) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
