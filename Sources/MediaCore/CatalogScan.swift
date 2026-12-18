import Foundation

@MainActor
protocol DeferredCatalogCheck: AnyObject {
    var allowEarlyCopy: Bool { get set }
    var checkPending: Bool { get }
    func finishCheck(timeout: TimeInterval, progress: ((String) -> Void)?) async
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
}

enum CatalogScan {
    enum Mode: Equatable {
        case copyOnly, allowEarlyCopy, verify, deferred(Int)
    }

    enum Result: Equatable {
        case pending(Int), certified(Int), uncertified(String)
    }

    // Only a stable, fully reconciled scan can authorize deletion. Never reuse
    // object information across scans or keep querying after invalidation.
    @MainActor
    static func check(_ source: CatalogSource, mode: Mode, deadline: Date,
                      progress: ((String) -> Void)? = nil) async -> Result {
        let version = source.catalogVersion
        if case .deferred(let expected) = mode, version != expected {
            return .uncertified("Device or catalog changed during copy")
        }

        @MainActor func validate() throws {
            try Task.checkCancellation()
            guard Date() < deadline else { throw Failure("Catalog deadline reached") }
            guard source.isConnected, !source.isAccessRestricted else { throw Failure("Disconnected or locked") }
            guard mode == .copyOnly || source.catalogVersion == version else {
                throw Failure("Catalog changed during verification")
            }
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

            if mode == .allowEarlyCopy && canPlan(device, received: source.receivedObjectHandles()) {
                return .pending(version)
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
            guard unresolved.isEmpty else {
                return .uncertified("\(unresolved.count) objects with unresolvable parent folder")
            }
            guard Set(files.map(\.path)).count == files.count else {
                return .uncertified("Ambiguous duplicate PTP file paths")
            }

            let received = try index(source.currentCatalog())
            guard received.count == files.count else { throw Failure("Different file counts in the two catalogs") }
            for file in files {
                guard let item = received[file.path], item.ptpObjectHandle == file.handle else {
                    throw Failure("Missing path or wrong object ID: \(file.path)")
                }
                if let size = file.size, let got = item.size, size != got {
                    throw Failure("File size mismatch: \(file.path)")
                }
            }
            try validate()
            let latest = try await source.deviceObjectHandles()
            try validate()
            guard latest == device else { return .uncertified("PTP object list changed during verification") }
            return .certified(files.count)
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
            while parent != 0 && parent != UInt32.max {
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
