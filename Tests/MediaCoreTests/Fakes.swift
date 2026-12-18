import Foundation
@testable import MediaCore

@MainActor
final class FakeSession: CameraReading, CameraDeleting, DeferredCatalogCheck {
    var device: DeviceInfo
    let generation: String
    var isConnected = true
    var isAccessRestricted = false
    var changes = CatalogChanges()
    var canDeleteFiles = true
    var catalogVersion = 0
    var catalogCertified = true
    var catalogCertificationNote = "test"
    /// iPhone fingerprint 모의(기본 off: 기존 테스트는 전체 재읽기 경로를 검증).
    var fingerprintEnabled = false
    var fingerprintOverride: [String: String] = [:]
    var readDataCalls = 0
    /// 다운로드/삭제 순서 기록("dl:handle", "del:handle")
    var events: [String] = []

    var files: [SourceFile]
    /// 장치 내부 원본 바이트.
    var contents: [String: Data]
    var rangeReadSupported = true
    var renameOnDownload: [String: String] = [:]
    /// 다운로드 시 내용을 바꿔 쓰는 핸들(전송 손상 모의).
    var corruptDownloads: Set<String> = []
    var downloadCount = 0
    var deleteCalls: [[String]] = []
    var deleteBehavior: (([String]) -> DeleteOutcome)?
    /// 삭제 성공 시 제거 이벤트 발생.
    var emitRemovalEvents = true

    init(device: DeviceInfo, files: [SourceFile], contents: [String: Data]) {
        self.device = device
        self.generation = "g" + UUID().uuidString.prefix(6)
        self.files = files.enumerated().map { index, file in
            var copy = file
            if copy.ptpObjectHandle == nil { copy.ptpObjectHandle = UInt32(index + 1) }
            return copy
        }
        self.contents = contents
    }

    var allowEarlyCopy = false
    var deferredResult: Bool?
    var checkPending = false
    /// Background scan finishes once this many downloads have happened (0 = already done).
    var checkReadyAfterDownloads = 0
    var checkReady: Bool { !checkPending || downloadCount >= checkReadyAfterDownloads }
    func finishCheck(timeout: TimeInterval, progress: ((String) -> Void)?) async {
        guard checkPending else { return }
        checkPending = false
        events.append("verify")
        catalogCertified = deferredResult == true
    }

    var certifyRequested: Bool?
    func loadCatalog(timeout: TimeInterval, certify: Bool, progress: ((String) -> Void)?) async throws -> [SourceFile] {
        certifyRequested = certify
        if certify && allowEarlyCopy && deferredResult != nil {
            checkPending = true
            catalogCertified = false
        }
        progress?("  Catalog 100%")
        return files
    }

    var afterDownloads = -1
    var onAfterDownloads: (() -> Void)?

    func download(handle: String, to directory: URL, noProgressTimeout: TimeInterval) async throws -> String {
        downloadCount += 1
        events.append("dl:\(handle)")
        defer {
            if downloadCount == afterDownloads, let hook = onAfterDownloads { onAfterDownloads = nil; hook() }
        }
        guard isConnected else { throw MediaError.device("disconnected") }
        guard let f = files.first(where: { $0.handle == handle }), var data = contents[handle] else {
            throw MediaError.catalog("unknown handle")
        }
        if corruptDownloads.contains(handle) && !data.isEmpty { data[0] ^= 0xff }
        let name = renameOnDownload[handle] ?? f.name
        try data.write(to: directory.appendingPathComponent(name))
        return name
    }

    var onFirstReadData: (() -> Void)?

    func readData(handle: String, offset: Int64, length: Int) async throws -> Data {
        readDataCalls += 1
        if let hook = onFirstReadData { onFirstReadData = nil; hook() }
        guard rangeReadSupported else { throw MediaError.transfer("range read unsupported") }
        guard let data = contents[handle] else { throw MediaError.catalog("unknown") }
        let start = Int(offset)
        let end = min(data.count, start + length)
        return data.subdata(in: start..<end)
    }

    func deleteFiles(handles: [String], timeout: TimeInterval) async throws -> DeleteOutcome {
        deleteCalls.append(handles)
        events += handles.map { "del:\($0)" }
        let outcome = deleteBehavior?(handles) ?? DeleteOutcome(succeeded: Set(handles))
        if emitRemovalEvents { changes.removedHandles.formUnion(outcome.succeeded) }
        if !outcome.succeeded.isEmpty {
            files.removeAll { outcome.succeeded.contains($0.handle) }
            catalogVersion += 1
        }
        return outcome
    }

    var inventoryReads = 0
    var inventoryHook: ((Int, Set<UInt32>) throws -> Set<UInt32>)?
    func deviceObjectHandles() async throws -> Set<UInt32> {
        inventoryReads += 1
        let ids = Set(files.compactMap(\.ptpObjectHandle))
        return try inventoryHook?(inventoryReads, ids) ?? ids
    }

    var catalogReads = 0
    func currentCatalog() throws -> [SourceFile] {
        catalogReads += 1
        return files
    }

    func sourceFingerprint(handle: String) -> String? {
        guard fingerprintEnabled else { return nil }
        if let o = fingerprintOverride[handle] { return o }
        return contents[handle].map { "fp-" + SHA256Hasher.hex(of: $0) }
    }

    func localFingerprint(of url: URL, handle: String) -> String? {
        guard fingerprintEnabled, let d = try? Data(contentsOf: url) else { return nil }
        return "fp-" + SHA256Hasher.hex(of: d)
    }

    /// 확정 이후 항목 추가(장치 이벤트 모의)
    func addLate(_ f: SourceFile, data: Data) {
        var item = f
        if item.ptpObjectHandle == nil { item.ptpObjectHandle = (files.compactMap(\.ptpObjectHandle).max() ?? 0) + 1 }
        files.append(item)
        contents[f.handle] = data
        changes.addedCount += 1
        catalogVersion += 1
    }

    func close() async {}

    var totalDeleteRequests: Int { deleteCalls.count }
}

@MainActor
final class FakeProvider: DeviceProvider {
    var session: FakeSession
    var contentsAuth: AuthorizationState = .authorized
    var controlAuth: AuthorizationState = .authorized
    /// 이 횟수만큼 세션 열기가 잠김 오류로 실패한다.
    var lockedOpenAttempts = 0
    var openAttempts = 0

    init(session: FakeSession) { self.session = session }

    func requestAuthorization(control: Bool) async throws -> (contents: AuthorizationState, control: AuthorizationState) {
        (contentsAuth, controlAuth)
    }
    func discover(timeout: TimeInterval) async throws -> [DeviceInfo] { [session.device] }
    func openSession(deviceKey: String, timeout: TimeInterval) async throws -> CameraSession {
        guard deviceKey == session.device.deviceKey else { throw MediaError.device("no") }
        openAttempts += 1
        if openAttempts <= lockedOpenAttempts { throw MediaError.locked("Please unlock") }
        return session
    }
    func shutdown() {}
}

@MainActor
final class ScriptedConfirmer: Confirmer {
    var isInteractive = true
    var answer: String?
    /// nil이면 프롬프트에서 기대 문구를 그대로 입력한다.
    var autoApprove = true
    var prompts: [String] = []
    /// 승인 입력 시점에 실행할 동작(승인 이후 상태 변화 모의).
    var onAsk: (() -> Void)?

    func ask(_ prompt: String) async -> String? {
        prompts.append(prompt)
        onAsk?()
        if autoApprove, let r = prompt.range(of: "Type "), let e = prompt.range(of: " to continue") {
            return String(prompt[r.upperBound..<e.lowerBound])
        }
        return answer
    }
}

final class CapturedOutput: Output {
    var results: [String] = []
    var infos: [String] = []
    func result(_ text: String) { results.append(text) }
    func info(_ text: String) { infos.append(text) }
    var all: String { (results + infos).joined(separator: "\n") }
}

/// 테스트 시나리오: Live Photo(HEIC+MOV, groupUUID 공유), 단일 사진, 편집 AAE가 딸린 사진.
@MainActor
struct Scenario {
    let device = DeviceInfo(rawID: "00008110-TEST-DEVICE", name: "Test iPhone", productKind: "iPhone", transport: "USB")
    let root: URL
    let session: FakeSession
    let provider: FakeProvider
    let confirmer = ScriptedConfirmer()
    let output = CapturedOutput()
    let cancel = CancellationFlag()
    let app: MediaApp

    init(files customFiles: [SourceFile]? = nil, contents customContents: [String: Data]? = nil) {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("im-test-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let gen = "s1"
        let d1 = Date(timeIntervalSince1970: 1_780_000_000)
        let d2 = Date(timeIntervalSince1970: 1_780_100_000)
        let d3 = Date(timeIntervalSince1970: 1_780_200_000)
        var contents: [String: Data] = [:]
        func blob(_ h: String, _ n: Int) -> Int64 {
            var d = Data(count: n)
            for i in 0..<n { d[i] = UInt8(truncatingIfNeeded: (i &* 31) ^ h.hashValue) }
            contents[h] = d
            return Int64(n)
        }
        let files = customFiles ?? [
            SourceFile(handle: "\(gen)#1", name: "IMG_0001.HEIC", folderPath: ["DCIM", "100APPLE"], size: blob("\(gen)#1", 5000),
                       creationDate: d1, groupUUID: "LIVE-1"),
            SourceFile(handle: "\(gen)#2", name: "IMG_0001.MOV", folderPath: ["DCIM", "100APPLE"], size: blob("\(gen)#2", 9000),
                       creationDate: d1, groupUUID: "LIVE-1"),
            SourceFile(handle: "\(gen)#3", name: "IMG_0002.JPG", folderPath: ["DCIM", "100APPLE"], size: blob("\(gen)#3", 3000),
                       creationDate: d2),
            SourceFile(handle: "\(gen)#4", name: "IMG_0003.HEIC", folderPath: ["DCIM", "100APPLE"], size: blob("\(gen)#4", 4000),
                       creationDate: d3, sidecarHandles: ["\(gen)#5"]),
            SourceFile(handle: "\(gen)#5", name: "IMG_O0003.AAE", folderPath: ["DCIM", "100APPLE"], size: blob("\(gen)#5", 700),
                       creationDate: d3, isSidecarOnly: true),
        ]
        session = FakeSession(device: device, files: files, contents: customContents ?? contents)
        provider = FakeProvider(session: session)
        app = MediaApp(provider: provider, confirmer: confirmer, output: output, cancel: cancel)
        app.timeZone = TimeZone(identifier: "UTC")!
        app.postDeleteSettle = 0
        app.unlockRetryInterval = 0.01
    }

    func options(_ cmd: String, dryRun: Bool = false, run: String? = nil) -> CommandOptions {
        var o = CommandOptions(command: cmd)
        o.device = device.deviceKey
        o.dest = root.path
        o.dryRun = dryRun
        o.runID = run
        return o
    }

    var runIDs: [String] { ManifestStore.listRuns(root: root) }

    func store(_ run: String) throws -> ManifestStore { try ManifestStore.open(root: root, runID: run) }
}
