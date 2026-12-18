import Foundation

/// PTP(ISO 15740) 컨테이너 인코딩/디코딩. 장치에 직접 객체 목록을 묻는 데 사용한다.
public enum PTP {
    public static let opGetObjectHandles: UInt16 = 0x1007
    public static let responseOK: UInt16 = 0x2001
    static let typeCommand: UInt16 = 1
    static let typeData: UInt16 = 2

    public enum ParseError: Error, CustomStringConvertible, Equatable {
        case tooShort(Int)
        case lengthMismatch(declared: Int, actual: Int)
        public var description: String {
            switch self {
            case .tooShort(let n): return "PTP data too short (\(n) bytes)"
            case let .lengthMismatch(d, a): return "PTP array length mismatch (declared \(d), actual \(a))"
            }
        }
    }

    /// 명령 컨테이너: length(u32) type(u16=1) code(u16) transactionID(u32) params(u32...), 리틀 엔디언.
    /// transactionID는 ImageCaptureCore가 세션에 맞게 채운다.
    public static func command(code: UInt16, params: [UInt32], transactionID: UInt32 = 0) -> Data {
        var d = Data()
        append32(&d, UInt32(12 + 4 * params.count))
        append16(&d, typeCommand)
        append16(&d, code)
        append32(&d, transactionID)
        for p in params { append32(&d, p) }
        return d
    }

    /// GetObjectHandles 명령: 모든 저장소(0xFFFFFFFF), 모든 형식(0), 계층 무관 전체(0).
    public static func getAllObjectHandles() -> Data {
        command(code: opGetObjectHandles, params: [0xFFFF_FFFF, 0, 0])
    }

    /// 데이터 단계에서 UInt32 배열(개수 + 핸들들)을 읽는다. 컨테이너 헤더가 붙어 있으면 건너뛴다.
    public static func parseHandles(_ data: Data) throws -> [UInt32] {
        let bytes = [UInt8](data)
        var offset = 0
        if bytes.count >= 12, read32(bytes, 0) == UInt32(bytes.count), read16(bytes, 4) == typeData {
            offset = 12
        }
        guard bytes.count - offset >= 4 else { throw ParseError.tooShort(bytes.count) }
        let count = Int(read32(bytes, offset))
        let available = (bytes.count - offset - 4) / 4
        guard count == available, (bytes.count - offset - 4) % 4 == 0 else {
            throw ParseError.lengthMismatch(declared: count, actual: available)
        }
        return (0..<count).map { read32(bytes, offset + 4 + $0 * 4) }
    }

    /// 응답 컨테이너의 응답 코드(offset 6). 컨테이너가 아니면 nil.
    public static func responseCode(_ data: Data?) -> UInt16? {
        guard let data, data.count >= 8 else { return nil }
        return read16([UInt8](data), 6)
    }

    static func append16(_ d: inout Data, _ v: UInt16) { d.append(UInt8(v & 0xff)); d.append(UInt8(v >> 8)) }
    static func append32(_ d: inout Data, _ v: UInt32) { for i in 0..<4 { d.append(UInt8((v >> (8 * UInt32(i))) & 0xff)) } }
    static func read16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }
    static func read32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }
}

/// PTP ObjectInfo 데이터셋(ISO 15740 5.5.2) 중 대조에 필요한 필드.
public struct PTPObjectInfo: Equatable, Sendable {
    public var storageID: UInt32
    public var format: UInt16
    /// 0xFFFFFFFF면 4GiB 이상(실제 크기 미상)
    public var compressedSize: UInt32
    public var parent: UInt32
    public var filename: String

    public static let associationFormat: UInt16 = 0x3001
    public var isFolder: Bool { format == Self.associationFormat }
    public var knownSize: Int64? { compressedSize == 0xFFFF_FFFF ? nil : Int64(compressedSize) }
}

extension PTP {
    public static let opGetObjectInfo: UInt16 = 0x1008

    public static func getObjectInfo(_ handle: UInt32) -> Data {
        command(code: opGetObjectInfo, params: [handle])
    }

    public static func parseObjectInfo(_ data: Data) throws -> PTPObjectInfo {
        let bytes = [UInt8](data)
        var o = 0
        if bytes.count >= 12, read32(bytes, 0) == UInt32(bytes.count), read16(bytes, 4) == typeData { o = 12 }
        guard bytes.count - o >= 53 else { throw ParseError.tooShort(bytes.count) }
        let storage = read32(bytes, o)
        let format = read16(bytes, o + 4)
        let size = read32(bytes, o + 8)
        let parent = read32(bytes, o + 38)
        let (name, _) = try readString(bytes, o + 52)
        return PTPObjectInfo(storageID: storage, format: format, compressedSize: size, parent: parent, filename: name)
    }

    /// PTP 문자열: u8 문자 수(종료 NUL 포함) + UTF-16LE.
    static func readString(_ b: [UInt8], _ offset: Int) throws -> (String, Int) {
        guard offset < b.count else { throw ParseError.tooShort(b.count) }
        let n = Int(b[offset])
        if n == 0 { return ("", offset + 1) }
        let end = offset + 1 + n * 2
        guard end <= b.count else { throw ParseError.tooShort(b.count) }
        var units: [UInt16] = []
        for i in 0..<n { units.append(read16(b, offset + 1 + i * 2)) }
        if units.last == 0 { units.removeLast() }
        return (String(decoding: units, as: UTF16.self), end)
    }
}

/// iPhone이 보고한 파일 목록과 ImageCaptureCore가 전달한 파일 목록을 경로·크기로 대조한다.
public enum CatalogReconciler {
    public struct DeviceFile: Hashable, Sendable {
        public var handle: UInt32
        public var path: String
        public var size: Int64?
    }

    /// 핸들→ObjectInfo에서 폴더 계층을 따라 파일 경로를 만든다. 부모를 찾을 수 없으면 nil 항목으로 보고.
    public static func deviceFiles(_ infos: [UInt32: PTPObjectInfo]) -> (files: [DeviceFile], unresolved: [String]) {
        var files: [DeviceFile] = []
        var unresolved: [String] = []
        for (handle, info) in infos where !info.isFolder {
            var parts = [info.filename]
            var parent = info.parent
            var ok = true
            var guardCount = 0
            while parent != 0 && parent != 0xFFFF_FFFF {
                guard let p = infos[parent], guardCount < 64 else { ok = false; break }
                parts.insert(p.filename, at: 0)
                parent = p.parent
                guardCount += 1
            }
            if ok { files.append(DeviceFile(handle: handle, path: norm(parts.joined(separator: "/")), size: info.knownSize)) }
            else { unresolved.append(info.filename) }
        }
        return (files, unresolved)
    }

    /// 대조 결과: iPhone에 있는데 받지 못한 파일, 크기가 다른 파일.
    public static func reconcile(device: [DeviceFile], received: [String: Int64?]) -> (missing: [String], sizeMismatch: [String]) {
        var missing: [String] = []
        var mismatch: [String] = []
        for f in device {
            guard let got = received[f.path] else { missing.append(f.path); continue }
            if let want = f.size, let got, got != want { mismatch.append(f.path) }
        }
        return (missing.sorted(), mismatch.sorted())
    }

    public static func norm(_ s: String) -> String { s.precomposedStringWithCanonicalMapping }
}
