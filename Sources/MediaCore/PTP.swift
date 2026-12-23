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

    public static let opGetObject: UInt16 = 0x1009

    public static func getObject(_ handle: UInt32) -> Data {
        command(code: opGetObject, params: [handle])
    }

    /// File bytes from a GetObject data phase. The size must equal the ObjectInfo size;
    /// a data container header is removed only when that is what makes the size match.
    public static func objectPayload(_ data: Data, expected: Int64) throws -> Data {
        if Int64(data.count) == expected { return Data(data) }
        let head = [UInt8](data.prefix(12))
        if head.count == 12, Int64(data.count) == expected + 12, Int64(read32(head, 0)) == Int64(data.count),
           read16(head, 4) == typeData {
            return Data(data.dropFirst(12))
        }
        throw ParseError.lengthMismatch(declared: Int(expected), actual: data.count)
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
            while !isRoot(parent, storageID: info.storageID, parentInfo: infos[parent]) {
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

    /// Root markers: 0 and 0xFFFFFFFF per ISO 15740. iOS also reports the storage ID
    /// itself (e.g. 0x00010004) as the parent of its top-level DCIM folder. Object handles
    /// can numerically reach that value in the same session, so the storage ID counts as
    /// root when no object has that number or that object is not a folder (a file cannot
    /// be a parent). If it is a folder, the scan treats the parent as ambiguous and fails.
    /// A wrong root decision could only drop a path component, which fails the match.
    public static func isRoot(_ parent: UInt32, storageID: UInt32, parentInfo: PTPObjectInfo?) -> Bool {
        parent == 0 || parent == 0xFFFF_FFFF || (parent == storageID && !(parentInfo?.isFolder ?? false))
    }

    public static func norm(_ s: String) -> String { s.precomposedStringWithCanonicalMapping }
}

/// PTP DeviceInfo dataset (ISO 15740 5.5.1), fields needed for diagnostics.
public struct PTPDeviceInfo: Equatable, Sendable {
    public var standardVersion: UInt16
    public var vendorExtensionID: UInt32
    public var vendorExtensionVersion: UInt16
    public var vendorExtensionDesc: String
    public var functionalMode: UInt16
    public var operations: [UInt16]
    public var events: [UInt16]
    public var deviceProperties: [UInt16]
    public var captureFormats: [UInt16]
    public var imageFormats: [UInt16]
    public var manufacturer: String
    public var model: String
    public var deviceVersion: String
}

extension PTP {
    public static let opGetDeviceInfo: UInt16 = 0x1001
    public static let opGetStorageIDs: UInt16 = 0x1004
    public static let opGetObjectPropsSupported: UInt16 = 0x9801
    public static let opGetObjectPropList: UInt16 = 0x9805
    public static let propObjectFileName: UInt32 = 0xDC07

    /// UInt16 array dataset (count + values), e.g. GetObjectPropsSupported.
    public static func parseHandles16(_ data: Data) throws -> [UInt16] {
        let b = [UInt8](data)
        var o = 0
        if b.count >= 12, read32(b, 0) == UInt32(b.count), read16(b, 4) == typeData { o = 12 }
        guard b.count - o >= 4 else { throw ParseError.tooShort(b.count) }
        let n = Int(read32(b, o))
        guard b.count - o - 4 == n * 2 else { throw ParseError.lengthMismatch(declared: n, actual: (b.count - o - 4) / 2) }
        return (0..<n).map { read16(b, o + 4 + $0 * 2) }
    }

    public static func parseDeviceInfo(_ data: Data) throws -> PTPDeviceInfo {
        let b = [UInt8](data)
        var o = 0
        if b.count >= 12, read32(b, 0) == UInt32(b.count), read16(b, 4) == typeData { o = 12 }
        func need(_ n: Int) throws { guard o + n <= b.count else { throw ParseError.tooShort(b.count) } }
        func u16() throws -> UInt16 { try need(2); defer { o += 2 }; return read16(b, o) }
        func u32() throws -> UInt32 { try need(4); defer { o += 4 }; return read32(b, o) }
        func str() throws -> String { let (s, next) = try readString(b, o); o = next; return s }
        func arr16() throws -> [UInt16] {
            let n = Int(try u32())
            try need(n * 2)
            defer { o += n * 2 }
            return (0..<n).map { read16(b, o + $0 * 2) }
        }
        return PTPDeviceInfo(
            standardVersion: try u16(), vendorExtensionID: try u32(), vendorExtensionVersion: try u16(),
            vendorExtensionDesc: try str(), functionalMode: try u16(),
            operations: try arr16(), events: try arr16(), deviceProperties: try arr16(),
            captureFormats: try arr16(), imageFormats: try arr16(),
            manufacturer: try str(), model: try str(), deviceVersion: try str())
    }

    /// Element count at the start of an ObjectPropList dataset (u32), skipping a container header.
    public static func leadingCount(_ data: Data) -> UInt32? {
        let b = [UInt8](data)
        var o = 0
        if b.count >= 12, read32(b, 0) == UInt32(b.count), read16(b, 4) == typeData { o = 12 }
        guard b.count - o >= 4 else { return nil }
        return read32(b, o)
    }

    public static let operationNames: [UInt16: String] = [
        0x1001: "GetDeviceInfo", 0x1002: "OpenSession", 0x1003: "CloseSession",
        0x1004: "GetStorageIDs", 0x1005: "GetStorageInfo", 0x1006: "GetNumObjects",
        0x1007: "GetObjectHandles", 0x1008: "GetObjectInfo", 0x1009: "GetObject",
        0x100A: "GetThumb", 0x100B: "DeleteObject", 0x100C: "SendObjectInfo",
        0x100D: "SendObject", 0x100E: "InitiateCapture", 0x100F: "FormatStore",
        0x1010: "ResetDevice", 0x1011: "SelfTest", 0x1012: "SetObjectProtection",
        0x1013: "PowerDown", 0x1014: "GetDevicePropDesc", 0x1015: "GetDevicePropValue",
        0x1016: "SetDevicePropValue", 0x1017: "ResetDevicePropValue", 0x1018: "TerminateOpenCapture",
        0x1019: "MoveObject", 0x101A: "CopyObject", 0x101B: "GetPartialObject",
        0x101C: "InitiateOpenCapture",
        0x9801: "GetObjectPropsSupported (MTP)", 0x9802: "GetObjectPropDesc (MTP)",
        0x9803: "GetObjectPropValue (MTP)", 0x9804: "SetObjectPropValue (MTP)",
        0x9805: "GetObjectPropList (MTP)", 0x9806: "SetObjectPropList (MTP)",
        0x9810: "GetObjectReferences (MTP)", 0x9811: "SetObjectReferences (MTP)",
        0x95C1: "GetPartialObject64 (MTP ext)",
    ]

    public static let responseNames: [UInt16: String] = [
        0x2001: "OK", 0x2002: "GeneralError", 0x2003: "SessionNotOpen", 0x2005: "OperationNotSupported",
        0x2007: "IncompleteTransfer", 0x2008: "InvalidStorageID", 0x201A: "InvalidParentObject",
        0x2006: "ParameterNotSupported", 0x2009: "InvalidObjectHandle",
        0x2019: "DeviceBusy", 0x201D: "InvalidParameter",
        0xA801: "InvalidObjectPropCode (MTP)", 0xA802: "InvalidObjectPropFormat (MTP)",
        0xA808: "SpecificationByGroupUnsupported (MTP)", 0xA809: "SpecificationByDepthUnsupported (MTP)",
        0xA80A: "ObjectTooLarge (MTP)",
    ]

    public static func hex(_ v: UInt16) -> String { String(format: "0x%04X", v) }
}

extension PTP {
    /// Best-effort decode of an ObjectPropList whose elements are all string-typed (0xFFFF),
    /// e.g. a list requested for ObjectFileName only. Stops at the first non-string element.
    public static func parseStringPropList(_ data: Data, limit: Int = .max) -> [(handle: UInt32, prop: UInt16, value: String)] {
        let b = [UInt8](data)
        var o = 0
        if b.count >= 12, read32(b, 0) == UInt32(b.count), read16(b, 4) == typeData { o = 12 }
        guard b.count - o >= 4 else { return [] }
        let n = Int(read32(b, o)); o += 4
        var out: [(handle: UInt32, prop: UInt16, value: String)] = []
        for _ in 0..<n {
            guard out.count < limit, o + 8 <= b.count, read16(b, o + 6) == 0xFFFF else { break }
            let handle = read32(b, o), prop = read16(b, o + 4)
            guard let (value, next) = try? readString(b, o + 8) else { break }
            out.append((handle, prop, value))
            o = next
        }
        return out
    }
}

extension PTP {
    public enum PropValue: Equatable, Sendable, CustomStringConvertible {
        case int(Int64), uint(UInt64), wide(String), string(String), array(Int)
        public var description: String {
            switch self {
            case .int(let v): return "\(v)"
            case .uint(let v): return "\(v)"
            case .wide(let v): return v
            case .string(let v): return "\"\(v)\""
            case .array(let n): return "[\(n) items]"
            }
        }
    }

    public struct PropElement: Equatable, Sendable {
        public var handle: UInt32
        public var prop: UInt16
        public var type: UInt16
        public var value: PropValue
    }

    /// Decodes an MTP ObjectPropList dataset. `complete` is false if decoding stopped early.
    public static func parsePropList(_ data: Data) -> (elements: [PropElement], declared: Int, complete: Bool) {
        let b = [UInt8](data)
        var o = 0
        if b.count >= 12, read32(b, 0) == UInt32(b.count), read16(b, 4) == typeData { o = 12 }
        guard b.count - o >= 4 else { return ([], 0, false) }
        let n = Int(read32(b, o)); o += 4
        var out: [PropElement] = []
        func width(_ t: UInt16) -> Int? {
            switch t {
            case 1, 2: return 1
            case 3, 4: return 2
            case 5, 6: return 4
            case 7, 8: return 8
            case 9, 10: return 16
            default: return nil
            }
        }
        func scalar(_ t: UInt16, _ at: Int) -> PropValue {
            let w = width(t)!
            if w == 16 {
                return .wide((0..<16).reversed().map { String(format: "%02x", b[at + $0]) }.joined())
            }
            var u: UInt64 = 0
            for i in 0..<w { u |= UInt64(b[at + i]) << (8 * UInt64(i)) }
            if t % 2 == 1 {
                let shift = UInt64(64 - 8 * w)
                return .int(Int64(bitPattern: u << shift) >> Int64(shift))
            }
            return .uint(u)
        }
        for _ in 0..<n {
            guard o + 8 <= b.count else { return (out, n, false) }
            let handle = read32(b, o), prop = read16(b, o + 4), type = read16(b, o + 6)
            o += 8
            if type == 0xFFFF {
                guard let (v, next) = try? readString(b, o) else { return (out, n, false) }
                out.append(PropElement(handle: handle, prop: prop, type: type, value: .string(v))); o = next
            } else if let w = width(type) {
                guard o + w <= b.count else { return (out, n, false) }
                out.append(PropElement(handle: handle, prop: prop, type: type, value: scalar(type, o))); o += w
            } else if type & 0x4000 != 0, let w = width(type & 0x0FFF) {
                guard o + 4 <= b.count else { return (out, n, false) }
                let count = Int(read32(b, o)); o += 4
                guard o + count * w <= b.count else { return (out, n, false) }
                out.append(PropElement(handle: handle, prop: prop, type: type, value: .array(count))); o += count * w
            } else {
                return (out, n, false)
            }
        }
        return (out, n, o == b.count)
    }

    public static let propNames: [UInt16: String] = [
        0xDC01: "StorageID", 0xDC02: "ObjectFormat", 0xDC03: "ProtectionStatus", 0xDC04: "ObjectSize",
        0xDC05: "AssociationType", 0xDC06: "AssociationDesc", 0xDC07: "ObjectFileName",
        0xDC08: "DateCreated", 0xDC09: "DateModified", 0xDC0A: "Keywords", 0xDC0B: "ParentObject",
        0xDC0C: "AllowedFolderContents", 0xDC0D: "Hidden", 0xDC0E: "SystemObject",
        0xDC41: "PersistentUniqueObjectIdentifier", 0xDC42: "SyncID", 0xDC44: "Name",
        0xDC46: "Artist", 0xDC47: "DateAuthored", 0xDC48: "Description", 0xDC4E: "DateAdded",
        0xDC87: "Width", 0xDC88: "Height", 0xDC89: "Duration",
    ]
}
