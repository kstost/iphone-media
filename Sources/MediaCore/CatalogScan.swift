import Foundation

@MainActor
protocol DeferredCatalogCheck: AnyObject {
    var allowEarlyCopy: Bool { get set }
    var checkPending: Bool { get }
    func finishCheck(timeout: TimeInterval, progress: ((String) -> Void)?) async
}

enum CatalogScan {
    static func canPlan(_ device: Set<UInt32>, received: [UInt32]) -> Bool {
        !device.isEmpty && !device.contains(0) && !device.contains(UInt32.max)
            && device.count == received.count && Set(received) == device
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    // Resolve ancestors immediately. A folder omitted from the handle list must
    // be readable by ID, on the same storage and unchanged on a second read.
    @MainActor
    static func read(_ handles: Set<UInt32>, deadline: Date,
                     query: (UInt32, Int) async throws -> PTPObjectInfo) async throws
        -> [UInt32: PTPObjectInfo] {
        guard !handles.isEmpty, !handles.contains(0), !handles.contains(UInt32.max) else {
            throw Failure("Empty or invalid PTP handle list")
        }
        var infos: [UInt32: PTPObjectInfo] = [:]
        var extra = Set<UInt32>()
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
                    if !handles.contains(parent) { extra.insert(parent) }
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
        for id in extra.sorted() {
            let again = try await fetch(id)
            guard infos[id] == again else { throw Failure("PTP parent \(id) changed during scan") }
        }
        return infos
    }
}
