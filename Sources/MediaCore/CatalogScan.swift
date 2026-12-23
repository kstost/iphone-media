import Foundation

@MainActor
protocol DeferredCatalogCheck: AnyObject {
    var allowEarlyCopy: Bool { get set }
    var checkPending: Bool { get }
    func finishCheck(timeout: TimeInterval, progress: ((String) -> Void)?) async
    /// True when finishCheck would not wait (no pending check, or its background scan is done).
    var checkReady: Bool { get }
}

@MainActor
protocol CatalogSource: AnyObject {
    var catalogVersion: Int { get }
    var isConnected: Bool { get }
    var isAccessRestricted: Bool { get }
    func deviceObjectHandles() async throws -> Set<UInt32>
    func deviceObjectInfo(_ handle: UInt32) async throws -> PTPObjectInfo
    func receivedObjectHandles() -> [UInt32]
    func receivedItemCount() -> Int
    func currentCatalog() throws -> [SourceFile]
    /// After a certified scan: device object IDs matched by path, keyed by SourceFile.handle.
    /// Lets later steps (composition check, deletion audit) use IDs even when
    /// ImageCaptureCore reports ptpObjectHandle 0 for every item.
    func assignObjectIDs(_ ids: [String: UInt32])
    /// Files the iPhone lists but ImageCaptureCore does not deliver. currentCatalog() must
    /// include them from then on (see CatalogScan.merge); an empty list clears them.
    func assignDeviceOnly(_ files: [CatalogReconciler.DeviceFile])
}

enum CatalogScan {
    enum Mode: Equatable {
        case copyOnly, allowEarlyCopy, verify, deferred(Int)
    }

    enum Result: Equatable {
        case pending(Int), certified(Int), uncertified(String)
    }

    /// How long the received catalog must stay unchanged before undelivered companion files
    /// are taken from the iPhone's own list. Being early is safe: such files are never deleted,
    /// and a later delivery blocks the affected group.
    static let defaultSettle: TimeInterval = 15

    // Only a fully reconciled scan can authorize deletion. ImageCaptureCore keeps delivering
    // items after its completion event, so additions during the scan are allowed; the
    // reconciliation uses the final received catalog, the device handle list must be identical
    // at start and end, and the received catalog must not change between its snapshot and the
    // final handle query. A plan made earlier is protected by the per-group composition check
    // right before each deletion.
    @MainActor
    static func check(_ source: CatalogSource, mode: Mode, deadline: Date, settle: TimeInterval = defaultSettle,
                      progress: ((String) -> Void)? = nil) async -> Result {
        let started = Date()
        logDetail("catalog check start: mode \(mode), received items \(source.receivedItemCount()), deadline in \(Int(deadline.timeIntervalSinceNow))s")
        let result = await checkInner(source, mode: mode, deadline: deadline, settle: settle, progress: progress)
        logDetail(String(format: "catalog check result after %.1fs: %@", Date().timeIntervalSince(started), "\(result)"))
        return result
    }

    @MainActor
    private static func checkInner(_ source: CatalogSource, mode: Mode, deadline: Date, settle: TimeInterval,
                                   progress: ((String) -> Void)? = nil) async -> Result {
        @MainActor func validate() throws {
            try Task.checkCancellation()
            guard Date() < deadline else { throw Failure("Catalog deadline reached") }
            guard source.isConnected, !source.isAccessRestricted else { throw Failure("Disconnected or locked") }
        }

        do {
            try validate()
            source.assignDeviceOnly([])
            let device = try await source.deviceObjectHandles()
            try validate()
            if mode == .copyOnly {
                var observed: Int?
                var count = 0
                var lastReport = Date.distantPast
                var lastChange = Date()
                var delivered = true
                while true {
                    if observed != source.catalogVersion {
                        observed = source.catalogVersion
                        count = source.receivedItemCount()
                        lastChange = Date()
                    }
                    if count >= device.count { break }
                    // Delivery stopped short: the full scan below finds which files are absent.
                    if Date().timeIntervalSince(lastChange) >= settle { delivered = false; break }
                    if Date().timeIntervalSince(lastReport) >= 5 {
                        progress?("  Receiving catalog: \(count) of \(device.count) reported by the iPhone received")
                        lastReport = Date()
                    }
                    try await Task.sleep(nanoseconds: 500_000_000)
                    try validate()
                }
                if delivered { return .uncertified("File-level reconciliation skipped (command does not delete)") }
                progress?("  \(count) of \(device.count) items received and no more arriving; reading the iPhone's own file list to find the rest")
            }

            if mode == .allowEarlyCopy {
                // Copying first is always safe; deletion still waits for the full scan.
                // Plan only once at least as many items as the device lists have arrived.
                var lastReport = Date.distantPast
                while source.receivedItemCount() < device.count {
                    if Date().timeIntervalSince(lastReport) >= 5 {
                        progress?("  Receiving catalog: \(source.receivedItemCount()) of \(device.count) reported by the iPhone received")
                        lastReport = Date()
                    }
                    try await Task.sleep(nanoseconds: 250_000_000)
                    try validate()
                }
                return .pending(source.catalogVersion)
            }

            // A failed early-copy match already supplied the opening handle list.
            var lastReport = Date.distantPast
            let infos = try await read(device, deadline: deadline) { handle, count in
                try validate()
                if Date().timeIntervalSince(lastReport) >= 5 {
                    progress?("  Querying iPhone file info: \(count)/\(device.count)")
                    lastReport = Date()
                }
                let info = try await source.deviceObjectInfo(handle)
                try validate()
                return info
            }
            let (files, unresolved) = CatalogReconciler.deviceFiles(infos)
            logDetail("device inventory: \(device.count) listed objects, \(infos.count) objects read (incl. unlisted parents), \(files.count) files, \(infos.values.filter(\.isFolder).count) folders, unresolved \(unresolved.count)")
            guard unresolved.isEmpty else {
                return .uncertified("\(unresolved.count) objects with unresolvable parent folder")
            }
            guard Set(files.map(\.path)).count == files.count else {
                return .uncertified("Ambiguous duplicate PTP file paths")
            }
            // Every device file must be received or, for small companion files such as .AAE and
            // .DAT, copied directly over PTP. No file type is skipped.
            func path(_ f: SourceFile) -> String { CatalogReconciler.norm((f.folderPath + [f.name]).joined(separator: "/")) }
            func neighbours(_ h: UInt32) -> String {
                (max(h, 3) - 3 ... min(h, UInt32.max - 3) + 3).filter { $0 != h }.compactMap { n in
                    infos[n].map { "\(n) \($0.filename)\($0.isFolder ? "/" : "")" }
                }.joined(separator: ", ")
            }

            // ImageCaptureCore can still be delivering items (seen: 9,993 of 18,681 files after the
            // 4-minute scan). Wait until every required file has arrived, bounded only by the
            // catalog deadline; the match below decides, not the wait.
            // Companion files (e.g. edit .AAE) may never be delivered. Once delivery has settled and
            // only such files are absent, they are taken from the iPhone's list instead.
            var lastReceived = -1
            var lastVersion: Int?
            var lastChange = Date()
            var reportedMissing: Set<String>?
            var deviceOnly: [CatalogReconciler.DeviceFile] = []
            var waitReport = Date.distantPast
            var waitStarted: Date?
            var snapshot: [SourceFile]
            var snapshotVersion: Int
            while true {
                snapshotVersion = source.catalogVersion
                snapshot = try source.currentCatalog()
                _ = try indexByPath(snapshot) // duplicates or invalid entries fail now, not at the deadline
                let got = Set(snapshot.map(path))
                let missing = files.filter { !got.contains($0.path) }
                // Enough files received but some still absent: a mismatch, not late delivery.
                if missing.isEmpty || snapshot.count >= files.count { break }
                if waitStarted == nil { waitStarted = Date() }
                if snapshot.count != lastReceived || snapshotVersion != lastVersion {
                    lastReceived = snapshot.count
                    lastVersion = snapshotVersion
                    lastChange = Date()
                }
                if missing.allSatisfy(canCopyDirectly), Date().timeIntervalSince(lastChange) >= settle {
                    deviceOnly = missing
                    break
                }
                let missingPaths = Set(missing.map(\.path))
                if Date().timeIntervalSince(waitReport) >= (missingPaths == reportedMissing ? 30 : 5) {
                    reportedMissing = missingPaths
                    progress?("  Waiting for ImageCaptureCore to deliver the rest of the catalog: \(files.count - missing.count) of \(files.count) files")
                    if missing.count <= 20 {
                        for f in missing.sorted(by: { $0.path < $1.path }) {
                            progress?("    not yet received: \(f.path) (\(f.size.map { Format.bytes($0) } ?? "size unknown"), PTP object \(f.handle))")
                            progress?("      neighbours: " + neighbours(f.handle))
                        }
                    }
                    waitReport = Date()
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
                try validate()
            }
            if let waitStarted, deviceOnly.isEmpty {
                progress?(String(format: "  All required files delivered after waiting %.0fs", Date().timeIntervalSince(waitStarted)))
            }

            // Match by path, name and size. ImageCaptureCore may report object ID 0 for every
            // item (seen on iOS 27); if it does report one, it must equal the device's.
            let received = try indexByPath(snapshot)
            var resolved: [String: UInt32] = [:]
            let deviceOnlyPaths = Set(deviceOnly.map(\.path))
            for file in files {
                if deviceOnlyPaths.contains(file.path) { continue }
                guard let item = received[file.path] else { throw Failure("Missing path: \(file.path)") }
                if let id = item.ptpObjectHandle, id != file.handle {
                    throw Failure("Wrong object ID: \(file.path)")
                }
                if let size = file.size, let got = item.size, size != got {
                    throw Failure("File size mismatch: \(file.path)")
                }
                resolved[item.handle] = file.handle
            }
            logDetail("match: \(resolved.count) files matched by path/size, \(deviceOnly.count) not delivered, received \(received.count)")
            guard resolved.count == received.count else {
                throw Failure("Received catalog has \(received.count - resolved.count) files the iPhone does not report (device \(files.count), received \(received.count))")
            }
            try validate()
            let latest = try await source.deviceObjectHandles()
            try validate()
            guard latest == device else { return .uncertified("PTP object list changed during verification") }
            guard source.catalogVersion == snapshotVersion else {
                return .uncertified("Received catalog changed during the final check")
            }
            source.assignObjectIDs(resolved)
            source.assignDeviceOnly(deviceOnly)
            for f in deviceOnly.sorted(by: { $0.path < $1.path }) {
                progress?("  Not delivered by ImageCaptureCore; will be copied directly over PTP, and it and files related by name stay on the iPhone: \(f.path) (\(f.size.map { Format.bytes($0) } ?? "size unknown"), PTP object \(f.handle))")
            }
            if mode == .copyOnly { return .uncertified("Command does not delete") }
            return .certified(resolved.count + deviceOnly.count)
        } catch {
            return .uncertified(String(describing: error))
        }
    }

    // Check the same file set that feeds the transfer planner, including sidecars.
    static func index(_ files: [SourceFile]) throws -> [String: SourceFile] {
        var result: [String: SourceFile] = [:]
        var ids = Set<UInt32>()
        var handles = Set<String>()
        for file in files {
            let path = CatalogReconciler.norm((file.folderPath + [file.name]).joined(separator: "/"))
            guard !file.name.isEmpty, !file.name.contains("/"), result[path] == nil else {
                throw Failure("Invalid or duplicate received path: \(path)")
            }
            guard let id = file.ptpObjectHandle, id != 0, id != .max, ids.insert(id).inserted,
                  !file.handle.isEmpty, handles.insert(file.handle).inserted else {
                throw Failure("Invalid or duplicate object ID: \(path)")
            }
            result[path] = file
        }
        return result
    }

    /// Like `index`, but object IDs are optional (must still be valid and unique when present).
    static func indexByPath(_ files: [SourceFile]) throws -> [String: SourceFile] {
        var result: [String: SourceFile] = [:]
        var ids = Set<UInt32>()
        var handles = Set<String>()
        for file in files {
            let path = CatalogReconciler.norm((file.folderPath + [file.name]).joined(separator: "/"))
            guard !file.name.isEmpty, !file.name.contains("/"), result[path] == nil else {
                throw Failure("Invalid or duplicate received path: \(path)")
            }
            if let id = file.ptpObjectHandle {
                guard id != 0, id != .max, ids.insert(id).inserted else {
                    throw Failure("Invalid or duplicate object ID: \(path)")
                }
            }
            guard !file.handle.isEmpty, handles.insert(file.handle).inserted else {
                throw Failure("Duplicate item handle: \(path)")
            }
            result[path] = file
        }
        return result
    }

    /// Photos and videos themselves. ImageCaptureCore is expected to deliver these, so a missing
    /// one always means an incomplete catalog.
    static let mediaExtensions: Set<String> = [
        "jpg", "jpeg", "heic", "heif", "hif", "avif", "png", "gif", "webp", "bmp", "tif", "tiff", "jxl", "jp2", "psd",
        "dng", "raw", "cr2", "cr3", "crw", "nef", "nrw", "arw", "srf", "sr2", "raf", "orf", "rw2", "pef", "srw", "3fr", "iiq",
        "mov", "mp4", "m4v", "avi", "3gp", "3g2", "mpg", "mpeg", "mts", "m2ts", "mkv", "m4a", "wav", "aac", "mp3",
    ]
    /// GetObject returns the whole file in memory, so only small files are read that way.
    static let maxDirectCopyBytes: Int64 = 16 * 1024 * 1024

    static func canCopyDirectly(_ file: CatalogReconciler.DeviceFile) -> Bool {
        guard let size = file.size, size > 0, size <= maxDirectCopyBytes else { return false }
        return !mediaExtensions.contains((file.path as NSString).pathExtension.lowercased())
    }

    static func deviceOnlyFile(_ file: CatalogReconciler.DeviceFile, generation: String) -> SourceFile {
        let parts = file.path.split(separator: "/").map(String.init)
        return SourceFile(handle: "\(generation)#ptp\(file.handle)", name: parts.last ?? "",
                          folderPath: Array(parts.dropLast()), size: file.size,
                          ptpObjectHandle: file.handle, isDeviceOnly: true)
    }

    /// Received files plus the device-only ones. If ImageCaptureCore delivers one of those after
    /// all, its item is used, with the object ID already known from the iPhone.
    static func merge(received: [SourceFile], deviceOnly: [SourceFile]) -> [SourceFile] {
        guard !deviceOnly.isEmpty else { return received }
        func path(_ f: SourceFile) -> String { CatalogReconciler.norm((f.folderPath + [f.name]).joined(separator: "/")) }
        var pending = Dictionary(deviceOnly.map { (path($0), $0) }, uniquingKeysWith: { a, _ in a })
        var result = received
        for i in result.indices {
            guard let known = pending.removeValue(forKey: path(result[i])) else { continue }
            if result[i].ptpObjectHandle == nil { result[i].ptpObjectHandle = known.ptpObjectHandle }
        }
        return result + pending.values.sorted { $0.handle < $1.handle }
    }

    static func checkedHandles(_ raw: [UInt32]) throws -> Set<UInt32> {
        let ids = Set(raw)
        guard ids.count == raw.count, !ids.contains(0), !ids.contains(.max) else {
            throw Failure("Duplicate or invalid PTP object ID")
        }
        return ids
    }

    static func canPlan(_ device: Set<UInt32>, received: [UInt32]) -> Bool {
        !device.isEmpty && !device.contains(0) && !device.contains(UInt32.max)
            && device.count == received.count && Set(received) == device
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    // Resolve each parent once per scan, including folders omitted from the
    // handle list. All children still require a valid path on the same storage.
    @MainActor
    static func read(_ handles: Set<UInt32>, deadline: Date,
                     query: (UInt32, Int) async throws -> PTPObjectInfo) async throws
        -> [UInt32: PTPObjectInfo] {
        guard !handles.isEmpty, !handles.contains(0), !handles.contains(UInt32.max) else {
            throw Failure("Empty or invalid PTP handle list")
        }
        var infos: [UInt32: PTPObjectInfo] = [:]
        var count = 0

        @MainActor func fetch(_ id: UInt32, from child: UInt32? = nil) async throws -> PTPObjectInfo {
            try Task.checkCancellation()
            guard Date() < deadline else { throw Failure("Catalog timeout before handle \(id)") }
            if handles.contains(id) { count += 1 }
            do {
                let value = try await query(id, count)
                guard Date() < deadline else { throw Failure("Catalog timeout") }
                return value
            } catch {
                let source = child.map { "parent \($0) -> \(id)" } ?? "object \(id)"
                throw Failure("PTP \(source) (listed: \(handles.contains(id))): \(error)")
            }
        }

        for h in handles.sorted() {
            if infos[h] == nil { infos[h] = try await fetch(h) }
            guard let file = infos[h], !file.isFolder else { continue }
            var child = h
            var parent = file.parent
            var visited: Set<UInt32> = [h]
            while true {
                if parent == 0 || parent == UInt32.max { break }
                if parent == file.storageID {
                    // Storage ID as parent (iOS top-level folder). If an object also has this
                    // number, read it: a file cannot be a parent; a folder is ambiguous.
                    if handles.contains(parent) {
                        if infos[parent] == nil { infos[parent] = try await fetch(parent, from: child) }
                        if infos[parent]?.isFolder == true {
                            throw Failure("Ambiguous PTP parent \(parent): both the storage ID and a folder, file \(h)")
                        }
                    }
                    break
                }
                guard visited.insert(parent).inserted else {
                    throw Failure("PTP parent cycle \(child) -> \(parent), file \(h)")
                }
                guard visited.count <= 65 else {
                    throw Failure("PTP folder depth exceeds 64 at \(parent), file \(h)")
                }
                if infos[parent] == nil {
                    infos[parent] = try await fetch(parent, from: child)
                }
                guard let folder = infos[parent], folder.isFolder,
                      folder.storageID == file.storageID, !folder.filename.isEmpty,
                      !folder.filename.contains("/") else {
                    throw Failure("Invalid PTP folder \(parent) for child \(child), file \(h)")
                }
                child = parent
                parent = folder.parent
            }
        }
        return infos
    }
}
