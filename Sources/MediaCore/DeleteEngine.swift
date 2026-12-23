import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 사용자 승인 입력.
@MainActor
public protocol Confirmer: AnyObject {
    var isInteractive: Bool { get }
    func ask(_ prompt: String) async -> String?
}

public struct BlockedGroup: Codable, Equatable, Sendable {
    public var groupID: String
    public var reasons: [String]
}

public struct DeleteSummary: Codable, Sendable {
    public var candidateGroups = 0
    public var candidateFiles = 0
    public var alreadyDeletedGroups = 0
    public var blocked: [BlockedGroup] = []
    public var deletedFiles = 0
    public var failedFiles = 0
    public var unknownFiles = 0
    public var removalEventsConfirmed = 0
    public var groupsDeleted = 0
    public var groupsSkippedAfterApproval = 0
    public var approved = false
    public var dryRun = false
    public var stopReason: String?
}

/// 명세 11장: 모든 게이트를 통과한 그룹만, 한 그룹씩 순차적으로 삭제한다.
@MainActor
public final class DeleteEngine {
    let session: CameraSession
    let ctx: RunContext
    let confirmer: Confirmer
    let controlAuthorization: AuthorizationState
    let command: String
    public var deleteTimeout: TimeInterval = 120
    public var postDeleteSettle: TimeInterval = 1.0
    /// --auto-delete로 받은 장치 끝 4자리. 현재 장치와 일치할 때만 확인 문구 입력 없이 삭제한다.
    public var autoDeleteDeviceID: String?
    /// --each: 그룹마다 run을 호출하므로 안내/승인 기록은 처음 한 번만, 스냅샷은 호출자가 마지막에 저장한다.
    public var incremental = false
    public var preferFingerprint: Bool {
        get { verifier.preferFingerprint }
        set { verifier.preferFingerprint = newValue }
    }
    private var approvedOnce = false
    /// --trust-transfer: 전송 성공·크기 일치·이름 일치·저장 후 재해시 일치(V2)면 원본 재읽기(V3) 없이 삭제.
    public var trustTransfer = false
    private let verifier: SourceVerifier
    private let audit: DeletionAudit
    private var cancelled: Bool { ctx.cancel.isCancelled || Task.isCancelled }
    private var sourceCheckDescription: String {
        if trustTransfer { return "V2 transfer checks only (--trust-transfer skips reading the original)" }
        return preferFingerprint ? "fingerprint with full SHA-256 fallback" : "full source SHA-256 comparison"
    }

    // The manifest's group membership is immutable, even as record states change.
    private lazy var groupIndices: [String: [Int]] = {
        let groups = ctx.store.manifest.groups
        return Dictionary(grouping: groups.indices, by: { groups[$0].id })
    }()

    private func selectedGroups(_ ids: Set<String>?) -> [GroupRecord] {
        let groups = ctx.store.manifest.groups
        guard let ids else { return groups }
        return ids.flatMap { groupIndices[$0] ?? [] }.sorted().map { groups[$0] }
    }

    public init(session: CameraSession, context: RunContext, confirmer: Confirmer,
                controlAuthorization: AuthorizationState, command: String) {
        self.session = session
        self.ctx = context
        self.confirmer = confirmer
        self.controlAuthorization = controlAuthorization
        self.command = command
        self.audit = DeletionAudit(session: session)
        self.verifier = SourceVerifier(session: session, context: context)
    }

    // MARK: 게이트

    /// 세션·장치·카탈로그·볼륨 상태 게이트. 문제가 있으면 이유를 반환.
    func sessionGate() -> String? {
        if !session.isConnected { return "iPhone disconnected" }
        if session.isAccessRestricted { return "iPhone is locked" }
        if !session.canDeleteFiles { return "Device does not offer the file-deletion capability" }
        if !controlAuthorization.permitsAccess { return "Device control permission not granted (\(controlAuthorization.rawValue))" }
        if !session.device.hasStableID { return "Device identifier is not stable" }
        if !session.catalogCertified {
            return "iPhone catalog completeness not confirmed (\(session.catalogCertificationNote)) — related files may be missing, so nothing will be deleted"
        }
        if session.device.deviceKey != ctx.store.manifest.device.deviceKey {
            return "Current device does not match the device in the manifest"
        }
        do { try ctx.checkVolume() } catch { return "\(error)" }
        return nil
    }

    // MARK: 최신 목록 기준 그룹 구성 확인

    private var currentGroupsVersion: Int?
    private var currentGroups: [String: PlannedGroup] = [:]
    private var currentHandles: [String: String] = [:]
    private var objectIDs: [String: UInt32] = [:]
    /// ImageCaptureCore가 전달하지 않았고 이름으로도 관련 원본을 찾을 수 없는 파일(recordID, 이름, 크기).
    private var unrelatedDeviceOnly: [(id: String, name: String, bytes: Int64?)] = []

    /// 어느 원본에 딸린 파일인지 모르면 어떤 삭제로 함께 사라질지 알 수 없다.
    /// 그런 파일이 이 run에 백업되어 있지 않으면 아무것도 지우지 않는다.
    func unrelatedFilesGate() -> String? {
        do { try refreshCurrentGroups() } catch { return "Failed to refresh catalog: \(error)" }
        let missing = unrelatedDeviceOnly.filter { f in
            guard let r = ctx.store.record(f.id), r.state == .committed, let d = r.digest, d.bytes == f.bytes,
                  let rel = r.relativePath, let url = try? Posix.resolveInside(root: ctx.root, relative: rel),
                  let st = Posix.lstatInfo(url.path), Posix.isRegular(st.st_mode) else { return true }
            return Int64(st.st_size) != d.bytes
        }
        guard !missing.isEmpty else { return nil }
        return "Not backed up in this run, and the photo or video they belong to is unknown: \(missing.map(\.name).joined(separator: ", ")) — deleting other items could remove them"
    }

    // Keep only counters across the await. Holding a copy of removedHandles
    // would force a copy of the entire set on every removal.
    private struct RemovalBaseline {
        let added, renamed, removed, unknown: Int

        init?(_ changes: CatalogChanges, handles: [String]) {
            guard !handles.isEmpty, handles.allSatisfy({ !changes.removedHandles.contains($0) }) else { return nil }
            added = changes.addedCount
            renamed = changes.renamedCount
            removed = changes.removedHandles.count
            unknown = changes.unknownRemovedCount
        }

        func matches(_ changes: CatalogChanges, handles: [String]) -> Bool {
            changes.addedCount == added && changes.renamedCount == renamed &&
            changes.unknownRemovedCount == unknown && changes.removedHandles.count == removed + handles.count &&
            handles.allSatisfy { changes.removedHandles.contains($0) }
        }
    }

    /// 장치의 최신 목록으로 그룹을 다시 계산한다(이벤트가 있었을 때만).
    private func refreshCurrentGroups() throws {
        if currentGroupsVersion == session.catalogVersion { return }
        let tz = TimeZone(identifier: ctx.store.manifest.timeZoneID) ?? .current
        let files = try session.currentCatalog()
        _ = try CatalogScan.index(files)
        let plan = TransferPlanner.makePlan(device: session.device, files: files, timeZone: tz)
        objectIDs = [:]
        for file in files { objectIDs[file.handle] = file.ptpObjectHandle }
        currentHandles = [:]
        for file in plan.files { currentHandles[file.recordID] = file.handle }
        currentGroups = [:]
        for group in plan.groups { currentGroups[group.id] = group }
        func stemKey(_ f: SourceFile) -> String {
            f.folderPath.joined(separator: "/") + "/" + MediaCatalog.normalizedStem(f.name)
        }
        let deliveredStems = Set(files.filter { !$0.isDeviceOnly }.map(stemKey))
        let unrelated = Set(files.filter { $0.isDeviceOnly && !deliveredStems.contains(stemKey($0)) }.map(\.handle))
        unrelatedDeviceOnly = plan.files.filter { unrelated.contains($0.handle) }
            .map { (id: $0.recordID, name: $0.sourceName, bytes: $0.expectedBytes) }
        currentGroupsVersion = session.catalogVersion
    }

    /// 지우려는 그룹이 장치의 최신 목록에서도 정확히 같은 구성인지 확인한다.
    /// 늦게 도착한 MOV/AAE 등이 붙었거나, 구성 파일이 사라졌거나, 다른 항목으로 바뀌었으면 그 그룹만 차단한다.
    /// 상관없는 항목의 추가·제거는 영향을 주지 않는다.
    func compositionCheck(group: GroupRecord, mapping: [String: String]) -> String? {
        do { try refreshCurrentGroups() } catch { return "Failed to refresh catalog: \(error)" }
        guard let current = currentGroups[group.id] else {
            return "Group composition changed in the latest catalog (related files added/removed/renamed) — keeping source"
        }
        if Set(current.recordIDs) != Set(group.recordIDs) { return "Group files differ in the latest catalog — keeping source" }
        if !current.deleteBlockedReasons.isEmpty { return "Relationships unclear in the latest catalog: \(current.deleteBlockedReasons.joined(separator: "; "))" }
        for rid in group.recordIDs where currentHandles[rid] != mapping[rid] {
            return "Item objects changed in the latest catalog (re-exposed) — keeping source"
        }
        return nil
    }

    /// 매니페스트 기록과 로컬 파일 존재만으로 판단하는 정적 평가(다운로드 없음).
    func evaluate(group: GroupRecord, mapping: [String: String]) -> (candidate: Bool, alreadyDeleted: Bool, reasons: [String]) {
        var reasons = group.deleteBlockedReasons
        let records = group.recordIDs.compactMap { ctx.store.record($0) }
        if records.isEmpty || records.count != group.recordIDs.count || Set(group.recordIDs).count != records.count { reasons.append("Group has files not in the manifest") }
        if !records.isEmpty && records.allSatisfy({ $0.state == .deleted }) { return (false, true, []) }
        for r in records {
            switch r.state {
            case .committed, .deletePending: break
            case .deleteRequested, .deleteUnknown:
                reasons.append("\(r.sourceName): previous deletion result unknown — will not retry deletion automatically")
                continue
            case .deleted:
                reasons.append("\(r.sourceName): group is only partially deleted")
                continue
            default:
                reasons.append("\(r.sourceName): state \(r.state.rawValue) (not committed)")
                continue
            }
            if r.renamedByDevice { reasons.append("\(r.sourceName): device saved it under a different name/format") }
            guard let d = r.digest, let level = r.verificationLevel, level >= .v2 else {
                reasons.append("\(r.sourceName): insufficient verification level (\(r.verificationLevel?.rawValue ?? "none"))")
                continue
            }
            if r.expectedBytes != d.bytes { reasons.append("\(r.sourceName): source-reported size does not match backup size") }
            if mapping[r.id] == nil { reasons.append("\(r.sourceName): not found in the current catalog") }
            guard let rel = r.relativePath, let url = try? Posix.resolveInside(root: ctx.root, relative: rel),
                  let st = Posix.lstatInfo(url.path), Posix.isRegular(st.st_mode), Int64(st.st_size) == d.bytes else {
                reasons.append("\(r.sourceName): backup file is missing or has a different size")
                continue
            }
        }
        return (reasons.isEmpty, false, reasons)
    }

    // MARK: 실행

    public func run(mapping: [String: String], dryRun: Bool, onlyGroups: Set<String>? = nil) async -> (DeleteSummary, MediaError?) {
        var summary = DeleteSummary()
        summary.dryRun = dryRun

        if !dryRun, !session.catalogCertified, let gate = sessionGate() {
            summary.stopReason = gate
            ctx.output.info("Deletion gate not met: \(gate)")
            return (summary, .deletion(gate))
        }
        if !dryRun {
            if cancelled { return (summary, .cancelled) }
            do { try audit.checkEvents() } catch {
                summary.stopReason = String(describing: error)
                return (summary, .deletion(String(describing: error)))
            }
        }
        var candidates: [GroupRecord] = []
        for g in selectedGroups(onlyGroups) {
            let e = evaluate(group: g, mapping: mapping)
            if e.alreadyDeleted { summary.alreadyDeletedGroups += 1; continue }
            guard e.candidate else { summary.blocked.append(BlockedGroup(groupID: g.id, reasons: e.reasons)); continue }
            if let reason = compositionCheck(group: g, mapping: mapping) {
                summary.blocked.append(BlockedGroup(groupID: g.id, reasons: [reason]))
                continue
            }
            candidates.append(g)
        }
        summary.candidateGroups = candidates.count
        summary.candidateFiles = candidates.reduce(0) { $0 + $1.recordIDs.count }

        let gate = sessionGate()
        if !incremental { reportCandidates(summary, gate: gate) }
        else {
            for b in summary.blocked { ctx.output.info("  Deletion blocked \(b.groupID): \(b.reasons.joined(separator: "; "))") }
            if let gate { ctx.output.info("Deletion gate not met: \(gate)") }
        }

        if dryRun {
            ctx.output.info("Dry run. Actual deletion requires a backup re-hash and \(sourceCheckDescription).")
            return (summary, nil)
        }
        if let gate {
            summary.stopReason = gate
            return (summary, .deletion(gate))
        }
        if candidates.isEmpty {
            summary.stopReason = "No deletion candidates"
            return (summary, summary.blocked.isEmpty ? nil : .deletion("No groups can be deleted"))
        }
        if let reason = unrelatedFilesGate() {
            summary.stopReason = reason
            ctx.output.info("Deletion gate not met: \(reason)")
            return (summary, .deletion(reason))
        }
        if approvedOnce { return await deleteCandidates(candidates, mapping: mapping, summary: summary) }
        if cancelled { return (summary, .cancelled) }
        let phrase: String
        if let token = autoDeleteDeviceID {
            guard token.uppercased() == session.device.shortID else {
                let reason = "--auto-delete value (\(token)) does not match the current device (...\(session.device.shortID)) — keeping source"
                summary.stopReason = reason
                ctx.output.info(reason)
                return (summary, .deletion(reason))
            }
            phrase = "--auto-delete \(session.device.shortID)"
            ctx.output.info("""

            Auto-delete (--auto-delete \(session.device.shortID)): deleting \(incremental ? "groups as they are copied and verified" : "\(summary.candidateFiles) files / \(summary.candidateGroups) groups") from \(session.device.name) without confirmation.
            Checks before deletion include a backup re-hash, \(sourceCheckDescription), and group membership.
            Treat deletion as permanent. Recovery from Recently Deleted is not guaranteed.
            WARNING: If iCloud Photos is enabled, deletions may propagate to iCloud and your other devices.
            """)
        } else {
            guard confirmer.isInteractive else {
                let reason = "Cannot ask for confirmation in a non-interactive run — use --auto-delete <last 4 characters of device ID>"
                summary.stopReason = reason
                return (summary, .deletion(reason))
            }
            phrase = "DELETE \(summary.candidateFiles) \(session.device.shortID)"
            ctx.output.info("""

            Device: \(session.device.name) (ID: ...\(session.device.shortID), key \(session.device.deviceKey))
            Destination: \(ctx.root.path)
            Run: \(ctx.runID)
            Delete candidates: \(summary.candidateFiles) files in \(summary.candidateGroups) groups
            Blocked: \(summary.blocked.count) groups (source kept)
            WARNING: If iCloud Photos is enabled, deletions may propagate to iCloud and your other devices.
                     Treat deletion as permanent. Recovery from Recently Deleted is not guaranteed.
                     Each group requires a backup re-hash and \(sourceCheckDescription).
            """)
            let answer = await confirmer.ask("Type \(phrase) to continue: ")
            guard answer?.trimmingCharacters(in: .whitespacesAndNewlines) == phrase else {
                let reason = "User did not approve — keeping source"
                summary.stopReason = reason
                ctx.output.info(reason)
                return (summary, .deletion(reason))
            }
        }
        summary.approved = true
        do {
            try ctx.store.addApproval(ApprovalRecord(
                at: Date(), command: command, deviceKey: session.device.deviceKey,
                sessionGeneration: session.generation, volume: ctx.volume, planHash: ctx.store.manifest.planHash,
                candidateFiles: summary.candidateFiles, candidateGroups: summary.candidateGroups,
                confirmationPhrase: phrase, iCloudWarningShown: true))
        } catch {
            let reason = "Failed to record approval: \(error)"
            summary.stopReason = reason
            return (summary, .destination(reason))
        }
        approvedOnce = true
        return await deleteCandidates(candidates, mapping: mapping, summary: summary)
    }

    private func deleteCandidates(_ candidates: [GroupRecord], mapping: [String: String],
                                  summary initial: DeleteSummary) async -> (DeleteSummary, MediaError?) {
        var summary = initial
        summary.approved = true
        var deletedHandles = Set<String>()
        groups: for (gi, group) in candidates.enumerated() {
            if cancelled { summary.stopReason = "Cancelled by user"; break }
            if let gate = sessionGate() { summary.stopReason = gate; break }
            if !incremental { ctx.output.info("[Delete \(gi + 1)/\(candidates.count)] group \(group.id)") }
            let groupStarted = Date()

            // 승인 이후 재검증: 정적 조건, 백업 재해시, 소스 V3.
            let e = evaluate(group: group, mapping: mapping)
            guard e.candidate else {
                summary.blocked.append(BlockedGroup(groupID: group.id, reasons: e.reasons))
                summary.groupsSkippedAfterApproval += 1
                continue
            }
            // A previous request may have invalidated the cached catalog.
            if let reason = compositionCheck(group: group, mapping: mapping) {
                summary.blocked.append(BlockedGroup(groupID: group.id, reasons: [reason]))
                summary.groupsSkippedAfterApproval += 1
                ctx.output.info("  Blocked: \(reason)")
                continue
            }
            var records = group.recordIDs.compactMap { ctx.store.record($0) }
            let handles = records.compactMap { mapping[$0.id] }
            var targets: [String: UInt32] = [:]
            for handle in handles { targets[handle] = objectIDs[handle] }
            guard records.count == group.recordIDs.count, targets.count == records.count,
                  Set(targets.values).count == records.count else {
                summary.stopReason = "Missing or ambiguous deletion targets"
                break
            }

            logDetail("delete group \(group.id): files \(records.map { "\($0.sourceName) [\($0.id)]" }.joined(separator: ", ")), device object IDs \(targets.values.sorted())")
            var backups: [BackupIdentity] = []
            var verifyFailure: String?
            var hardStop = false
            for (r, handle) in zip(records, handles) {
                if cancelled { summary.stopReason = "Cancelled by user"; break groups }
                guard let path = r.relativePath, let digest = r.digest else {
                    summary.stopReason = "Missing backup path or hash"
                    break groups
                }
                do {
                    let backup = try BackupIdentity(root: ctx.root, relativePath: path, digest: digest)
                    let d = try await IntegrityVerifier.digestOffMain(at: backup.url, expectedBytes: digest.bytes, fromDisk: true)
                    logDetail("backup re-hash: \(backup.url.path): \(d.bytes) bytes, sha256 \(d.sha256) (recorded \(digest.sha256))")
                    if d != digest { verifyFailure = "\(r.sourceName): backup file hash does not match the record"; hardStop = true; break }
                    try backup.validate(root: ctx.root)
                    backups.append(backup)
                } catch {
                    verifyFailure = "\(r.sourceName): backup re-verification failed: \(error)"; hardStop = true; break
                }
                if cancelled { summary.stopReason = "Cancelled by user"; break groups }
                var updated = r
                updated.sourceSession = session.generation
                if trustTransfer {
                    updated.sourceVerificationMethod = "trusted-transfer"
                    updated.sourceVerifiedSession = nil
                    updated.verificationLevel = .v2
                } else {
                    let verifyStarted = Date()
                    let outcome = await verifier.verify(record: r, handle: handle)
                    if cancelled { summary.stopReason = "Cancelled by user"; break groups }
                    switch outcome {
                    case .match(let method):
                        updated.verificationLevel = .v3
                        updated.sourceVerifiedSession = session.generation
                        updated.sourceVerificationMethod = method
                        ctx.output.info("  Source check (\(method)) \(Format.seconds(Date().timeIntervalSince(verifyStarted))): \(r.sourceName)")
                    case .mismatch(let m):
                        verifyFailure = "\(r.sourceName): \(m)"; hardStop = true
                    case .unverifiable(let m):
                        verifyFailure = "\(r.sourceName): source cannot be verified: \(m)"
                    }
                }
                if verifyFailure != nil { break }
                do { try ctx.store.update(updated) } catch {
                    verifyFailure = "Failed to save record: \(error)"; hardStop = true
                }
            }
            if let verifyFailure {
                summary.blocked.append(BlockedGroup(groupID: group.id, reasons: [verifyFailure]))
                summary.groupsSkippedAfterApproval += 1
                ctx.output.info("  Blocked: \(verifyFailure)")
                logDetail("group \(group.id) blocked (hard stop \(hardStop)): \(verifyFailure)")
                try? ctx.store.note("deleteBlocked", "\(group.id): \(verifyFailure)")
                if hardStop {
                    summary.stopReason = "Verification mismatch; stopping all further deletions: \(verifyFailure)"
                    break
                }
                continue
            }
            do {
                try await audit.prepare(targets: targets, catalog: objectIDs)
                try audit.checkEvents()
            } catch {
                summary.stopReason = "Cannot establish pre-delete inventory: \(error)"
                break
            }
            if cancelled { summary.stopReason = "Cancelled by user"; break }
            if let gate = sessionGate() { summary.stopReason = gate; break }
            if let reason = compositionCheck(group: group, mapping: mapping) {
                summary.blocked.append(BlockedGroup(groupID: group.id, reasons: [reason]))
                summary.groupsSkippedAfterApproval += 1
                ctx.output.info("  Blocked: \(reason)")
                try? ctx.store.note("deleteBlocked", "\(group.id): \(reason)")
                continue
            }

            guard targets.allSatisfy({ objectIDs[$0.key] == $0.value }) else {
                summary.stopReason = "Device object IDs changed during verification"
                break
            }
            records = group.recordIDs.compactMap { ctx.store.record($0) }
            guard records.count == handles.count else { summary.stopReason = "Manifest changed"; break }
            do {
                for backup in backups { try backup.validate(root: ctx.root) }
                if cancelled { throw MediaError.cancelled }
                for var r in records { r.state = .deletePending; try ctx.store.update(r) }
                try ctx.store.note("deleteIntent", "group \(group.id): \(records.map(\.id).joined(separator: ","))")
                for var r in records { r.state = .deleteRequested; try ctx.store.update(r) }
                try ctx.store.syncLog(full: true)
            } catch {
                summary.stopReason = "Pre-delete check or intent logging failed: \(error)"
                break
            }

            // Recheck immediately before handing the request to the camera.
            do {
                if let reason = sessionGate() { throw MediaError.deletion(reason) }
                try audit.checkEvents()
                for backup in backups { try backup.validate(root: ctx.root) }
                if cancelled { throw MediaError.cancelled }
            } catch {
                summary.stopReason = "Deletion not submitted: \(error)"
                // Only roll back a request that was definitely never submitted.
                do {
                    try ctx.checkVolume()
                    for r in records { try ctx.store.update(r) }
                    try ctx.store.note("deleteNotSubmitted", "\(group.id): \(error)")
                } catch {
                    summary.stopReason = "Deletion not submitted. Failed to restore manifest: \(error)"
                }
                break
            }

            let before = RemovalBaseline(session.changes, handles: handles)
            let deleteStarted = Date()
            logDetail("delete request: group \(group.id), session handles \(handles), device object IDs \(handles.map { targets[$0].map(String.init) ?? "?" })")
            var outcome: DeleteOutcome
            do {
                outcome = try await session.deleteFiles(handles: handles, timeout: deleteTimeout)
            } catch {
                outcome = DeleteOutcome(callError: "\(error)")
            }

            logDetail(String(format: "delete response after %.2fs: succeeded %@, failed %@, call error %@",
                             Date().timeIntervalSince(deleteStarted), "\(outcome.succeeded.sorted())", "\(outcome.failed)", outcome.callError ?? "none"))
            let remaining: Set<UInt32>?
            do {
                remaining = try await audit.confirm(outcome, targets: targets, settle: postDeleteSettle)
                logDetail("delete audit: device now lists \(remaining?.count ?? -1) objects; targets still present: \(targets.values.filter { remaining?.contains($0) == true }.sorted())")
            } catch {
                remaining = nil
                summary.stopReason = "Cannot confirm deletion of \(group.id): \(error)"
                ctx.output.info("  WARNING: \(error). Stopping further deletions.")
            }

            var groupComplete = true
            for (record, h) in zip(records, handles) {
                var r = record
                let ok = outcome.succeeded.contains(h)
                let failReason = outcome.failed[h]
                let present = targets[h].flatMap { remaining?.contains($0) }
                if ok && failReason == nil && present == false {
                    r.state = .deleted
                    r.lastError = nil
                    summary.deletedFiles += 1
                    deletedHandles.insert(h)
                } else if let failReason, !ok, present == true {
                    r.state = .deleteFailed
                    r.lastError = failReason
                    summary.failedFiles += 1
                    groupComplete = false
                } else {
                    r.state = .deleteUnknown
                    r.lastError = summary.stopReason ?? (ok && present == true
                        ? "Device reported success but the object is still present"
                        : "Missing or contradictory deletion evidence")
                    summary.stopReason = summary.stopReason ?? r.lastError
                    summary.unknownFiles += 1
                    groupComplete = false
                }
                do { try ctx.store.update(r) } catch {
                    summary.stopReason = "Failed to record deletion result: \(error)"
                    groupComplete = false
                }
            }
            if groupComplete {
                summary.groupsDeleted += 1
                // Removing an entire verified group leaves the other groups intact.
                // On any additional or missing event, refresh from the device as usual.
                if before?.matches(session.changes, handles: handles) == true {
                    currentGroups[group.id] = nil
                    for id in group.recordIDs { currentHandles[id] = nil }
                    for handle in handles { objectIDs[handle] = nil }
                    currentGroupsVersion = session.catalogVersion
                } else {
                    currentGroupsVersion = nil
                }
                ctx.output.info("  Deleted from iPhone: \(group.id) (delete request \(Format.seconds(Date().timeIntervalSince(deleteStarted))), whole group \(Format.seconds(Date().timeIntervalSince(groupStarted))))")
            } else {
                summary.stopReason = summary.stopReason ?? "Deletion of group \(group.id) was incomplete; stopping further deletions"
                break
            }
        }

        let removed = session.changes.removedHandles
        summary.removalEventsConfirmed = deletedHandles.lazy.filter { removed.contains($0) }.count
        if !incremental {
            do { try ctx.store.checkpoint(full: true) } catch {
                let message = "Failed to save deletion results: \(error)"
                summary.stopReason = summary.stopReason ?? message
                return (summary, .destination(message))
            }
        }

        if cancelled { return (summary, .cancelled) }
        if summary.failedFiles > 0 || summary.unknownFiles > 0 || summary.stopReason != nil {
            return (summary, .deletion(summary.stopReason ?? "Some deletions failed or have unknown results"))
        }
        return (summary, nil)
    }

    private func reportCandidates(_ s: DeleteSummary, gate: String?) {
        ctx.output.info("Deletion candidates: \(s.candidateFiles) files / \(s.candidateGroups) groups, blocked: \(s.blocked.count) groups, already deleted: \(s.alreadyDeletedGroups) groups")
        for b in s.blocked.prefix(20) {
            ctx.output.info("  Blocked \(b.groupID): \(b.reasons.joined(separator: "; "))")
        }
        if s.blocked.count > 20 { ctx.output.info("  … and \(s.blocked.count - 20) more (see manifest)") }
        if let gate { ctx.output.info("Deletion gate not met: \(gate)") }
    }
}
