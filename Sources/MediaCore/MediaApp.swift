import Foundation

public struct CommandOptions: Sendable {
    public var command: String
    public var device: String?
    public var dest: String?
    public var runID: String?
    public var json = false
    public var dryRun = false
    public var discoveryTimeout: TimeInterval = 30
    public var sessionTimeout: TimeInterval = 60
    public var catalogTimeout: TimeInterval = 900
    /// plan/list/copy/move에서 일부만 선택. delete/resume은 기존 run의 범위를 그대로 사용한다.
    public var filter = GroupFilter()
    /// move: 그룹마다 복사→확인→삭제를 바로 진행(--auto-delete 필요).
    public var each = false
    /// 원본 확인에 fingerprint를 쓰지 않고 항상 전체 재읽기(SHA-256).
    public var fullVerify = false
    /// 명시적으로 선택한 경우에만 원본 전체 읽기 대신 지문 일치를 허용한다.
    public var preferFingerprint = false
    /// 원본 재읽기(V3) 없이 전송 검증(V2)만으로 삭제.
    public var trustTransfer = false
    /// move/delete: 장치 끝 4자리. 지정하면 확인 문구 입력 없이 삭제한다(나머지 검증은 동일).
    public var autoDeleteDeviceID: String?

    public init(command: String) { self.command = command }
}

/// 명령 실행기. 장치 공급자·승인 입력·출력을 주입받아 테스트 가능하게 한다.
@MainActor
public final class MediaApp {
    let provider: DeviceProvider
    let confirmer: Confirmer
    let output: Output
    let cancel: CancellationFlag
    public var timeZone = TimeZone.current
    /// 테스트에서 삭제 후 대기 시간을 줄이기 위한 값.
    public var postDeleteSettle: TimeInterval = 1.0
    /// 세션 열기가 잠김으로 실패할 때 잠금 해제를 기다리는 최대 시간과 재시도 간격.
    public var unlockWait: TimeInterval = 180
    public var unlockRetryInterval: TimeInterval = 3
    private var openSessions: [CameraSession] = []

    public init(provider: DeviceProvider, confirmer: Confirmer, output: Output, cancel: CancellationFlag) {
        self.provider = provider
        self.confirmer = confirmer
        self.output = output
        self.cancel = cancel
    }

    public func run(_ o: CommandOptions) async -> ExitCode {
        logDetail("options: command \(o.command), device \(o.device ?? "-"), dest \(o.dest ?? "-"), run \(o.runID ?? "-"), dryRun \(o.dryRun), each \(o.each), trustTransfer \(o.trustTransfer), fullVerify \(o.fullVerify), preferFingerprint \(o.preferFingerprint), autoDelete \(o.autoDeleteDeviceID != nil), timeouts catalog \(Int(o.catalogTimeout))s discovery \(Int(o.discoveryTimeout))s session \(Int(o.sessionTimeout))s, filter \(o.filter)")
        let code: ExitCode
        do {
            code = try await dispatch(o)
        } catch let e as MediaError {
            output.info("Error: \(e)")
            code = e.exitCode
        } catch let e as FSError {
            output.info("Error: \(e)")
            code = .destination
        } catch {
            output.info("Error: \(error)")
            code = .transfer
        }
        for s in openSessions { await s.close() }
        openSessions.removeAll()
        provider.shutdown()
        return code
    }

    private func dispatch(_ o: CommandOptions) async throws -> ExitCode {
        if [o.fullVerify, o.preferFingerprint, o.trustTransfer].filter({ $0 }).count > 1 {
            throw MediaError.usage("Choose only one source verification mode")
        }
        if !o.filter.isEmpty {
            if ["verify", "delete", "resume"].contains(o.command) {
                throw MediaError.usage("Selection options (--max-size/--since/--before/--folder/--limit/--ext/--screen-recordings/--smallest-first) can only be used with list/plan/copy/move")
            }
            filterNote = "\nSelection filters: processing a subset only"
            output.info("Selection filters applied: only matching groups will be processed.")
        }
        switch o.command {
        case "devices": return try await devices(o)
        case "ptp-info": return try await ptpInfo(o)
        case "list": return try await list(o)
        case "plan": return try await plan(o)
        case "copy": return try await copyOrMove(o, move: false)
        case "move": return try await copyOrMove(o, move: true)
        case "verify": return try verify(o)
        case "delete": return try await deleteFromRun(o)
        case "resume": return try await resume(o)
        default: throw MediaError.usage("Unknown command: \(o.command)")
        }
    }

    // MARK: - 장치/세션

    static func selectDevice(_ selector: String?, _ devices: [DeviceInfo], allowImplicit: Bool) throws -> DeviceInfo {
        guard !devices.isEmpty else {
            throw MediaError.device("No iPhone/camera connected. Check the USB cable, unlock the device, and approve 'Trust This Computer'.")
        }
        guard let selector, !selector.isEmpty else {
            if allowImplicit && devices.count == 1 { return devices[0] }
            throw MediaError.usage("Specify --device <ID>. Run 'iphone-media devices' to see device IDs.")
        }
        let sel = selector.lowercased()
        let matches = devices.filter {
            $0.deviceKey == sel || (sel.count >= 4 && $0.deviceKey.hasPrefix(sel))
                || $0.rawID == selector || $0.name == selector
        }
        if matches.count == 1 { return matches[0] }
        if matches.isEmpty { throw MediaError.device("Specified device not found: \(selector)") }
        throw MediaError.usage("Multiple devices match the specified value: \(selector)")
    }

    private func authorize(control: Bool) async throws -> AuthorizationState {
        let auth = try await provider.requestAuthorization(control: control)
        guard auth.contents.permitsAccess else {
            throw MediaError.authorization("No media access permission (\(auth.contents.rawValue)). Allow it in System Settings > Privacy & Security. sudo does not bypass this.")
        }
        if control && !auth.control.permitsAccess {
            output.info("Warning: device control permission not granted (\(auth.control.rawValue)). Deletion is blocked.")
        }
        return auth.control
    }

    private func openDevice(selector: String?, requiredKey: String? = nil, control: Bool,
                            earlyCopy: Bool = false, timeouts o: CommandOptions) async throws -> (CameraSession, [SourceFile], AuthorizationState) {
        let controlAuth = try await authorize(control: control)
        output.info("Searching for devices…")
        let devices = try await provider.discover(timeout: o.discoveryTimeout)
        var device: DeviceInfo
        if let requiredKey {
            device = try Self.selectDevice(selector ?? requiredKey, devices, allowImplicit: false)
            guard device.deviceKey == requiredKey else {
                throw MediaError.device("Specified device does not match this run's device (recorded: \(requiredKey), current: \(device.deviceKey))")
            }
        } else {
            device = try Self.selectDevice(selector, devices, allowImplicit: !control)
        }
        output.info("Device: \(device.name) [\(device.deviceKey)] opening session…")
        let session = try await openSessionWaitingForUnlock(deviceKey: device.deviceKey, timeout: o.sessionTimeout)
        openSessions.append(session)
        (session as? DeferredCatalogCheck)?.allowEarlyCopy = earlyCopy
        output.info("Loading catalog… (waiting for completion event)")
        let files = try await session.loadCatalog(timeout: o.catalogTimeout, certify: control) { [output] message in
            output.info(message)
        }
        if session.isAccessRestricted {
            throw MediaError.device("iPhone is locked or access is restricted. Unlock it and run again.")
        }
        output.info("\(files.count) files exposed over USB (may differ from the item count in the Photos app)")
        return (session, files, controlAuth)
    }

    /// 이전 세션이 끝난 뒤 iOS가 미디어 접근을 다시 잠그는 경우가 있다.
    /// 잠김 오류면 안내 후 잠금 해제를 기다리며 다시 시도한다(케이블 재연결 불필요).
    private func openSessionWaitingForUnlock(deviceKey: String, timeout: TimeInterval) async throws -> CameraSession {
        let deadline = Date().addingTimeInterval(unlockWait)
        var announced = false
        while true {
            do {
                return try await provider.openSession(deviceKey: deviceKey, timeout: timeout)
            } catch MediaError.locked(let message) {
                guard Date() < deadline else {
                    throw MediaError.locked("\(message) — waited \(Int(unlockWait))s for unlock, but access was not granted. Try reconnecting the cable.")
                }
                if cancel.isCancelled { throw MediaError.cancelled }
                if !announced {
                    output.info("iPhone has locked access. Turn the iPhone screen off and on again, then unlock it. Waiting up to \(Int(unlockWait))s…")
                    announced = true
                }
                try await Task.sleep(nanoseconds: UInt64(unlockRetryInterval * 1_000_000_000))
            }
        }
    }

    // MARK: - devices / list / plan

    private func devices(_ o: CommandOptions) async throws -> ExitCode {
        _ = try await authorize(control: false)
        let devs = try await provider.discover(timeout: o.discoveryTimeout)
        if o.json {
            output.result(Format.jsonString(devs))
        } else if devs.isEmpty {
            output.result("No connected devices")
        } else {
            for d in devs {
                let kind = [d.productKind, d.transport].compactMap { $0 }.joined(separator: ", ")
                output.result("\(d.deviceKey)  \(d.name)\(kind.isEmpty ? "" : "  (\(kind))")\(d.hasStableID ? "" : "  [unstable identifier: deletion not allowed]")")
            }
        }
        return .success
    }

    /// Read-only diagnostics: which PTP operations the device reports, and whether a bulk
    /// GetObjectPropList answers. Sends no transfer or delete commands.
    private func ptpInfo(_ o: CommandOptions) async throws -> ExitCode {
        _ = try await authorize(control: false)
        output.info("Searching for devices…")
        let devs = try await provider.discover(timeout: o.discoveryTimeout)
        let device = try Self.selectDevice(o.device, devs, allowImplicit: true)
        output.info("Device: \(device.name) [\(device.deviceKey)] opening session…")
        let session = try await openSessionWaitingForUnlock(deviceKey: device.deviceKey, timeout: o.sessionTimeout)
        openSessions.append(session)
        guard let probe = session as? PTPProbing else {
            throw MediaError.device("Raw PTP access is not available on this platform")
        }
        output.info("Waiting for the catalog completion event (no file-level check)…")
        try await probe.waitForCatalogEvent(timeout: o.catalogTimeout)

        func name(_ code: UInt16?) -> String {
            guard let code else { return "no response code" }
            return "\(PTP.hex(code)) \(PTP.responseNames[code] ?? "")".trimmingCharacters(in: .whitespaces)
        }
        func ms(_ start: Date) -> String { String(format: "%.0f ms", Date().timeIntervalSince(start) * 1000) }

        var t = Date()
        let raw = try await probe.sendPTP(code: PTP.opGetDeviceInfo, params: [], timeout: 30)
        guard raw.response == PTP.responseOK else {
            throw MediaError.catalog("GetDeviceInfo failed: \(name(raw.response))")
        }
        let info = try PTP.parseDeviceInfo(raw.data)
        output.result("GetDeviceInfo (\(ms(t)))")
        output.result("  Manufacturer: \(info.manufacturer)")
        output.result("  Model: \(info.model)")
        output.result("  Device version: \(info.deviceVersion)")
        output.result("  PTP standard: \(info.standardVersion), vendor extension: \(String(format: "0x%08X", info.vendorExtensionID)) v\(info.vendorExtensionVersion) \"\(info.vendorExtensionDesc)\"")
        output.result("  Supported operations (\(info.operations.count)):")
        for op in info.operations.sorted() {
            output.result("    \(PTP.hex(op))  \(PTP.operationNames[op] ?? "vendor/unknown")")
        }
        let bulk = info.operations.contains(PTP.opGetObjectPropList)
        output.result("  GetObjectPropList (0x9805) advertised: \(bulk ? "YES" : "no")")

        t = Date()
        let handles = try await session.deviceObjectHandles()
        output.result("GetObjectHandles: \(handles.count) objects (\(ms(t)))")

        // Storage IDs: confirms which values iOS uses as the parent of top-level objects.
        t = Date()
        let st = try await probe.sendPTP(code: PTP.opGetStorageIDs, params: [], timeout: 30)
        let storages = (try? PTP.parseHandles(st.data)) ?? []
        output.result("GetStorageIDs: \(name(st.response)), \(storages.map { String(format: "0x%08X", $0) }.joined(separator: ", ")) (\(ms(t)))")
        if let first = handles.min() {
            let r = try await probe.sendPTP(code: PTP.opGetObjectInfo, params: [first], timeout: 30)
            if r.response == PTP.responseOK, let oi = try? PTP.parseObjectInfo(r.data) {
                let hx = { (v: UInt32) in String(format: "0x%08X", v) }
                output.result("  Object \(first) \"\(oi.filename)\": storage \(hx(oi.storageID)), parent \(hx(oi.parent)), folder: \(oi.isFolder ? "yes" : "no"), parent == storage: \(oi.parent == oi.storageID ? "YES" : "no")")
            }
        }

        t = Date()
        let rr = try await probe.sendPTP(code: PTP.opGetObjectHandles, params: [0xFFFF_FFFF, 0, 0xFFFF_FFFF], timeout: 120)
        let rootList = (try? PTP.parseHandles(rr.data)) ?? []
        output.result("GetObjectHandles [root level, parent 0xFFFFFFFF]: \(name(rr.response)), \(rootList.count) objects (\(ms(t)))")
        // Tree shape: what is at the root, and how many children each root object has.
        func objectInfo(_ h: UInt32) async -> PTPObjectInfo? {
            guard let r = try? await probe.sendPTP(code: PTP.opGetObjectInfo, params: [h], timeout: 30),
                  r.response == PTP.responseOK else { return nil }
            return try? PTP.parseObjectInfo(r.data)
        }
        func childHandles(_ parent: UInt32) async -> (UInt16?, [UInt32]) {
            guard let r = try? await probe.sendPTP(code: PTP.opGetObjectHandles, params: [0xFFFF_FFFF, 0, parent], timeout: 120) else { return (nil, []) }
            return (r.response, (try? PTP.parseHandles(r.data)) ?? [])
        }
        let hx = { (v: UInt32) in String(format: "0x%08X", v) }
        // Tree from parent-filtered GetObjectHandles: one request per folder instead of one
        // GetObjectInfo per file. Complete only if root + all children equal the full list.
        var rootInfos: [UInt32: PTPObjectInfo] = [:]
        var hiddenParents = Set<UInt32>()
        for h in rootList {
            guard let oi = await objectInfo(h) else { output.result("  \(h): GetObjectInfo failed"); continue }
            rootInfos[h] = oi
            if !handles.contains(oi.parent) && oi.parent != 0 && oi.parent != .max { hiddenParents.insert(oi.parent) }
        }
        t = Date()
        var tree: [UInt32: UInt32] = [:]          // object -> parent from the child list (0 = root list)
        for h in rootList { tree[h] = 0 }
        var covered = Set(rootList)
        var dup2 = 0
        var deeper = 0
        var childCount: [UInt32: Int] = [:]
        for h in rootList where rootInfos[h]?.isFolder ?? true {
            let (code, kids) = await childHandles(h)
            if code != PTP.responseOK { output.result("  children of \(h): \(name(code))") }
            childCount[h] = kids.count
            for k in kids {
                if !covered.insert(k).inserted { dup2 += 1 }
                tree[k] = h
            }
        }
        let missing = handles.subtracting(covered)
        let extra = covered.subtracting(handles)
        let coverTime = ms(t)
        output.result("Root objects (\(rootInfos.count)):")
        for (h, oi) in rootInfos.sorted(by: { $0.key < $1.key }) {
            output.result("  \(h) \"\(oi.filename)\" format \(PTP.hex(oi.format)) parent \(hx(oi.parent)), children \(childCount[h] ?? 0)")
        }
        output.result("Coverage: root \(rootList.count) + children of each root object = \(covered.count) of \(handles.count) objects; missing \(missing.count), not in full list \(extra.count), duplicates \(dup2) (\(rootList.count) requests, \(coverTime))\(missing.isEmpty && extra.isEmpty && dup2 == 0 ? " — every object's folder known without per-file queries" : "")")
        if !missing.isEmpty {
            for m in missing.sorted().prefix(5) {
                if let mi = await objectInfo(m) {
                    output.result("  missing \(m) \"\(mi.filename)\" parent \(hx(mi.parent)) folder: \(mi.isFolder)")
                    if mi.isFolder { deeper += 1 }
                }
            }
        }
        for p in hiddenParents.sorted() {
            t = Date()
            let r = try await probe.sendPTP(code: PTP.opGetObjectInfo, params: [p], timeout: 30)
            var line = "Unlisted parent \(hx(p)) of root objects: GetObjectInfo \(name(r.response))"
            if r.response == PTP.responseOK, let pi = try? PTP.parseObjectInfo(r.data) {
                line += " \"\(pi.filename)\" format \(PTP.hex(pi.format)) storage \(hx(pi.storageID)) parent \(hx(pi.parent))"
            }
            output.result(line + " (\(ms(t)))")
        }

        // Does ImageCaptureCore expose the same PTP object IDs? Required to tie names to the device list.
        if let source = session as? CatalogSource {
            t = Date()
            var last = -1
            while true {
                let got = source.receivedObjectHandles()
                let set = Set(got)
                let zero = got.filter { $0 == 0 }.count
                let same = set == handles && got.count == handles.count
                if got.count != last || same || Date().timeIntervalSince(t) > 60 {
                    output.result(String(format: "ImageCaptureCore after %.0fs: %d items, ID 0: %d, in device list: %d, device IDs not received: %d%@",
                                         Date().timeIntervalSince(t), got.count, zero, set.intersection(handles).count,
                                         handles.subtracting(set).count, same ? " — identical to the device list" : ""))
                    last = got.count
                }
                if same || Date().timeIntervalSince(t) > 60 { break }
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
            if let files = try? source.currentCatalog(), let f = files.first(where: { $0.ptpObjectHandle != nil }) {
                output.result("  e.g. \((f.folderPath + [f.name]).joined(separator: "/")) -> PTP ID \(f.ptpObjectHandle!) (listed parent \(tree[f.ptpObjectHandle!].map(String.init) ?? "?"))")
            }
        }

        let sampleFolder: UInt32? = rootInfos.keys.sorted().first { h in tree.contains { $0.value == h } }
        var sampleFile: UInt32?
        var sampleFormat: UInt16 = 0
        if let f = sampleFolder {
            let (_, kids) = await childHandles(f)
            for k in kids.sorted().prefix(20) {
                if let ki = await objectInfo(k), !ki.isFolder { sampleFile = k; sampleFormat = ki.format; break }
            }
        }
        output.result("Sample folder: \(sampleFolder.map(String.init) ?? "none"), sample file: \(sampleFile.map(String.init) ?? "none") format \(PTP.hex(sampleFormat))")

        if sampleFile != nil {
            t = Date()
            let r = try await probe.sendPTP(code: PTP.opGetObjectPropsSupported, params: [UInt32(sampleFormat)], timeout: 30)
            let props = ((try? PTP.parseHandles16(r.data)) ?? []).sorted()
            output.result("GetObjectPropsSupported(\(PTP.hex(sampleFormat))): \(name(r.response)), \(props.map { "\(PTP.hex($0)) \(PTP.propNames[$0] ?? "?")" }.joined(separator: ", ")) (\(ms(t)))")
        }

        // GetObjectPropList in progressively wider scopes. Read-only; the device can only refuse.
        var cases: [(String, [UInt32])] = []
        if let f = sampleFile {
            cases.append(("one file, all properties", [f, 0, 0xFFFF_FFFF, 0, 0]))
            cases.append(("one file, file name", [f, 0, PTP.propObjectFileName, 0, 0]))
        }
        if let d = sampleFolder {
            cases.append(("folder \(d) children, file name, depth 1", [d, 0, PTP.propObjectFileName, 0, 1]))
            cases.append(("folder \(d) children, all properties, depth 1", [d, 0, 0xFFFF_FFFF, 0, 1]))
        }
        if let top = rootList.min() {
            cases.append(("root object \(top), file name, depth 1", [top, 0, PTP.propObjectFileName, 0, 1]))
            cases.append(("root object \(top), file name, depth 0xFFFFFFFF", [top, 0, PTP.propObjectFileName, 0, 0xFFFF_FFFF]))
        }
        cases.append(("all objects, handle 0 + depth 0xFFFFFFFF", [0, 0, PTP.propObjectFileName, 0, 0xFFFF_FFFF]))
        cases.append(("all objects, handle 0xFFFFFFFF + depth 0", [0xFFFF_FFFF, 0, PTP.propObjectFileName, 0, 0]))
        for (label, params) in cases {
            t = Date()
            do {
                let r = try await probe.sendPTP(code: PTP.opGetObjectPropList, params: params, timeout: 120)
                var line = "GetObjectPropList [\(label)]: \(name(r.response)), \(r.data.count) bytes, \(ms(t))"
                if r.response == PTP.responseOK {
                    let parsed = PTP.parsePropList(r.data)
                    let objects = Set(parsed.elements.map(\.handle)).count
                    line += ", \(parsed.declared) elements for \(objects) objects\(parsed.complete ? "" : " (decode stopped early)")"
                    output.result(line)
                    if label.hasPrefix("one file") {
                        for e in parsed.elements.prefix(40) {
                            output.result("    \(PTP.hex(e.prop)) \(PTP.propNames[e.prop] ?? "?") [type \(PTP.hex(e.type))] = \(e.value)")
                        }
                    } else {
                        let sample = parsed.elements.prefix(3).map { "\($0.handle)=\($0.value)" }
                        if !sample.isEmpty { output.result("    e.g. \(sample.joined(separator: ", "))") }
                    }
                } else {
                    output.result(line)
                }
            } catch {
                output.result("GetObjectPropList [\(label)]: error \(error) (\(ms(t)))")
            }
        }
        output.result("Read-only diagnostics: nothing was copied or deleted.")
        return .success
    }

    private func list(_ o: CommandOptions) async throws -> ExitCode {
        let (session, files, _) = try await openDevice(selector: o.device, control: false, timeouts: o)
        let groups = o.filter.apply(MediaCatalog.group(files))
        if o.json {
            struct ListOutput: Encodable {
                let device: DeviceInfo
                let fileCount: Int
                let groupCount: Int
                let note: String
                let groups: [MediaGroup]
            }
            output.result(Format.jsonString(ListOutput(
                device: session.device, fileCount: files.count, groupCount: groups.count,
                note: "Based on files exposed over USB; may differ from the asset count in the Photos app", groups: groups)))
        } else {
            for g in groups {
                let flag = g.deleteBlockedReasons.isEmpty ? "" : "  [deletion blocked: \(g.deleteBlockedReasons.joined(separator: "; "))]"
                output.result("\(g.id)\(flag)")
                for m in g.members {
                    let date = m.creationDate.map { ISO8601DateFormatter().string(from: $0) } ?? "no date"
                    output.result("    \((m.folderPath + [m.name]).joined(separator: "/"))  \(Format.bytes(m.size))  \(date)\(m.isSidecarOnly ? "  (sidecar)" : "")")
                }
            }
            output.result("\(files.count) files, \(groups.count) related groups — covers only what is exposed over USB and may not match the item count in the Photos app.")
        }
        return .success
    }

    private func existingAncestor(_ path: String) throws -> URL {
        try VolumeGuard.checkMount(path)
        var p = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        while !FileManager.default.fileExists(atPath: p.path) && p.path != "/" { p.deleteLastPathComponent() }
        return try VolumeGuard.prepareRoot(p.path, create: false)
    }

    private func plan(_ o: CommandOptions) async throws -> ExitCode {
        guard let dest = o.dest else { throw MediaError.usage("--dest is required") }
        let probe = try existingAncestor(dest)
        let (session, files, _) = try await openDevice(selector: o.device, control: false, timeouts: o)
        let plan = TransferPlanner.makePlan(device: session.device, files: files, timeZone: timeZone, filter: o.filter)
        printPlan(plan, probeRoot: probe, destRoot: FileManager.default.fileExists(atPath: dest) ? (try? VolumeGuard.prepareRoot(dest, create: false)) : nil, json: o.json)
        return .success
    }

    private var filterNote = ""

    private func printPlan(_ plan: TransferPlan, probeRoot: URL, destRoot: URL?, json: Bool) {
        let fs = VolumeGuard.fileSystemName(probeRoot.path)
        let avail = VolumeGuard.availableBytes(probeRoot)
        let limit = VolumeGuard.maxFileSize(fileSystem: fs)
        var existing = 0
        if let destRoot {
            for f in plan.files {
                if let u = try? Posix.resolveInside(root: destRoot, relative: f.relativePath),
                   FileManager.default.fileExists(atPath: u.path) { existing += 1 }
            }
        }
        let blocked = plan.groups.filter { !$0.deleteBlockedReasons.isEmpty }
        if json {
            struct PlanOutput: Encodable {
                let plan: TransferPlan
                let totalKnownBytes: Int64
                let unknownSizeCount: Int
                let availableBytes: Int64?
                let fileSystem: String?
                let existingAtDestination: Int
                let deleteBlockedGroups: Int
            }
            output.result(Format.jsonString(PlanOutput(plan: plan, totalKnownBytes: plan.totalKnownBytes,
                                                       unknownSizeCount: plan.unknownSizeCount, availableBytes: avail,
                                                       fileSystem: fs, existingAtDestination: existing,
                                                       deleteBlockedGroups: blocked.count)))
            return
        }
        output.result("""
        Device: \(plan.device.name) [\(plan.device.deviceKey)]\(filterNote)
        To copy: \(plan.files.count) files / \(plan.groups.count) groups
        Estimated size: \(Format.bytes(plan.totalKnownBytes))\(plan.unknownSizeCount > 0 ? " + \(plan.unknownSizeCount) of unknown size" : "")
        Destination free space: \(Format.bytes(avail)) (file system: \(fs ?? "?"))
        Paths already at destination: \(existing) (accepted only if contents match when copied)
        Deletion-blocked groups: \(blocked.count)
        """)
        for g in blocked.prefix(20) { output.result("  \(g.id): \(g.deleteBlockedReasons.joined(separator: "; "))") }
        if let limit, plan.largestFile > limit {
            output.result("Warning: this file system cannot store files of 4 GiB or larger. Use an APFS/exFAT volume.")
        }
        if let avail, avail < plan.totalKnownBytes { output.result("Warning: not enough free space.") }
        output.result("Possibly excluded: originals stored only in iCloud, hidden/locked albums, etc. may not appear in the USB listing.")
    }

    // MARK: - copy / move

    private func checkSpace(_ plan: TransferPlan, root: URL, volume: VolumeIdentity) throws {
        if let limit = VolumeGuard.maxFileSize(fileSystem: volume.fileSystem), plan.largestFile > limit {
            throw MediaError.destination("Destination file system (\(volume.fileSystem ?? "?")) does not support files of 4 GiB or larger")
        }
        var needed: Int64 = 0
        for f in plan.files {
            if let u = try? Posix.resolveInside(root: root, relative: f.relativePath),
               FileManager.default.fileExists(atPath: u.path) { continue }
            needed += f.expectedBytes ?? 0
        }
        if let avail = VolumeGuard.availableBytes(root) {
            let margin = max(needed / 50, 256 * 1024 * 1024)
            if avail < needed + margin {
                throw MediaError.destination("Not enough free space: about \(Format.bytes(needed + margin)) needed, \(Format.bytes(avail)) available")
            }
        }
    }

    private func copyOrMove(_ o: CommandOptions, move: Bool) async throws -> ExitCode {
        guard let dest = o.dest else { throw MediaError.usage("--dest is required") }
        if move && (o.device ?? "").isEmpty { throw MediaError.usage("move requires --device") }

        if move && o.dryRun {
            let probe = try existingAncestor(dest)
            let (session, files, control) = try await openDevice(selector: o.device, control: true, timeouts: o)
            let plan = TransferPlanner.makePlan(device: session.device, files: files, timeZone: timeZone, filter: o.filter)
            printPlan(plan, probeRoot: probe, destRoot: FileManager.default.fileExists(atPath: dest) ? (try? VolumeGuard.prepareRoot(dest, create: false)) : nil, json: o.json)
            let deletable = plan.groups.filter { $0.deleteBlockedReasons.isEmpty }
            output.info("dry-run: no downloads or deletions were performed.")
            output.info("If copy and verification all succeed, up to \(deletable.reduce(0) { $0 + $1.recordIDs.count }) files (\(deletable.count) groups) become deletion candidates. Actual deletion requires the selected verification checks and a current device inventory.")
            if !session.catalogCertified { output.info("Deletion blocked because the catalog could not be verified.") }
            if !session.canDeleteFiles { output.info("Note: this device does not support file deletion.") }
            if !control.permitsAccess { output.info("Note: deletion is blocked because device control permission is missing.") }
            if !session.device.hasStableID { output.info("Note: deletion is blocked because the device identifier is unstable.") }
            return .success
        }

        let root = try VolumeGuard.prepareRoot(dest, create: true)
        try ManifestStore.prepareMetaDirs(root: root)
        let lock = try FileLock(url: ManifestStore.metaDir(root).appendingPathComponent("lock"), exclusive: true)
        defer { withExtendedLifetime(lock) {} }
        let volume = try VolumeGuard.identify(root)

        // move: the full catalog check runs first; nothing is copied or deleted unless it passes.
        let (session, files, control) = try await openDevice(selector: o.device, control: move, timeouts: o)
        if move && !session.catalogCertified {
            throw MediaError.catalog("iPhone catalog completeness not confirmed (\(session.catalogCertificationNote)). Nothing was copied or deleted. Run it again, or use 'copy' to back up without deleting.")
        }
        let plan = TransferPlanner.makePlan(device: session.device, files: files, timeZone: timeZone, filter: o.filter)
        logDetail("plan: \(plan.groups.count) groups, \(plan.files.count) files, \(plan.totalKnownBytes) bytes known, \(plan.unknownSizeCount) unknown size; groups: \(plan.groups.map { "\($0.id)(\($0.recordIDs.count))\($0.deleteBlockedReasons.isEmpty ? "" : " blocked: " + $0.deleteBlockedReasons.joined(separator: "; "))" }.joined(separator: ", "))")
        try checkSpace(plan, root: root, volume: volume)

        let runID = ManifestStore.newRunID()
        let records = plan.files.map { MediaRecord(planned: $0, deviceKey: session.device.deviceKey, session: session.generation) }
        let manifest = RunManifest(
            schemaVersion: RunManifest.currentSchema, runID: runID, command: move ? "move" : "copy",
            createdAt: Date(), updatedAt: Date(), device: session.device, destRoot: root.path, volume: volume,
            timeZoneID: plan.timeZoneID, planHash: plan.planHash, records: records,
            groups: plan.groups.map { GroupRecord(id: $0.id, recordIDs: $0.recordIDs, deleteBlockedReasons: $0.deleteBlockedReasons) },
            approvals: [], lastEventSeq: 0)
        let store = try ManifestStore.create(root: root, manifest: manifest)
        output.info("Run ID: \(runID)")
        let ctx = RunContext(root: root, store: store, volume: volume, output: output, cancel: cancel)
        let mapping = Dictionary(uniqueKeysWithValues: plan.files.map { ($0.recordID, $0.handle) })

        if move && o.each {
            let deviceOnly = Set(files.filter(\.isDeviceOnly).map(\.handle))
            return await runEach(o, plan: plan, mapping: mapping, deviceOnly: deviceOnly, session: session, ctx: ctx, control: control, runID: runID, root: root)
        }
        let engine = TransferEngine(session: session, context: ctx)
        let (copySummary, fatal) = await engine.copy(recordIDs: plan.files.map(\.recordID), mapping: mapping)
        var deleteSummary: DeleteSummary?
        var code: ExitCode = .success
        var reason: String?
        if let fatal {
            code = fatal.exitCode
            reason = fatal.description
        } else if copySummary.failed > 0 {
            code = .transfer
            reason = move ? "Some items failed to copy; no deletions were performed" : "Some files failed to copy"
        } else if move && plan.unknownSizeCount > 0 {
            code = .deletion
            reason = "Deletion mode stopped because some items have unknown size (copy completed)"
        } else if move {
            await finishPendingCheck(session, o)
            let del = DeleteEngine(session: session, context: ctx, confirmer: confirmer,
                                   controlAuthorization: control, command: "move")
            del.postDeleteSettle = postDeleteSettle
            del.autoDeleteDeviceID = o.autoDeleteDeviceID
            del.preferFingerprint = o.preferFingerprint && !o.fullVerify
            del.trustTransfer = o.trustTransfer
            let (ds, derr) = await del.run(mapping: mapping, dryRun: false)
            deleteSummary = ds
            if let derr { code = derr.exitCode; reason = derr.description }
        }
        emitSummary(runID: runID, root: root, copy: copySummary, delete: deleteSummary, reason: reason, json: o.json)
        return code
    }

    private func finishPendingCheck(_ session: CameraSession, _ o: CommandOptions) async {
        guard let check = session as? DeferredCatalogCheck, check.checkPending else { return }
        output.info("Checking full catalog before deletion…")
        await check.finishCheck(timeout: o.catalogTimeout) { [output] message in output.info(message) }
        output.info("Catalog: \(session.catalogCertificationNote)")
    }

    /// --each: 그룹마다 복사→백업 재해시→원본 확인→구성 확인→삭제를 끝내고 다음 그룹으로 간다.
    /// 어떤 그룹이든 복사 실패·검증 불일치·삭제 이상이 생기면 그 자리에서 전체를 멈춘다.
    /// 예외: ImageCaptureCore가 전달하지 않은 파일(deviceOnly)은 그 파일과 이름이 관련된 그룹이 이미
    /// 삭제 금지이므로, 복사에 실패해도 나머지 그룹은 계속하고 마지막에 실패로 보고한다.
    private func runEach(_ o: CommandOptions, plan: TransferPlan, mapping: [String: String],
                         deviceOnly: Set<String>, session: CameraSession,
                         ctx: RunContext, control: AuthorizationState, runID: String, root: URL) async -> ExitCode {
        let engine = TransferEngine(session: session, context: ctx)
        let del = DeleteEngine(session: session, context: ctx, confirmer: confirmer,
                               controlAuthorization: control, command: "move --each")
        del.incremental = true
        del.postDeleteSettle = postDeleteSettle
        del.autoDeleteDeviceID = o.autoDeleteDeviceID
        del.preferFingerprint = o.preferFingerprint && !o.fullVerify
        del.trustTransfer = o.trustTransfer

        var copyTotal = CopySummary()
        copyTotal.planned = plan.files.count
        var delTotal = DeleteSummary()
        var code: ExitCode = .success
        var reason: String?
        let started = Date()

        var backlog: [String] = []
        var directFailures: [String] = []
        var stop = false
        /// Deletes copied groups in order once the catalog check has passed. Returns true to stop.
        func deleteBacklog() async -> Bool {
            await finishPendingCheck(session, o)
            guard session.catalogCertified else {
                if reason == nil {
                    reason = "Copy only: " + session.catalogCertificationNote
                    output.info("Catalog verification failed; keeping originals and continuing copies.")
                }
                code = .deletion
                backlog.removeAll()
                return false
            }
            while !backlog.isEmpty {
                let id = backlog.removeFirst()
                let (ds, derr) = await del.run(mapping: mapping, dryRun: false, onlyGroups: [id])
                delTotal.candidateFiles += ds.candidateFiles
                delTotal.candidateGroups += ds.candidateGroups
                delTotal.blocked += ds.blocked
                delTotal.deletedFiles += ds.deletedFiles
                delTotal.failedFiles += ds.failedFiles
                delTotal.unknownFiles += ds.unknownFiles
                delTotal.groupsDeleted += ds.groupsDeleted
                delTotal.groupsSkippedAfterApproval += ds.groupsSkippedAfterApproval
                delTotal.approved = delTotal.approved || ds.approved
                if let derr {
                    if derr == .cancelled {
                        code = .interrupted
                        reason = derr.description
                        stop = true
                        return true
                    }
                    // 이 그룹만 차단된 경우(관계 불명확 등)는 원본을 남기고 계속한다.
                    let onlyBlocked = ds.candidateGroups == 0 && !ds.blocked.isEmpty && ds.stopReason == "No deletion candidates"
                        || (ds.groupsSkippedAfterApproval > 0 && ds.stopReason == nil)
                    if onlyBlocked { continue }
                    code = derr.exitCode
                    reason = derr.description
                    stop = true
                    return true
                }
            }
            return false
        }

        for (i, g) in plan.groups.enumerated() {
            if cancel.isCancelled { code = .interrupted; reason = "Cancelled by user"; stop = true; break }
            output.info("[Group \(i + 1)/\(plan.groups.count)] \(g.id)")
            let (cs, fatal) = await engine.copy(recordIDs: g.recordIDs, mapping: mapping, checkpointAtEnd: false)
            copyTotal.committed += cs.committed
            copyTotal.alreadyCommitted += cs.alreadyCommitted
            copyTotal.failed += cs.failed
            copyTotal.renamedByDevice += cs.renamedByDevice
            copyTotal.bytesCopied += cs.bytesCopied
            if let fatal { code = fatal.exitCode; reason = fatal.description; stop = true; break }
            if cs.failed > 0, g.recordIDs.allSatisfy({ mapping[$0].map(deviceOnly.contains) == true }) {
                directFailures.append(g.id)
                output.info("  Not backed up; it and files related by name stay on the iPhone. Continuing.")
                logDetail("direct copy failed for \(g.id); deletion stops if its related photo or video is unknown")
                continue
            }
            if cs.failed > 0 {
                code = .transfer
                reason = "Group \(g.id) failed to copy — stopping further processing (earlier fully copied groups may still be deleted)"
                break
            }
            // Keep copying while the background catalog check runs; delete copied groups
            // as soon as it has passed (never before).
            backlog.append(g.id)
            if let check = session as? DeferredCatalogCheck, check.checkPending, !check.checkReady { continue }
            if await deleteBacklog() { break }
        }
        if code != .interrupted, !backlog.isEmpty, !stop {
            if (session as? DeferredCatalogCheck)?.checkPending == true {
                output.info("All selected groups copied; waiting for the catalog check before deleting…")
            }
            _ = await deleteBacklog()
        }
        if !directFailures.isEmpty, code == .success {
            code = .transfer
            reason = "Not backed up (left on the iPhone): \(directFailures.joined(separator: ", "))"
        }
        copyTotal.notAttempted = plan.files.count - copyTotal.committed - copyTotal.alreadyCommitted - copyTotal.failed
        // Include late removal events once, after the last group.
        let removed = session.changes.removedHandles
        delTotal.removalEventsConfirmed = ctx.store.manifest.records.lazy
            .filter { $0.state == .deleted }.compactMap { mapping[$0.id] }
            .filter { removed.contains($0) }.count
        delTotal.stopReason = reason
        do { try ctx.store.checkpoint(full: true) } catch {
            if code == .success { code = .destination; reason = "Failed to save manifest: \(error)" }
        }
        output.info("Total time: \(Format.seconds(Date().timeIntervalSince(started)))")
        emitSummary(runID: runID, root: root, copy: copyTotal, delete: delTotal, reason: reason, json: o.json)
        return code
    }

    // MARK: - verify

    public struct VerifyReport: Codable {
        public var checked = 0
        public var ok = 0
        public var mismatched: [String] = []
        public var missing: [String] = []
        public var notCommitted = 0
    }

    private func verify(_ o: CommandOptions) throws -> ExitCode {
        guard let dest = o.dest, let runID = o.runID else { throw MediaError.usage("--dest and --run are required") }
        let root = try VolumeGuard.prepareRoot(dest, create: false)
        try requireMetaDir(root)
        let lock = try FileLock(url: ManifestStore.metaDir(root).appendingPathComponent("lock"), exclusive: false)
        defer { withExtendedLifetime(lock) {} }
        let store = try openStore(root: root, runID: runID)
        try VolumeGuard.check(root, expected: store.manifest.volume)

        var report = VerifyReport()
        for r in store.manifest.records {
            guard let rel = r.relativePath, let digest = r.digest,
                  [.verified, .committed].contains(r.state) || r.state.isDeletePhase else {
                report.notCommitted += 1
                continue
            }
            if cancel.isCancelled { throw MediaError.cancelled }
            report.checked += 1
            let url = try Posix.resolveInside(root: root, relative: rel)
            do {
                let d = try IntegrityVerifier.digestFile(at: url, expectedBytes: digest.bytes, fromDisk: true)
                if d == digest { report.ok += 1 } else { report.mismatched.append(rel) }
            } catch {
                if Posix.lstatInfo(url.path) == nil { report.missing.append(rel) } else { report.mismatched.append("\(rel): \(error)") }
            }
        }
        try? store.note("verify", "checked=\(report.checked) ok=\(report.ok) mismatched=\(report.mismatched.count) missing=\(report.missing.count)")
        if o.json {
            output.result(Format.jsonString(report))
        } else {
            output.result("Checked \(report.checked): match \(report.ok), mismatch \(report.mismatched.count), missing \(report.missing.count), uncommitted records \(report.notCommitted)")
            for m in report.mismatched { output.result("  Mismatch: \(m)") }
            for m in report.missing { output.result("  Missing: \(m)") }
        }
        return report.mismatched.isEmpty && report.missing.isEmpty ? .success : .transfer
    }

    private func requireMetaDir(_ root: URL) throws {
        guard let st = Posix.lstatInfo(ManifestStore.metaDir(root).path), Posix.isDirectory(st.st_mode) else {
            throw MediaError.destination("No iphone-media run records (.iphone-media) at this path: \(root.path)")
        }
    }

    private func openStore(root: URL, runID: String) throws -> ManifestStore {
        do { return try ManifestStore.open(root: root, runID: runID) } catch {
            let runs = ManifestStore.listRuns(root: root)
            if !runs.isEmpty { output.info("Runs at this destination: \(runs.joined(separator: ", "))") }
            throw error
        }
    }

    // MARK: - delete / resume (기존 run 기반)

    /// 현재 카탈로그로 계획을 다시 만들어 기록과 대응시킨다.
    /// 보조 식별 정보(이름·크기·날짜, fingerprint)가 다르면 대응시키지 않는다.
    /// 대응은 동일성의 증명이 아니며, 삭제 전에는 항상 V3 콘텐츠 검증을 다시 거친다.
    func remap(store: ManifestStore, session: CameraReading, files: [SourceFile]) -> [String: String] {
        let tz = TimeZone(identifier: store.manifest.timeZoneID) ?? timeZone
        let plan = TransferPlanner.makePlan(device: session.device, files: files, timeZone: tz)
        var mapping: [String: String] = [:]
        for f in plan.files {
            guard let r = store.record(f.recordID) else { continue }
            if r.sourceIdentity != f.identityKey { continue }
            if let a = r.sourceFingerprint, let b = f.fingerprint, a != b { continue }
            mapping[f.recordID] = f.handle
        }
        let unmatched = store.manifest.records.filter { mapping[$0.id] == nil && $0.state != .deleted }.count
        if unmatched > 0 { output.info("Records not matching the current catalog: \(unmatched) (these items will not be processed)") }
        let newFiles = plan.files.filter { store.record($0.recordID) == nil }.count
        if newFiles > 0 { output.info("Files newly visible since this run: \(newFiles) (not handled by this run)") }
        return mapping
    }

    private func openExistingRun(_ o: CommandOptions) throws -> (URL, FileLock, ManifestStore) {
        guard let dest = o.dest, let runID = o.runID else { throw MediaError.usage("--dest and --run are required") }
        let root = try VolumeGuard.prepareRoot(dest, create: false)
        try requireMetaDir(root)
        let lock = try FileLock(url: ManifestStore.metaDir(root).appendingPathComponent("lock"), exclusive: true)
        let store = try openStore(root: root, runID: runID)
        try VolumeGuard.check(root, expected: store.manifest.volume)
        return (root, lock, store)
    }

    private func deleteFromRun(_ o: CommandOptions) async throws -> ExitCode {
        if (o.device ?? "").isEmpty { throw MediaError.usage("delete requires --device") }
        let (root, lock, store) = try openExistingRun(o)
        defer { withExtendedLifetime(lock) {} }
        let (session, files, control) = try await openDevice(selector: o.device, requiredKey: store.manifest.device.deviceKey,
                                                             control: true, timeouts: o)
        let mapping = remap(store: store, session: session, files: files)
        let ctx = RunContext(root: root, store: store, volume: store.manifest.volume, output: output, cancel: cancel)
        let del = DeleteEngine(session: session, context: ctx, confirmer: confirmer,
                               controlAuthorization: control, command: "delete")
        del.postDeleteSettle = postDeleteSettle
        del.autoDeleteDeviceID = o.autoDeleteDeviceID
        del.preferFingerprint = o.preferFingerprint && !o.fullVerify
        del.trustTransfer = o.trustTransfer
        let (ds, derr) = await del.run(mapping: mapping, dryRun: o.dryRun)
        emitSummary(runID: store.runID, root: root, copy: nil, delete: ds, reason: derr?.description, json: o.json)
        return derr?.exitCode ?? .success
    }

    private func resume(_ o: CommandOptions) async throws -> ExitCode {
        let (root, lock, store) = try openExistingRun(o)
        defer { withExtendedLifetime(lock) {} }
        // 이전 실행의 임시 파일은 재사용하지 않고 격리한다.
        let ctx = RunContext(root: root, store: store, volume: store.manifest.volume, output: output, cancel: cancel)
        let oldStaging = ManifestStore.metaDir(root).appendingPathComponent("staging/\(store.runID)")
        ctx.quarantine(oldStaging, label: "resume-staging")

        let pendingDeletes = store.manifest.records.filter { $0.state == .deleteRequested || $0.state == .deleteUnknown }
        if !pendingDeletes.isEmpty {
            output.info("\(pendingDeletes.count) items with unknown deletion result: they will not be deleted again automatically. Check whether the originals still exist using Image Capture or similar.")
        }
        let (session, files, _) = try await openDevice(selector: o.device, requiredKey: store.manifest.device.deviceKey,
                                                       control: false, timeouts: o)
        let mapping = remap(store: store, session: session, files: files)
        let todo = store.manifest.records.filter {
            [.discovered, .downloading, .staged, .verified, .copyFailed].contains($0.state)
        }.map(\.id)
        output.info("To resume: \(todo.count) files")
        let engine = TransferEngine(session: session, context: ctx)
        let (summary, fatal) = await engine.copy(recordIDs: todo, mapping: mapping)
        let reason = fatal?.description ?? (summary.failed > 0 ? "Some files failed to copy" : nil)
        emitSummary(runID: store.runID, root: root, copy: summary, delete: nil, reason: reason, json: o.json)
        if let fatal { return fatal.exitCode }
        return summary.failed > 0 ? .transfer : .success
    }

    // MARK: - 요약

    private func emitSummary(runID: String, root: URL, copy: CopySummary?, delete: DeleteSummary?, reason: String?, json: Bool) {
        if json {
            struct Out: Encodable {
                let runID: String
                let destination: String
                let copy: CopySummary?
                let delete: DeleteSummary?
                let stopReason: String?
            }
            output.result(Format.jsonString(Out(runID: runID, destination: root.path, copy: copy, delete: delete, stopReason: reason)))
            return
        }
        var lines = ["Run ID: \(runID)", "Destination: \(root.path)"]
        if let c = copy {
            lines.append("Copy: planned \(c.planned), committed \(c.committed), previously committed \(c.alreadyCommitted), failed \(c.failed), not attempted \(c.notAttempted), renamed by device \(c.renamedByDevice), \(Format.bytes(c.bytesCopied))")
        }
        if let d = delete {
            let kept = d.blocked.count
            lines.append("Delete: candidates \(d.candidateFiles) files/\(d.candidateGroups) groups, succeeded \(d.deletedFiles), failed \(d.failedFiles), unknown \(d.unknownFiles), groups kept on device \(kept)\(d.dryRun ? " (dry-run)" : "")")
            if d.deletedFiles > 0 {
                lines.append("Deletions confirmed by removal events: \(d.removalEventsConfirmed)/\(d.deletedFiles)")
            }
        }
        if let reason { lines.append("Stopped/attention: \(reason)") }
        lines.append("File counts may not match the item count in the Photos app.")
        output.result(lines.joined(separator: "\n"))
    }
}
