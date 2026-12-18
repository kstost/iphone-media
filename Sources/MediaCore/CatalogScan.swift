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
}

enum CatalogScan {
    enum Mode: Equatable {
        case copyOnly, allowEarlyCopy, verify, deferred(Int)
    }

    enum Result: Equatable {
        case pending(Int), certified(Int), uncertified(String)
    }

    // Only a fully reconciled scan can authorize deletion. ImageCaptureCore keeps delivering
    // items after its completion event, so additions during the scan are allowed; the
    // reconciliation uses the final received catalog, the device handle list must be identical
    // at start and end, and the received catalog must not change between its snapshot and the
    // final handle query. A plan made earlier is protected by the per-group composition check
    // right before each deletion.
    @MainActor
    static func check(_ source: CatalogSource, mode: Mode, deadline: Date,
                      progress: ((String) -> Void)? = nil) async -> Result {
        let started = Date()
        logDetail("catalog check start: mode \(mode), received items \(source.receivedItemCount()), deadline in \(Int(deadline.timeIntervalSinceNow))s")
        let result = await checkInner(source, mode: mode, deadline: deadline, progress: progress)
        logDetail(String(format: "catalog check result after %.1fs: %@", Date().timeIntervalSince(started), "\(result)"))
        return result
    }

    @MainActor
    private static func checkInner(_ source: CatalogSource, mode: Mode, deadline: Date,
                                   progress: ((String) -> Void)? = nil) async -> Result {
        @MainActor func validate() throws {
            try Task.checkCancellation()
            guard Date() < deadline else { throw Failure("Catalog deadline reached") }
            guard source.isConnected, !source.isAccessRestricted else { throw Failure("Disconnected or locked") }
        }

        do {
            try validate()
            let device = try await source.deviceObjectHandles()
            try validate()
            if mode == .copyOnly {
                var observed: Int?
                var count = 0
                var lastReport = Date.distantPast
                while true {
                    if observed != source.catalogVersion {
                        observed = source.catalogVersion
                        count = source.receivedItemCount()
                    }
                    if count >= device.count { break }
                    if Date().timeIntervalSince(lastReport) >= 5 {
                        progress?("  Receiving catalog: \(count) of \(device.count) reported by the iPhone received")
                        lastReport = Date()
                    }
                    try await Task.sleep(nanoseconds: 500_000_000)
                    try validate()
                }
                return .uncertified("File-level reconciliation skipped (command does not delete)")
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
            // Every device file must be received, except .DAT files ImageCaptureCore does not
            // expose (user decision; seen: DCIM/202611_a/STYEA1697.DAT while four other .DAT
            // files were exposed). Exposed .DAT files are matched like any other file.
            let required = files.filter { !ignoredInMatch($0.path) }
            func path(_ f: SourceFile) -> String { CatalogReconciler.norm((f.folderPath + [f.name]).joined(separator: "/")) }
            func neighbours(_ h: UInt32) -> String {
                (max(h, 3) - 3 ... min(h, UInt32.max - 3) + 3).filter { $0 != h }.compactMap { n in
                    infos[n].map { "\(n) \($0.filename)\($0.isFolder ? "/" : "")" }
                }.joined(separator: ", ")
            }

            // ImageCaptureCore can still be delivering items (seen: 9,993 of 18,681 files after the
            // 4-minute scan). Wait until every required file has arrived, bounded only by the
            // catalog deadline; the match below decides, not the wait.
            var waitReport = Date.distantPast
            var waitStarted: Date?
            var snapshot: [SourceFile]
            var snapshotVersion: Int
            while true {
                snapshotVersion = source.catalogVersion
                snapshot = try source.currentCatalog()
                _ = try indexByPath(snapshot) // duplicates or invalid entries fail now, not at the deadline
                let got = Set(snapshot.map(path))
                let missing = required.filter { !got.contains($0.path) }
                // Enough files received but some still absent: a mismatch, not late delivery.
                // (.DAT files do not count here, so exposed .DAT files cannot cut a real wait short.)
                let receivedRequiredKind = snapshot.filter { !ignoredInMatch(path($0)) }.count
                if missing.isEmpty || receivedRequiredKind >= required.count { break }
                if waitStarted == nil { waitStarted = Date() }
                if Date().timeIntervalSince(waitReport) >= 5 {
                    progress?("  Waiting for ImageCaptureCore to deliver the rest of the catalog: \(required.count - missing.count) of \(required.count) files")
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
            if let waitStarted {
                progress?(String(format: "  All required files delivered after waiting %.0fs", Date().timeIntervalSince(waitStarted)))
            }

            // Match by path, name and size. ImageCaptureCore may report object ID 0 for every
            // item (seen on iOS 27); if it does report one, it must equal the device's.
            let received = try indexByPath(snapshot)
            var resolved: [String: UInt32] = [:]
            var notExposed: [CatalogReconciler.DeviceFile] = []
            for file in files {
                guard let item = received[file.path] else {
                    if ignoredInMatch(file.path) { notExposed.append(file); continue }
                    throw Failure("Missing path: \(file.path)")
                }
                if let id = item.ptpObjectHandle, id != file.handle {
                    throw Failure("Wrong object ID: \(file.path)")
                }
                if let size = file.size, let got = item.size, size != got {
                    throw Failure("File size mismatch: \(file.path)")
                }
                resolved[item.handle] = file.handle
            }
            logDetail("match: \(resolved.count) files matched by path/size, \(notExposed.count) not exposed, received \(received.count)")
            guard resolved.count == received.count else {
                throw Failure("Received catalog has \(received.count - resolved.count) files the iPhone does not report (device \(files.count), received \(received.count))")
            }
            for f in notExposed.sorted(by: { $0.path < $1.path }) {
                progress?("  Not matched (not exposed by ImageCaptureCore; never deleted by this tool): \(f.path) (\(f.size.map { Format.bytes($0) } ?? "size unknown"), PTP object \(f.handle))")
                progress?("      neighbours: " + neighbours(f.handle))
            }
            try validate()
            let latest = try await source.deviceObjectHandles()
            try validate()
            guard latest == device else { return .uncertified("PTP object list changed during verification") }
            guard source.catalogVersion == snapshotVersion else {
                return .uncertified("Received catalog changed during the final check")
            }
            source.assignObjectIDs(resolved)
            return .certified(resolved.count)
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

    /// File types left out of the completeness match (see `check`). Lower-case extensions.
    static let unmatchedExtensions: Set<String> = ["dat"]

    static func ignoredInMatch(_ path: String) -> Bool {
        unmatchedExtensions.contains((path as NSString).pathExtension.lowercased())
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
