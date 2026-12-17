import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum RecordState: String, Codable, Sendable {
    case discovered, downloading, staged, verified, committed
    case deletePending, deleteRequested, deleted, deleteFailed
    case deleteUnknown, copyFailed, skipped
}

public struct MediaRecord: Codable, Equatable, Sendable {
    public var id: String
    public var deviceKey: String
    /// 마지막으로 이 레코드를 다룬 세션 세대.
    public var sourceSession: String
    public var sourceName: String
    /// 보조 식별 키(이름·크기·날짜). 동일성의 증명은 아니다.
    public var sourceIdentity: String?
    public var sourceFingerprint: String?
    public var groupID: String
    public var expectedBytes: Int64?
    /// 계획된 상대 경로(대상 루트 기준).
    public var plannedPath: String
    /// 실제 저장된 상대 경로.
    public var relativePath: String?
    public var digest: FileDigest?
    public var verificationLevel: VerificationLevel?
    /// V3 소스 검증을 통과한 세션 세대.
    public var sourceVerifiedSession: String?
    /// V3 확인 방법: fingerprint(iPhone 제공 값 비교) / range-read·re-download(원본 전체 재읽기 SHA-256)
    public var sourceVerificationMethod: String?
    /// 장치가 다른 이름(변환 등)으로 저장했는지. true면 삭제 금지.
    public var renamedByDevice: Bool
    public var state: RecordState
    public var lastError: String?
    public var attempts: Int
    public var updatedAt: Date

    public init(planned: PlannedFile, deviceKey: String, session: String) {
        id = planned.recordID
        self.deviceKey = deviceKey
        sourceSession = session
        sourceName = planned.sourceName
        sourceIdentity = planned.identityKey
        sourceFingerprint = planned.fingerprint
        groupID = planned.groupID
        expectedBytes = planned.expectedBytes
        plannedPath = planned.relativePath
        relativePath = nil
        digest = nil
        verificationLevel = nil
        sourceVerifiedSession = nil
        sourceVerificationMethod = nil
        renamedByDevice = false
        state = .discovered
        lastError = nil
        attempts = 0
        updatedAt = Date()
    }
}

public struct GroupRecord: Codable, Equatable, Sendable {
    public var id: String
    public var recordIDs: [String]
    public var deleteBlockedReasons: [String]
}

public struct ApprovalRecord: Codable, Equatable, Sendable {
    public var at: Date
    public var command: String
    public var deviceKey: String
    public var sessionGeneration: String
    public var volume: VolumeIdentity
    public var planHash: String
    public var candidateFiles: Int
    public var candidateGroups: Int
    public var confirmationPhrase: String
    public var iCloudWarningShown: Bool
}

public struct RunManifest: Codable, Sendable {
    public static let currentSchema = 1
    public var schemaVersion: Int
    public var runID: String
    public var command: String
    public var createdAt: Date
    public var updatedAt: Date
    public var device: DeviceInfo
    public var destRoot: String
    public var volume: VolumeIdentity
    public var timeZoneID: String
    public var planHash: String
    public var records: [MediaRecord]
    public var groups: [GroupRecord]
    public var approvals: [ApprovalRecord]
    public var lastEventSeq: Int
}

public struct ManifestEvent: Codable, Sendable {
    public var seq: Int
    public var at: Date
    public var kind: String
    public var record: MediaRecord?
    public var message: String?
}

/// 매니페스트 스냅샷(JSON) + 이벤트 로그(JSON Lines).
/// 상태 전이는 먼저 로그에 fsync로 기록되고, 스냅샷은 주기적으로/중요 시점에 원자적으로 교체된다.
/// 열 때는 스냅샷 이후의 로그 이벤트를 재생한다.
public final class ManifestStore {
    public let root: URL
    public let runID: String
    public private(set) var manifest: RunManifest
    private var index: [String: Int] = [:]
    private var logFD: Int32 = -1
    private var sinceCheckpoint = 0
    public var checkpointInterval = 50

    public static func metaDir(_ root: URL) -> URL { root.appendingPathComponent(".iphone-media", isDirectory: true) }

    public static func validateRunID(_ id: String) throws {
        let ok = !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        if !ok { throw MediaError.usage("Invalid run ID: \(id)") }
    }

    public static func newRunID(now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: now) + "-" + UUID().uuidString.prefix(4).lowercased()
    }

    public static func listRuns(root: URL) -> [String] {
        let dir = metaDir(root).appendingPathComponent("manifests")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
    }

    private init(root: URL, manifest: RunManifest) {
        self.root = root
        self.runID = manifest.runID
        self.manifest = manifest
        rebuildIndex()
    }

    deinit { if logFD >= 0 { close(logFD) } }

    private var manifestURL: URL {
        Self.metaDir(root).appendingPathComponent("manifests/\(runID).json")
    }
    private var logURL: URL {
        Self.metaDir(root).appendingPathComponent("logs/\(runID).jsonl")
    }

    public static func prepareMetaDirs(root: URL) throws {
        let meta = try Posix.makeDirectories(root: root, [".iphone-media"], mode: 0o700)
        for d in ["manifests", "logs", "staging", "quarantine"] {
            try Posix.makeDirectories(root: meta, [d], mode: 0o700)
        }
    }

    public static func create(root: URL, manifest: RunManifest) throws -> ManifestStore {
        try validateRunID(manifest.runID)
        try prepareMetaDirs(root: root)
        let store = ManifestStore(root: root, manifest: manifest)
        if FileManager.default.fileExists(atPath: store.manifestURL.path) {
            throw MediaError.destination("A manifest with this run ID already exists: \(manifest.runID)")
        }
        try store.openLog()
        try store.checkpoint()
        return store
    }

    public static func open(root: URL, runID: String) throws -> ManifestStore {
        try validateRunID(runID)
        let url = metaDir(root).appendingPathComponent("manifests/\(runID).json")
        guard let data = FileManager.default.contents(atPath: url.path) else {
            throw MediaError.destination("Manifest not found: \(url.path)")
        }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        var manifest: RunManifest
        do { manifest = try dec.decode(RunManifest.self, from: data) } catch {
            throw MediaError.destination("Failed to parse manifest: \(error)")
        }
        guard manifest.schemaVersion == RunManifest.currentSchema else {
            throw MediaError.destination("Unsupported manifest schema: \(manifest.schemaVersion)")
        }
        let store = ManifestStore(root: root, manifest: manifest)
        try store.replayLog()
        try store.openLog()
        return store
    }

    private func rebuildIndex() {
        index = [:]
        for (i, r) in manifest.records.enumerated() { index[r.id] = i }
    }

    private func replayLog() throws {
        guard let data = FileManager.default.contents(atPath: logURL.path) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let lines = data.split(separator: UInt8(ascii: "\n"))
        for (n, line) in lines.enumerated() {
            guard let ev = try? dec.decode(ManifestEvent.self, from: Data(line)) else {
                if n == lines.count - 1 { break } // 마지막 줄이 끊긴 경우(강제 종료)만 허용
                throw MediaError.destination("Event log corrupted (line \(n + 1)): \(logURL.path)")
            }
            guard ev.seq > manifest.lastEventSeq else { continue }
            apply(ev)
        }
    }

    private func apply(_ ev: ManifestEvent) {
        manifest.lastEventSeq = max(manifest.lastEventSeq, ev.seq)
        if ev.kind == "record", let r = ev.record {
            if let i = index[r.id] { manifest.records[i] = r } else {
                manifest.records.append(r)
                index[r.id] = manifest.records.count - 1
            }
        }
    }

    private func openLog() throws {
        guard logFD < 0 else { return }
        let fd = Glibc_or_Darwin_open(logURL.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw MediaError.destination("Cannot open log: \(logURL.path)") }
        logFD = fd
    }

    private func appendEvent(kind: String, record: MediaRecord?, message: String?) throws {
        let ev = ManifestEvent(seq: manifest.lastEventSeq + 1, at: Date(), kind: kind, record: record, message: message)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        var data = try enc.encode(ev)
        data.append(UInt8(ascii: "\n"))
        do {
            try Posix.writeAll(fd: logFD, data: data, path: logURL.path)
            if fsync(logFD) != 0 { throw Posix.error("fsync", logURL.path) }
        } catch {
            throw MediaError.destination("Failed to write event: \(error)")
        }
        apply(ev)
    }

    public func record(_ id: String) -> MediaRecord? { index[id].map { manifest.records[$0] } }

    /// 레코드 갱신을 로그에 영속화한 뒤 메모리에 반영한다.
    public func update(_ record: MediaRecord) throws {
        var r = record
        r.updatedAt = Date()
        try appendEvent(kind: "record", record: r, message: nil)
        sinceCheckpoint += 1
        if sinceCheckpoint >= checkpointInterval { try checkpoint() }
    }

    /// 스냅샷 없이 이벤트 로그만 저장 장치까지 동기화한다(삭제 의도 확정용, 매니페스트 전체를 다시 쓰지 않음).
    public func syncLog(full: Bool) throws {
        #if canImport(Darwin)
        if full && fcntl(logFD, F_FULLFSYNC) == 0 { return }
        #endif
        if fsync(logFD) != 0 { throw MediaError.destination("Failed to sync event log") }
    }

    public func note(_ kind: String, _ message: String) throws {
        try appendEvent(kind: kind, record: nil, message: message)
    }

    public func addApproval(_ approval: ApprovalRecord) throws {
        manifest.approvals.append(approval)
        try appendEvent(kind: "approval", record: nil, message: Format.jsonString(approval))
        try checkpoint(full: true)
    }

    /// 스냅샷을 임시 파일에 쓰고 동기화 후 원자적으로 교체한다.
    public func checkpoint(full: Bool = false) throws {
        manifest.updatedAt = Date()
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try enc.encode(manifest)
            try Posix.writeDurably(data, to: manifestURL, fullSync: full)
            if full {
                #if canImport(Darwin)
                if fcntl(logFD, F_FULLFSYNC) != 0 { _ = fsync(logFD) }
                #endif
            }
        } catch {
            throw MediaError.destination("Failed to save manifest: \(error)")
        }
        sinceCheckpoint = 0
    }
}

@inline(__always)
private func Glibc_or_Darwin_open(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 {
    open(path, flags, mode)
}
