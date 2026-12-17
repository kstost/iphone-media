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
            self.cameras[key] = camera
            self.lastAddAt = Date()
        }
    }

    nonisolated public func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        onMain {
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
final class ImageCaptureSession: NSObject, CameraReading, CameraDeleting, ICCameraDeviceDelegate, DeferredCatalogCheck {
    var allowEarlyCopy = false
    private var pendingVersion: Int?
    var checkPending: Bool { pendingVersion != nil }

    func finishCheck(timeout: TimeInterval, progress: ((String) -> Void)?) async {
        guard let version = pendingVersion else { return }
        pendingVersion = nil
        guard version == catalogVersion, isConnected, !isAccessRestricted else {
            certification = .uncertified("Device or catalog changed during copy")
            return
        }
        let result = await certifyCatalog(deadline: Date().addingTimeInterval(timeout),
                                          certify: true, progress: progress)
        guard version == catalogVersion, isConnected, !isAccessRestricted else {
            certification = .uncertified("Device or catalog changed during verification")
            return
        }
        certification = result
    }
    let camera: ICCameraDevice
    let device: DeviceInfo
    let generation = UUID().uuidString.prefix(8).lowercased() + ""
    private(set) var isConnected = true
    private var sessionOpen = false
    private var catalogComplete = false
    /// 스냅샷을 확정한 뒤부터의 추가/제거/이름변경만 '변경'으로 본다.
    private var snapshotTaken = false
    private var lastCatalogActivity = Date()  // 진단용
    /// 완료 이벤트 이후에도 항목이 계속 들어오는 기기가 있어, 이 시간 동안 추가가 없고 개수가 같아야 확정한다.
    private(set) var catalogVersion = 0
    private var catalogWaiters: [(Result<Void, Error>) -> Void] = []
    private var files: [String: ICCameraFile] = [:]
    private var handleOf: [ObjectIdentifier: String] = [:]
    private var snapshot: [SourceFile] = []
    private var nextHandle = 0
    private(set) var changes = CatalogChanges()
    private var restricted = false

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
                        let locked = self.camera.isAccessRestrictedAppleDevice || self.restricted
                            || msg.localizedCaseInsensitiveContains("unlock") || msg.contains("잠금")
                        done(.failure(locked ? MediaError.locked("Failed to open session: \(msg)")
                                             : MediaError.device("Failed to open session: \(msg)")))
                    }
                    else { self.sessionOpen = true; done(.success(())) }
                }
            }
        }
    }

    func close() async {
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

        // 완료 이벤트 이후에도 항목이 계속 추가될 수 있다. 시간 기준은 쓰지 않는다.
        // iPhone이 PTP로 보고한 객체 수만큼 모두 받았고 재조회 결과가 같을 때만 '완전'으로 인정한다.
        // Matching handles permit planning and copying only. Never certify from counts or IDs.
        pendingVersion = nil
        certification = .uncertified("Detailed verification pending")
        if certify && allowEarlyCopy, let handles = try? await deviceObjectHandles(),
           CatalogScan.canPlan(handles, received: allReceivedItems().map(\.ptpObjectHandle)) {
            pendingVersion = catalogVersion
            progress?("  Catalog handles matched. Copying first; full verification required before deletion.")
        } else {
            certification = await certifyCatalog(deadline: deadline, certify: certify, progress: progress)
            if certify { progress?("  Catalog: \(catalogCertificationNote)") }
        }

        guard let items = camera.mediaFiles else {
            throw MediaError.catalog("mediaFiles is still nil after the completion event")
        }
        snapshot = buildSnapshot(items)
        snapshotTaken = true
        return snapshot
    }

    enum Certification {
        case certified(Int)
        case uncertified(String)
    }
    private(set) var certification: Certification = .uncertified("not yet checked")

    var catalogCertified: Bool { if case .certified = certification { return true } else { return false } }
    var catalogCertificationNote: String {
        switch certification {
        case .certified(let n): return "Matched all \(n) files reported by the iPhone, file by file"
        case .uncertified(let r): return r
        }
    }

    /// 삭제가 가능한 명령(certify=true): iPhone이 PTP로 보고한 모든 파일(폴더 경로·파일명·크기)이
    /// ImageCaptureCore 수신 목록에 똑같이 있는지 파일 단위로 대조하고, 객체 목록 재조회 결과가 같으면 '완전'.
    /// 시간·개수 추정을 쓰지 않으며, 대조가 성립하지 않으면 '미확인'(삭제 금지)으로 끝낸다.
    /// 삭제하지 않는 명령(certify=false): 수신 수가 보고 수에 이를 때까지만 기다린다(복사 범위용).
    private func certifyCatalog(deadline: Date, certify: Bool, progress: ((String) -> Void)?) async -> Certification {
        while true {
            guard !Task.isCancelled, Date() < deadline else { return .uncertified("Catalog deadline reached or cancelled") }
            let version = catalogVersion
            let device: Set<UInt32>
            do { device = try await deviceObjectHandles() } catch {
                return .uncertified("Failed to query iPhone object list: \(error)")
            }
            if !certify {
                var lastReport = Date.distantPast
                while receivedItemCount() < device.count && Date() < deadline && isConnected {
                    if Date().timeIntervalSince(lastReport) >= 5 {
                        progress?("  Receiving catalog: \(receivedItemCount()) of \(device.count) reported by the iPhone received")
                        lastReport = Date()
                    }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                return .uncertified("File-level reconciliation skipped (command does not delete)")
            }

            var lastReport = Date.distantPast
            let infos: [UInt32: PTPObjectInfo]
            do {
                infos = try await CatalogScan.read(device, deadline: deadline) { h, count in
                    guard self.isConnected, !self.isAccessRestricted else {
                        throw MediaError.catalog("Disconnected or locked")
                    }
                    if Date().timeIntervalSince(lastReport) >= 5 {
                        progress?("  Querying iPhone file info: \(count)/\(device.count)")
                        lastReport = Date()
                    }
                    return try await self.deviceObjectInfo(h)
                }
            } catch { return .uncertified(String(describing: error)) }
            let (files, unresolved) = CatalogReconciler.deviceFiles(infos)
            guard Set(files.map(\.path)).count == files.count else {
                return .uncertified("Ambiguous duplicate PTP file paths")
            }
            if !unresolved.isEmpty {
                return .uncertified("\(unresolved.count) objects with unresolvable parent folder (e.g. \(unresolved.prefix(3).joined(separator: ", ")))")
            }

            // iPhone이 보고한 모든 파일이 경로·크기까지 똑같이 도착할 때까지 기다린다.
            lastReport = Date.distantPast
            while true {
                guard isConnected else { return .uncertified("Disconnected") }
                let r = CatalogReconciler.reconcile(device: files, received: receivedFiles())
                if !r.sizeMismatch.isEmpty {
                    return .uncertified("\(r.sizeMismatch.count) files with size mismatch (e.g. \(r.sizeMismatch.prefix(3).joined(separator: ", ")))")
                }
                if r.missing.isEmpty { break }
                if Date() >= deadline {
                    return .uncertified("\(r.missing.count) files on the iPhone not in the received catalog (e.g. \(r.missing.prefix(3).joined(separator: ", ")))")
                }
                if Date().timeIntervalSince(lastReport) >= 5 {
                    progress?("  Reconciling files: \(files.count - r.missing.count) of \(files.count) iPhone files confirmed received")
                    lastReport = Date()
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard !Task.isCancelled, Date() < deadline else { return .uncertified("Catalog deadline reached or cancelled") }
            do {
                let latest = try await deviceObjectHandles()
                guard !Task.isCancelled, isConnected, !isAccessRestricted, Date() < deadline else {
                    return .uncertified("Catalog verification interrupted or timed out")
                }
                if latest == device && version == catalogVersion { return .certified(files.count) }
                progress?("  Catalog changed; restarting detailed verification")
            } catch { return .uncertified("Catalog re-query failed: \(error)") }
        }
    }

    /// PTP GetObjectInfo.
    private func deviceObjectInfo(_ handle: UInt32) async throws -> PTPObjectInfo {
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

    /// ImageCaptureCore가 전달한 파일들의 경로("폴더/…/파일명") → 크기.
    private func receivedFiles() -> [String: Int64?] {
        var map: [String: Int64?] = [:]
        for item in allReceivedItems() {
            guard let f = item as? ICCameraFile, let name = f.name else { continue }
            let path = CatalogReconciler.norm((folderPath(of: f) + [name]).joined(separator: "/"))
            map[path] = f.fileSize > 0 ? Int64(f.fileSize) : nil
        }
        return map
    }

    /// PTP GetObjectHandles(모든 저장소, 모든 형식, 전체 계층).
    private func deviceObjectHandles() async throws -> Set<UInt32> {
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
                    do { done(.success(Set(try PTP.parseHandles(payload)))) } catch { done(.failure(error)) }
                }
            }
        }
    }

    /// ImageCaptureCore가 전달한 모든 항목(폴더·파일·사이드카)의 PTP 핸들(0 제외).
    private func receivedHandles() -> Set<UInt32> {
        Set(allReceivedItems().map(\.ptpObjectHandle).filter { $0 != 0 })
    }

    /// ImageCaptureCore가 전달한 서로 다른 항목(폴더 포함) 수.
    private func receivedItemCount() -> Int { allReceivedItems().count }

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
        return buildSnapshot(items)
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
                ptpObjectHandle: f.ptpObjectHandle == 0 ? nil : f.ptpObjectHandle,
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
        return try await awaitCallback(timeout: timeout, stage: "delete request") { (done: @escaping (Result<DeleteOutcome, Error>) -> Void) in
            _ = camera.requestDeleteFiles(items, deleteFailed: { errors in
                onMain {
                    for (code, item) in errors {
                        if let f = item as? ICCameraFile, let h = self.handleOf[ObjectIdentifier(f)] {
                            failedByCallback[h] = "ICDeleteError \(code)"
                        }
                    }
                }
            }, completion: { results, error in
                onMain {
                    var outcome = DeleteOutcome()
                    outcome.callError = error.map { "\(($0 as NSError).domain) \(($0 as NSError).code): \($0.localizedDescription)" }
                    for (key, list) in results {
                        // ICDeleteResult 상수 이름이 SDK별로 다르게 import될 수 있어 원시 문자열로 분류한다.
                        let raw = String(describing: key.rawValue)
                        let isSuccess = raw.localizedCaseInsensitiveContains("Success")
                        for item in list {
                            guard let f = item as? ICCameraFile, let h = self.handleOf[ObjectIdentifier(f)] else { continue }
                            if isSuccess { outcome.succeeded.insert(h) } else { outcome.failed[h] = raw }
                        }
                    }
                    for (h, reason) in failedByCallback { outcome.failed[h] = reason }
                    done(.success(outcome))
                }
            })
        }
    }

    // MARK: ICDeviceDelegate

    nonisolated func didRemove(_ device: ICDevice) {
        onMain { self.markDisconnected("Device removed") }
    }

    nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {}

    nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        onMain { self.sessionOpen = false }
    }

    nonisolated func device(_ device: ICDevice, didEncounterError error: Error?) {}

    // MARK: ICCameraDeviceDelegate

    nonisolated func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        onMain {
            self.catalogComplete = true
            let waiters = self.catalogWaiters
            self.catalogWaiters.removeAll()
            for w in waiters { w(.success(())) }
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        onMain {
            // 스냅샷 확정 이전의 추가는 초기 열거로 보고, 이후의 추가만 변경으로 센다.
            self.lastCatalogActivity = Date()
            self.catalogVersion += 1
            if self.snapshotTaken { self.changes.addedCount += items.count }
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        onMain {
            self.lastCatalogActivity = Date()
            self.catalogVersion += 1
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
            self.lastCatalogActivity = Date()
            self.catalogVersion += 1
            if self.snapshotTaken { self.changes.renamedCount += items.count }
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}

    nonisolated func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}

    nonisolated func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        onMain { self.restricted = false }
    }

    nonisolated func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        onMain { self.restricted = true }
    }
}
#endif
