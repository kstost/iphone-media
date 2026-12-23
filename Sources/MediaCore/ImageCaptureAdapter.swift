#if canImport(ImageCaptureCore)
import Foundation
import ImageCaptureCore
import CoreGraphics

// ImageCaptureCore 어댑터.
// - 모든 ICC 객체는 메인 액터에서만 다룬다. delegate 콜백은 onMain으로 메인 액터에 전달한다.
// - 상위 계층에는 값 타입(DeviceInfo, SourceFile, 세션 핸들 문자열)만 노출한다.
// - SDK 시그니처는 개발 Mac의 헤더로 확인해야 한다(README의 "SDK 확인" 참조).

nonisolated private func onMain(_ body: @escaping @MainActor () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated { body() }
    } else {
        DispatchQueue.main.async { MainActor.assumeIsolated { body() } }
    }
}

private func deviceInfo(for d: ICDevice) -> DeviceInfo {
    DeviceInfo(rawID: d.uuidString,
               name: d.name ?? "Unnamed device",
               productKind: d.productKind,
               transport: d.transportType,
               usbLocationID: Int(d.usbLocationID))
}

// MARK: - Provider

@MainActor
public final class ImageCaptureDeviceProvider: NSObject, DeviceProvider, ICDeviceBrowserDelegate {
    private let browser = ICDeviceBrowser()
    private var cameras: [String: ICCameraDevice] = [:]
    private var lastAddAt = Date.distantPast
    private var moreComing = true
    private var started = false
    private var sessions: [ImageCaptureSession] = []

    public override init() {
        super.init()
        browser.delegate = self
        // 카메라 종류 + 로컬(USB) 위치만 탐색
        let mask: ICDeviceTypeMask? = ICDeviceTypeMask(rawValue: ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue)
        browser.browsedDeviceTypeMask = mask ?? .camera
    }

    /// macOS의 ImageCaptureCore에는 권한 조회/요청 API가 없다(iOS 전용, IC_UNAVAILABLE(macos)).
    /// macOS에서는 세션을 열 때 시스템(TCC)이 권한을 처리하고, 거부되면 세션 열기·다운로드·삭제가 오류로 실패한다.
    public func requestAuthorization(control: Bool) async throws -> (contents: AuthorizationState, control: AuthorizationState) {
        (.systemManaged, .systemManaged)
    }

    /// 탐색 시작 후 장치 추가가 잠잠해질 때까지(또는 timeout까지) 기다린다.
    public func discover(timeout: TimeInterval) async throws -> [DeviceInfo] {
        if !started {
            started = true
            browser.start()
        }
        let deadline = Date().addingTimeInterval(timeout)
        let settle: TimeInterval = 2.0
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 250_000_000)
            if !cameras.isEmpty && !moreComing && Date().timeIntervalSince(lastAddAt) >= settle { break }
            // 장치가 없을 때도 최소 settle 이후 한 번은 기다림을 이어간다(연결 직후 대비).
        }
        return cameras.values.map(deviceInfo(for:)).sorted { $0.name < $1.name }
    }

    public func openSession(deviceKey: String, timeout: TimeInterval) async throws -> CameraSession {
        guard let camera = cameras.first(where: { deviceInfo(for: $0.value).deviceKey == deviceKey })?.value else {
            throw MediaError.device("Device not found: \(deviceKey)")
        }
        let info = deviceInfo(for: camera)
        let session = ImageCaptureSession(camera: camera, device: info)
        sessions.append(session)
        try await session.open(timeout: timeout)
        return session
    }

    public func shutdown() {
        if started { browser.stop() }
        started = false
    }

    // ICDeviceBrowserDelegate
    nonisolated public func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        onMain {
            self.moreComing = moreComing
            guard let camera = device as? ICCameraDevice else { return }
            let key = deviceInfo(for: camera).deviceKey
            logDetail("device added: \(camera.name ?? "?") [\(key)] transport \(camera.transportType ?? "?"), moreComing \(moreComing)")
            self.cameras[key] = camera
            self.lastAddAt = Date()
        }
    }

    nonisolated public func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        onMain {
            logDetail("device removed: \(device.name ?? "?")")
            self.cameras = self.cameras.filter { $0.value !== device }
            for s in self.sessions where s.camera === device { s.markDisconnected("Device removed") }
        }
    }

    nonisolated public func deviceBrowserDidEnumerateLocalDevices(_ browser: ICDeviceBrowser) {
        onMain { self.moreComing = false }
    }
}

// MARK: - Session

@MainActor
final class ImageCaptureSession: NSObject, CameraReading, CameraDeleting, ICCameraDeviceDelegate, DeferredCatalogCheck, CatalogSource {
    var allowEarlyCopy = false
    private var certification: CatalogScan.Result = .uncertified("not yet checked")
    var checkPending: Bool { if case .pending = certification { return true } else { return false } }
    /// Full scan started in the background when copying begins early (result applied in finishCheck).
    private var deferredScan: (task: Task<CatalogScan.Result, Never>, deadline: Date)?
    /// Device object IDs matched by path in a certified scan (ImageCaptureCore may report 0).
    private var resolvedIDs: [ObjectIdentifier: UInt32] = [:]

    func finishCheck(timeout: TimeInterval, progress: ((String) -> Void)?) async {
        guard case .pending(let version) = certification else { return }
        if let scan = deferredScan {
            deferredScan = nil
            let result = await scan.task.value
            apply(result, version: version, deadline: scan.deadline)
            return
        }
        await checkCatalog(mode: .deferred(version), deadline: Date().addingTimeInterval(timeout), progress: progress)
    }

    private var deferredScanDone = false
    var checkReady: Bool { !checkPending || deferredScan == nil || deferredScanDone }

    private func startDeferredScan(version: Int, deadline: Date, progress: ((String) -> Void)?) {
        deferredScanDone = false
        let task = Task { @MainActor [weak self] () -> CatalogScan.Result in
            guard let self else { return .uncertified("Session closed") }
            let result = await CatalogScan.check(self, mode: .deferred(version), deadline: deadline, progress: progress)
            self.deferredScanDone = true
            return result
        }
        deferredScan = (task, deadline)
    }

    func assignObjectIDs(_ ids: [String: UInt32]) {
        for (handle, id) in ids {
            if let f = files[handle] { resolvedIDs[ObjectIdentifier(f)] = id }
        }
    }

    /// Files listed by the iPhone but not delivered by ImageCaptureCore, keyed by session handle.
    private var deviceOnly: [String: SourceFile] = [:]

    func assignDeviceOnly(_ files: [CatalogReconciler.DeviceFile]) {
        deviceOnly = [:]
        for file in files {
            let item = CatalogScan.deviceOnlyFile(file, generation: generation)
            deviceOnly[item.handle] = item
        }
    }

    let camera: ICCameraDevice
    let device: DeviceInfo
    let generation = UUID().uuidString.prefix(8).lowercased() + ""
    private(set) var isConnected = true
    private var sessionOpen = false
    private var catalogComplete = false
    /// 스냅샷을 확정한 뒤부터의 추가/제거/이름변경만 '변경'으로 본다.
    private var snapshotTaken = false
    private(set) var catalogVersion = 0
    private var catalogWaiters: [(Result<Void, Error>) -> Void] = []
    private var files: [String: ICCameraFile] = [:]
    private var handleOf: [ObjectIdentifier: String] = [:]
    private var nextHandle = 0
    private(set) var changes = CatalogChanges()
    private var restricted = false
    private var initialAdds = 0
    private func allReceivedItemsCount() -> Int { receivedItemCount() }

    init(camera: ICCameraDevice, device: DeviceInfo) {
        self.camera = camera
        self.device = device
        super.init()
    }

    var isAccessRestricted: Bool { restricted || camera.isAccessRestrictedAppleDevice }

    var canDeleteFiles: Bool {
        camera.capabilities.contains(ICDeviceCapability.cameraDeviceCanDeleteOneFile.rawValue)
    }

    func markDisconnected(_ reason: String) {
        isConnected = false
        sessionOpen = false
        let waiters = catalogWaiters
        catalogWaiters.removeAll()
        for w in waiters { w(.failure(MediaError.device(reason))) }
    }

    func open(timeout: TimeInterval) async throws {
        camera.delegate = self
        try await awaitCallback(timeout: timeout, stage: "open session") { (done: @escaping (Result<Void, Error>) -> Void) in
            camera.requestOpenSession(options: nil) { error in
                onMain {
                    if let error {
                        let msg = error.localizedDescription
                        logDetail("session open failed: \(error) (restricted \(self.camera.isAccessRestrictedAppleDevice || self.restricted))")
                        let locked = self.camera.isAccessRestrictedAppleDevice || self.restricted
                            || msg.localizedCaseInsensitiveContains("unlock") || msg.contains("잠금")
                        done(.failure(locked ? MediaError.locked("Failed to open session: \(msg)")
                                             : MediaError.device("Failed to open session: \(msg)")))
                    }
                    else { self.sessionOpen = true; logDetail("session opened: \(self.device.name) [\(self.device.deviceKey)], generation \(self.generation)"); done(.success(())) }
                }
            }
        }
    }

    func close() async {
        deferredScan?.task.cancel()
        deferredScan = nil
        guard sessionOpen else { return }
        _ = try? await awaitCallback(timeout: 10, stage: "close session") { (done: @escaping (Result<Void, Error>) -> Void) in
            camera.requestCloseSession(options: nil) { _ in onMain { done(.success(())) } }
        }
        sessionOpen = false
    }

    // MARK: 카탈로그

    func loadCatalog(timeout: TimeInterval, certify: Bool, progress: ((String) -> Void)?) async throws -> [SourceFile] {
        let deadline = Date().addingTimeInterval(timeout)
        if !catalogComplete {
            var timer: Timer?
            if let progress {
                var lastPct = -1
                timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        let pct = Int(self.camera.contentCatalogPercentCompleted)
                        if pct / 10 != lastPct / 10 { progress("  Catalog \(pct)%") }
                        lastPct = pct
                    }
                }
            }
            defer { timer?.invalidate() }
            try await awaitCallback(timeout: timeout, stage: "wait for catalog completion") { (done: @escaping (Result<Void, Error>) -> Void) in
                if catalogComplete { done(.success(())) } else { catalogWaiters.append(done) }
            }
        }

        let mode: CatalogScan.Mode = certify ? (allowEarlyCopy ? .allowEarlyCopy : .verify) : .copyOnly
        await checkCatalog(mode: mode, deadline: deadline, progress: progress)
        if case .pending(let version) = certification {
            startDeferredScan(version: version, deadline: deadline, progress: progress)
            progress?("  Copying starts now; the full catalog check runs in the background and must pass before any deletion.")
        } else if certify {
            progress?("  Catalog: \(catalogCertificationNote)")
        }

        guard camera.mediaFiles != nil else {
            throw MediaError.catalog("mediaFiles is still nil after the completion event")
        }
        let snapshot = try currentCatalog()
        snapshotTaken = true
        return snapshot
    }

    private func checkCatalog(mode: CatalogScan.Mode, deadline: Date, progress: ((String) -> Void)?) async {
        certification = .uncertified("Verification in progress")
        let version = catalogVersion
        let result = await CatalogScan.check(self, mode: mode, deadline: deadline, progress: progress)
        apply(result, version: version, deadline: deadline)
    }

    // The scan itself requires the received catalog to stay unchanged from its snapshot to the
    // final device query; additions before that snapshot are expected.
    private func apply(_ result: CatalogScan.Result, version: Int, deadline: Date) {
        if case .certified = result {
            guard isConnected, !isAccessRestricted, !Task.isCancelled, Date() < deadline else {
                certification = .uncertified("Catalog verification interrupted or invalidated")
                return
            }
        }
        certification = result
    }

    var catalogCertified: Bool { if case .certified = certification { return true } else { return false } }
    var catalogCertificationNote: String {
        switch certification {
        case .pending: return "Detailed verification pending"
        case .certified(let n): return "Matched all \(n) files reported by the iPhone, file by file"
        case .uncertified(let r): return r
        }
    }

    /// PTP GetObjectInfo.
    func deviceObjectInfo(_ handle: UInt32) async throws -> PTPObjectInfo {
        let command = PTP.getObjectInfo(handle)
        return try await awaitCallback(timeout: 30, stage: "PTP GetObjectInfo") { (done: @escaping (Result<PTPObjectInfo, Error>) -> Void) in
            camera.requestSendPTPCommand(command, outData: nil) { data, response, error in
                let payload: Data? = data
                let resp: Data? = response
                onMain {
                    if let error { done(.failure(error)); return }
                    if let code = PTP.responseCode(resp), code != PTP.responseOK {
                        done(.failure(MediaError.catalog(String(format: "PTP response code 0x%04x", code)))); return
                    }
                    guard let payload else { done(.failure(MediaError.catalog("No PTP data"))); return }
                    do { done(.success(try PTP.parseObjectInfo(payload))) } catch { done(.failure(error)) }
                }
            }
        }
    }

    /// PTP GetObjectHandles(모든 저장소, 모든 형식, 전체 계층).
    func deviceObjectHandles() async throws -> Set<UInt32> {
        let command = PTP.getAllObjectHandles()
        return try await awaitCallback(timeout: 120, stage: "PTP GetObjectHandles") { (done: @escaping (Result<Set<UInt32>, Error>) -> Void) in
            camera.requestSendPTPCommand(command, outData: nil) { data, response, error in
                let payload: Data? = data
                let resp: Data? = response
                onMain {
                    if let error { done(.failure(error)); return }
                    if let code = PTP.responseCode(resp), code != PTP.responseOK {
                        done(.failure(MediaError.catalog(String(format: "PTP response code 0x%04x", code)))); return
                    }
                    guard let payload else { done(.failure(MediaError.catalog("No PTP data"))); return }
                    do { done(.success(try CatalogScan.checkedHandles(PTP.parseHandles(payload)))) } catch { done(.failure(error)) }
                }
            }
        }
    }

    // Keep duplicate and invalid IDs visible so the fast path rejects them.
    func receivedObjectHandles() -> [UInt32] {
        allReceivedItems().map { item in
            item.ptpObjectHandle != 0 ? item.ptpObjectHandle : (resolvedIDs[ObjectIdentifier(item)] ?? 0)
        }
    }

    /// ImageCaptureCore가 전달한 서로 다른 항목(폴더 포함) 수.
    func receivedItemCount() -> Int { allReceivedItems().count }

    private func allReceivedItems() -> [ICCameraItem] {
        var seen = Set<ObjectIdentifier>()
        var result: [ICCameraItem] = []
        func add(_ item: ICCameraItem) {
            guard seen.insert(ObjectIdentifier(item)).inserted else { return }
            result.append(item)
            if let folder = item as? ICCameraFolder { for c in folder.contents ?? [] { add(c) } }
            if let file = item as? ICCameraFile {
                for sc in file.sidecarFiles ?? [] { add(sc) }
                if let raw = file.pairedRawImage { add(raw) }
            }
        }
        for item in camera.contents ?? [] { add(item) }
        for item in camera.mediaFiles ?? [] { add(item) }
        return result
    }

    func sourceFingerprint(handle: String) -> String? {
        guard let f = try? file(handle), let fp = f.fingerprint, !fp.isEmpty else { return nil }
        return fp
    }

    func localFingerprint(of url: URL, handle: String) -> String? {
        // Apple이 카메라 파일과 같은 방식으로 로컬 파일의 fingerprint를 계산한다(이미지 캡처의 중복 판별 방식).
        // SDK마다 Swift 이름/선언 형태(클래스·인스턴스 메서드)가 달라, Objective-C 셀렉터로 찾아 호출한다.
        // 찾지 못하면 nil → 호출자는 USB 전체 재읽기로 확인한다.
        let selector = NSSelectorFromString("fingerprintForFileAtURL:")
        let target: NSObjectProtocol?
        if let f = try? file(handle), f.responds(to: selector) {
            target = f
        } else if let cls = (ICCameraFile.self as AnyObject) as? NSObjectProtocol, cls.responds(to: selector) {
            target = cls
        } else {
            target = nil
        }
        guard let target, let result = target.perform(selector, with: url as NSURL)?.takeUnretainedValue() as? String,
              !result.isEmpty else { return nil }
        return result
    }

    func currentCatalog() throws -> [SourceFile] {
        guard isConnected else { throw MediaError.device("Disconnected") }
        guard let items = camera.mediaFiles else { throw MediaError.catalog("Cannot read current mediaFiles") }
        return CatalogScan.merge(received: buildSnapshot(items), deviceOnly: Array(deviceOnly.values))
    }

    private func handle(for file: ICCameraFile) -> String {
        let oid = ObjectIdentifier(file)
        if let h = handleOf[oid] { return h }
        nextHandle += 1
        let h = "\(generation)#\(nextHandle)"
        handleOf[oid] = h
        files[h] = file
        return h
    }

    private func buildSnapshot(_ items: [ICCameraItem]) -> [SourceFile] {
        var primary: [ICCameraFile] = items.compactMap { $0 as? ICCameraFile }
        var seen = Set(primary.map { ObjectIdentifier($0) })
        var extra: [ICCameraFile] = []
        // sidecarFiles / pairedRawImage로만 노출되는 항목을 중복 없이 포함
        var queue = primary
        while let f = queue.popLast() {
            var related: [ICCameraFile] = (f.sidecarFiles ?? []).compactMap { $0 as? ICCameraFile }
            if let raw = f.pairedRawImage { related.append(raw) }
            for r in related where !seen.contains(ObjectIdentifier(r)) {
                seen.insert(ObjectIdentifier(r))
                extra.append(r)
                queue.append(r)
            }
        }
        let extraSet = Set(extra.map { ObjectIdentifier($0) })
        primary += extra
        // mediaFiles holds only photos and videos. A companion file that is not linked to one
        // (e.g. an edit .AAE) can appear only in the folder tree. Compare by path as well, in
        // case the tree uses different objects for the same files.
        func path(_ f: ICCameraFile) -> String {
            CatalogReconciler.norm((folderPath(of: f) + [f.name ?? ""]).joined(separator: "/"))
        }
        let unlinked = allReceivedItems().compactMap { $0 as? ICCameraFile }.filter { !seen.contains(ObjectIdentifier($0)) }
        if !unlinked.isEmpty {
            var paths = Set(primary.map(path))
            for f in unlinked where paths.insert(path(f)).inserted { primary.append(f) }
        }
        return primary.map { f in
            let h = handle(for: f)
            return SourceFile(
                handle: h,
                name: f.name ?? "",
                folderPath: folderPath(of: f),
                size: f.fileSize > 0 ? Int64(f.fileSize) : nil,
                creationDate: f.exifCreationDate ?? f.fileCreationDate ?? f.creationDate,
                modificationDate: f.fileModificationDate ?? f.modificationDate,
                uti: f.uti,
                ptpObjectHandle: f.ptpObjectHandle != 0 ? f.ptpObjectHandle : resolvedIDs[ObjectIdentifier(f)],
                fingerprint: f.fingerprint,
                groupUUID: f.groupUUID,
                relatedUUID: f.relatedUUID,
                pairedRawHandle: f.pairedRawImage.map { handle(for: $0) },
                sidecarHandles: (f.sidecarFiles ?? []).compactMap { $0 as? ICCameraFile }.map { handle(for: $0) },
                isSidecarOnly: extraSet.contains(ObjectIdentifier(f)))
        }
    }

    private func folderPath(of item: ICCameraItem) -> [String] {
        var parts: [String] = []
        var folder = item.parentFolder
        while let f = folder {
            if let n = f.name, !n.isEmpty { parts.insert(n, at: 0) }
            folder = f.parentFolder
        }
        return parts
    }

    private func file(_ handle: String) throws -> ICCameraFile {
        guard handle.hasPrefix(generation + "#") else {
            throw MediaError.catalog("Handle belongs to a different session (cannot be reused after reconnect): \(handle)")
        }
        guard let f = files[handle] else { throw MediaError.catalog("Unknown handle: \(handle)") }
        return f
    }

    // MARK: 다운로드

    func download(handle: String, to directory: URL, noProgressTimeout: TimeInterval) async throws -> String {
        if let item = deviceOnly[handle] {
            return try await downloadDirectly(item, to: directory, timeout: noProgressTimeout)
        }
        let f = try file(handle)
        guard isConnected else { throw MediaError.device("Disconnected") }
        let options: [ICDownloadOption: Any] = [
            .downloadsDirectoryURL: directory,
            .overwrite: false,
            .deleteAfterSuccessfulDownload: false,  // 자동 삭제는 절대 사용하지 않는다
            .sidecarFiles: false                    // ICDownloadSidecarFiles: 관련 파일은 개별 레코드로 다운로드
        ]
        var progress: Progress?
        var watchdog: Timer?
        defer { watchdog?.invalidate() }
        return try await awaitCallback(timeout: nil, stage: "download") { (done: @escaping (Result<String, Error>) -> Void) in
            progress = f.requestDownload(options: options) { name, error in
                onMain {
                    if let error { done(.failure(error)); return }
                    guard let name, !name.isEmpty else {
                        done(.failure(MediaError.transfer("Download returned no filename"))); return
                    }
                    // 일부 SDK는 경로를 반환할 수 있으므로 디렉터리 안 경로만 허용
                    let last = (name as NSString).lastPathComponent
                    if name.contains("/") {
                        let full = URL(fileURLWithPath: name).standardizedFileURL
                        guard full.deletingLastPathComponent().path == directory.standardizedFileURL.path else {
                            done(.failure(MediaError.transfer("Result outside expected directory: \(name)"))); return
                        }
                    }
                    done(.success(last))
                }
            }
            // 무진행 타임아웃: Progress와 staging 디렉터리 크기 둘 다 관찰
            var lastMark: Int64 = -1
            var lastChange = Date()
            watchdog = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
                MainActor.assumeIsolated {
                    let mark = max(progress?.completedUnitCount ?? 0, Self.directoryBytes(directory))
                    if mark != lastMark { lastMark = mark; lastChange = Date(); return }
                    if !self.isConnected {
                        progress?.cancel()
                        done(.failure(MediaError.device("Disconnected during download")))
                    } else if Date().timeIntervalSince(lastChange) > noProgressTimeout {
                        progress?.cancel()
                        done(.failure(MediaError.timeout("Download made no progress for \(Int(noProgressTimeout))s")))
                    }
                }
            }
        }
    }

    /// Copies a file ImageCaptureCore does not deliver, with a read-only PTP GetObject.
    private func downloadDirectly(_ item: SourceFile, to directory: URL, timeout: TimeInterval) async throws -> String {
        guard isConnected else { throw MediaError.device("Disconnected") }
        guard let id = item.ptpObjectHandle, let size = item.size else {
            throw MediaError.catalog("Missing PTP object ID or size: \(item.name)")
        }
        try Posix.validateComponent(item.name)
        // Object IDs can be reused: confirm this ID still names the same file.
        let info = try await deviceObjectInfo(id)
        guard CatalogReconciler.norm(info.filename) == CatalogReconciler.norm(item.name), info.knownSize == size else {
            throw MediaError.catalog("PTP object \(id) is no longer \(item.name)")
        }
        let (response, data) = try await sendPTP(code: PTP.opGetObject, params: [id], timeout: timeout)
        if let response, response != PTP.responseOK {
            throw MediaError.transfer("PTP GetObject \(item.name): \(PTP.hex(response)) \(PTP.responseNames[response] ?? "")")
        }
        let payload = try PTP.objectPayload(data, expected: size)
        try payload.write(to: directory.appendingPathComponent(item.name), options: .withoutOverwriting)
        return item.name
    }

    nonisolated static func directoryBytes(_ dir: URL) -> Int64 {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.reduce(Int64(0)) { sum, n in
            let attrs = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(n).path)
            return sum + ((attrs?[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }

    // MARK: 범위 읽기 (V3)

    func readData(handle: String, offset: Int64, length: Int) async throws -> Data {
        let f = try file(handle)
        guard isConnected else { throw MediaError.device("Disconnected") }
        return try await awaitCallback(timeout: 60, stage: "remote range read") { (done: @escaping (Result<Data, Error>) -> Void) in
            f.requestReadData(atOffset: off_t(offset), length: off_t(length)) { data, error in
                onMain {
                    if let error { done(.failure(error)) }
                    else if let data { done(.success(data)) }
                    else { done(.failure(MediaError.transfer("Range read returned no data"))) }
                }
            }
        }
    }

    // MARK: 삭제

    func deleteFiles(handles: [String], timeout: TimeInterval) async throws -> DeleteOutcome {
        let items: [ICCameraItem] = try handles.map { try file($0) }
        guard isConnected else { throw MediaError.device("Disconnected") }
        var failedByCallback: [String: String] = [:]
        var unmappedFailure = false
        return try await awaitCallback(timeout: timeout, stage: "delete request") { (done: @escaping (Result<DeleteOutcome, Error>) -> Void) in
            let request = camera.requestDeleteFiles(items, deleteFailed: { errors in
                onMain {
                    for (code, item) in errors {
                        if let f = item as? ICCameraFile, let h = self.handleOf[ObjectIdentifier(f)] {
                            failedByCallback[h] = "ICDeleteError \(code)"
                        } else {
                            unmappedFailure = true
                        }
                    }
                }
            }, completion: { results, error in
                onMain {
                    var outcome = DeleteOutcome()
                    outcome.callError = error.map { "\(($0 as NSError).domain) \(($0 as NSError).code): \($0.localizedDescription)" }
                    if unmappedFailure { outcome.callError = "Device reported an unidentified deletion failure" }
                    for (key, list) in results {
                        for item in list {
                            guard let f = item as? ICCameraFile, let h = self.handleOf[ObjectIdentifier(f)] else {
                                outcome.callError = "Unrecognized item in deletion response"
                                continue
                            }
                            switch key {
                            case .successful: outcome.succeeded.insert(h)
                            case .failed, .canceled: outcome.failed[h] = key.rawValue
                            default: outcome.callError = "Unrecognized deletion result: \(key.rawValue)"
                            }
                        }
                    }
                    for (h, reason) in failedByCallback { outcome.failed[h] = reason }
                    logDetail("ICC delete completion: results \(results.map { "\($0.key.rawValue): \($0.value.count)" }), error \(error.map { "\($0)" } ?? "none")")
                    done(.success(outcome))
                }
            })
            if request == nil { done(.failure(MediaError.deletion("Device declined the deletion request"))) }
        }
    }

    // MARK: ICDeviceDelegate

    nonisolated func didRemove(_ device: ICDevice) {
        onMain { logDetail("session device removed (disconnected)"); self.markDisconnected("Device removed") }
    }

    nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {}

    nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        onMain { logDetail("session closed\(error.map { ": \($0)" } ?? "")"); self.sessionOpen = false }
    }

    nonisolated func device(_ device: ICDevice, didEncounterError error: Error?) {
        onMain { logDetail("device error: \(error.map { "\($0)" } ?? "unknown")") }
    }

    // MARK: ICCameraDeviceDelegate

    nonisolated func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        onMain {
            logDetail("catalog completion event: \(self.allReceivedItemsCount()) items received so far")
            self.catalogComplete = true
            let waiters = self.catalogWaiters
            self.catalogWaiters.removeAll()
            for w in waiters { w(.success(())) }
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        onMain {
            // 스냅샷 확정 이전의 추가는 초기 열거로 보고, 이후의 추가만 변경으로 센다.
            self.catalogVersion += 1
            if self.snapshotTaken {
                self.changes.addedCount += items.count
                logDetail("items added after snapshot: \(items.map { $0.name ?? "?" })")
            } else {
                self.initialAdds += items.count
                if self.initialAdds / 1000 != (self.initialAdds - items.count) / 1000 {
                    logDetail("catalog items received: \(self.initialAdds)")
                }
            }
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        onMain {
            self.catalogVersion += 1
            logDetail("items removed\(self.snapshotTaken ? "" : " (before snapshot)"): \(items.map { $0.name ?? "?" })")
            guard self.snapshotTaken else { return }
            for item in items {
                if let f = item as? ICCameraFile, let h = self.handleOf[ObjectIdentifier(f)] {
                    self.changes.removedHandles.insert(h)
                } else {
                    self.changes.unknownRemovedCount += 1
                }
            }
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {
        onMain {
            self.catalogVersion += 1
            logDetail("items renamed: \(items.map { $0.name ?? "?" })")
            if self.snapshotTaken { self.changes.renamedCount += items.count }
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}

    nonisolated func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}

    nonisolated func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        onMain { logDetail("access restriction removed (unlocked)"); self.restricted = false }
    }

    nonisolated func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        onMain { logDetail("access restriction enabled (locked)"); self.restricted = true }
    }
}
// MARK: - Raw PTP diagnostics (read-only)

extension ImageCaptureSession: PTPProbing {
    func waitForCatalogEvent(timeout: TimeInterval) async throws {
        if catalogComplete { return }
        try await awaitCallback(timeout: timeout, stage: "wait for catalog completion") { (done: @escaping (Result<Void, Error>) -> Void) in
            if catalogComplete { done(.success(())) } else { catalogWaiters.append(done) }
        }
    }

    func sendPTP(code: UInt16, params: [UInt32], timeout: TimeInterval) async throws -> (response: UInt16?, data: Data) {
        let command = PTP.command(code: code, params: params)
        return try await awaitCallback(timeout: timeout, stage: String(format: "PTP 0x%04X", code)) { (done: @escaping (Result<(response: UInt16?, data: Data), Error>) -> Void) in
            camera.requestSendPTPCommand(command, outData: nil) { data, response, error in
                let payload: Data? = data
                let resp: Data? = response
                onMain {
                    if let error { done(.failure(error)); return }
                    done(.success((response: PTP.responseCode(resp), data: payload ?? Data())))
                }
            }
        }
    }
}
#endif
