import Foundation

/// One PTP baseline per engine and a fresh membership query after every request.
/// A device acknowledgement alone cannot establish what disappeared.
@MainActor
final class DeletionAudit {
    private let session: CameraSession
    private var inventory: Set<UInt32>?
    private var requested = Set<String>()
    private var checkedEventCount = 0
    private var observedAdditions = 0

    init(session: CameraSession) { self.session = session }

    private func readIDs() async throws -> Set<UInt32> {
        guard session.isConnected, !session.isAccessRestricted else {
            throw MediaError.deletion("Cannot check the device while disconnected or locked")
        }
        let ids = try await session.deviceObjectHandles()
        guard session.isConnected, !session.isAccessRestricted, !ids.contains(0), !ids.contains(.max) else {
            throw MediaError.deletion("Device unavailable or invalid PTP inventory")
        }
        return ids
    }

    func checkEvents() throws {
        let changes = session.changes
        guard changes.unknownRemovedCount == 0 else {
            throw MediaError.deletion("Unexpected removal of an unidentified item")
        }
        if changes.removedHandles.count != checkedEventCount {
            guard changes.removedHandles.isSubset(of: requested) else {
                throw MediaError.deletion("Unexpected removal outside the requested groups")
            }
            checkedEventCount = changes.removedHandles.count
        }
    }

    func prepare(targets: [String: UInt32], catalog: [String: UInt32]) async throws {
        try checkEvents()
        let ids = Set(targets.values)
        guard requested.isDisjoint(with: targets.keys) else {
            throw MediaError.deletion("Repeated deletion target in this session")
        }
        if inventory == nil || session.changes.addedCount != observedAdditions {
            let additions = session.changes.addedCount
            let latest = try await readIDs()
            if let inventory, !inventory.isSubset(of: latest) {
                throw MediaError.deletion("Unexpected removal between deletion requests")
            }
            guard catalog.values.allSatisfy({ latest.contains($0) }) else {
                throw MediaError.deletion("A catalog file is absent from the device inventory")
            }
            inventory = latest
            observedAdditions = additions
        }
        guard let inventory, !ids.isEmpty, ids.isSubset(of: inventory) else {
            throw MediaError.deletion("Deletion target missing from the device inventory")
        }
    }

    /// Check all IDs, including objects outside the user's filter. Only a stale
    /// positive result warrants one more read. Never issue another delete.
    func confirm(_ outcome: DeleteOutcome, targets: [String: UInt32], settle: TimeInterval) async throws -> Set<UInt32> {
        guard let before = inventory else { throw MediaError.deletion("Missing deletion baseline") }
        let handles = Set(targets.keys)
        let ids = Set(targets.values)
        requested.formUnion(handles)
        let successful = Set(outcome.succeeded.compactMap { targets[$0] })
        var after = try await readIDs()
        for attempt in 0...1 {
            // The common case adds exactly this group's events. Avoid
            // rescanning the history unless callbacks were late or missing.
            let changes = session.changes
            if changes.unknownRemovedCount == 0,
               changes.removedHandles.count == checkedEventCount + handles.count,
               handles.isSubset(of: changes.removedHandles), attempt == 0 {
                checkedEventCount = changes.removedHandles.count
            } else {
                try checkEvents()
            }
            if let unexpected = before.first(where: { !ids.contains($0) && !after.contains($0) }) {
                throw MediaError.deletion("Unexpected removal of PTP object \(unexpected) outside the requested group")
            }
            guard outcome.succeeded.isSubset(of: handles), Set(outcome.failed.keys).isSubset(of: handles) else {
                throw MediaError.deletion("Unexpected item in deletion response")
            }
            if let error = outcome.callError { throw MediaError.deletion("Device deletion error: \(error)") }
            if attempt == 0 && settle > 0 && !successful.isDisjoint(with: after) {
                try await Task.sleep(nanoseconds: UInt64(min(settle, 120) * 1_000_000_000))
                after = try await readIDs()
                continue
            }
            break
        }
        inventory = after
        return after
    }
}
