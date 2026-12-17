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
    private var requestedHandles: Set<String> = []
    private let verifier: SourceVerifier

    public init(session: CameraSession, context: RunContext, confirmer: Confirmer,
                controlAuthorization: AuthorizationState, command: String) {
        self.session = session
        self.ctx = context
        self.confirmer = confirmer
        self.controlAuthorization = controlAuthorization
        self.command = command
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
    private var currentGroups: [String: (recordIDs: Set<String>, handles: [String: String], blocked: [String])] = [:]

    /// 장치의 최신 목록으로 그룹을 다시 계산한다(이벤트가 있었을 때만).
    private func refreshCurrentGroups() throws {
        if currentGroupsVersion == session.catalogVersion { return }
        let tz = TimeZone(identifier: ctx.store.manifest.timeZoneID) ?? .current
        let plan = TransferPlanner.makePlan(device: session.device, files: try session.currentCatalog(), timeZone: tz)
        var handleOf: [String: String] = [:]
        for f in plan.files { handleOf[f.recordID] = f.handle }
        currentGroups = [:]
        for g in plan.groups {
            currentGroups[g.id] = (Set(g.recordIDs), handleOf.filter { g.recordIDs.contains($0.key) }, g.deleteBlockedReasons)
        }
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
        if current.recordIDs != Set(group.recordIDs) { return "Group files differ in the latest catalog — keeping source" }
        if !current.blocked.isEmpty { return "Relationships unclear in the latest catalog: \(current.blocked.joined(separator: "; "))" }
        for rid in group.recordIDs where current.handles[rid] != mapping[rid] {
            return "Item objects changed in the latest catalog (re-exposed) — keeping source"
        }
        return nil
    }

    /// 매니페스트 기록과 로컬 파일 존재만으로 판단하는 정적 평가(다운로드 없음).
    func evaluate(group: GroupRecord, mapping: [String: String]) -> (candidate: Bool, alreadyDeleted: Bool, reasons: [String]) {
        var reasons = group.deleteBlockedReasons
        let records = group.recordIDs.compactMap { ctx.store.record($0) }
        if records.count != group.recordIDs.count { reasons.append("Group has files not in the manifest") }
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
        let manifest = ctx.store.manifest

        var candidates: [GroupRecord] = []
        for g in manifest.groups where onlyGroups?.contains(g.id) ?? true {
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
            ctx.output.info("dry-run: the delete API was not called. In a real run, each group must pass a backup re-hash and source re-check (V3) again after approval.")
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
        if approvedOnce { return await deleteCandidates(candidates, mapping: mapping, summary: summary) }
        let phrase: String
        if let token = autoDeleteDeviceID {
            guard token.uppercased() == session.device.shortID else {
                summary.stopReason = "--auto-delete value (\(token)) does not match the current device (...\(session.device.shortID)) — keeping source"
                ctx.output.info(summary.stopReason!)
                return (summary, .deletion(summary.stopReason!))
            }
            phrase = "--auto-delete \(session.device.shortID)"
            ctx.output.info("""

            Auto-delete (--auto-delete \(session.device.shortID)): deleting \(incremental ? "groups as they are copied and verified" : "\(summary.candidateFiles) files / \(summary.candidateGroups) groups") from \(session.device.name) without confirmation.
            Right before deletion, each group goes through a backup re-hash, \(trustTransfer ? "a check of the transfer verification result (V2: success, size, name, post-save hash) — source re-read skipped (--trust-transfer)" : "an iPhone source check (V3: \(verifier.preferFingerprint ? "fingerprint first, full re-read on mismatch" : "full re-read"))"), and a group composition check.
            WARNING: If iCloud Photos is enabled, deletions may propagate to iCloud and your other devices.
            """)
        } else {
            guard confirmer.isInteractive else {
                summary.stopReason = "Cannot ask for confirmation in a non-interactive run — use --auto-delete <last 4 characters of device ID>"
                return (summary, .deletion(summary.stopReason!))
            }
            phrase = "DELETE \(summary.candidateFiles) \(session.device.shortID)"
            ctx.output.info("""

            Device: \(session.device.name) (ID: ...\(session.device.shortID), key \(session.device.deviceKey))
            Destination: \(ctx.root.path)
            Run: \(ctx.runID)
            Delete candidates: \(summary.candidateFiles) files in \(summary.candidateGroups) groups
            Blocked: \(summary.blocked.count) groups (source kept)
            WARNING: If iCloud Photos is enabled, deletions may propagate to iCloud and your other devices.
                     This tool does not empty 'Recently Deleted'.
                     Right before deletion, each group is re-checked with a backup re-hash and an iPhone source check (V3).
            """)
            let answer = await confirmer.ask("Type \(phrase) to continue: ")
            guard answer?.trimmingCharacters(in: .whitespacesAndNewlines) == phrase else {
                summary.stopReason = "User did not approve — keeping source"
                ctx.output.info(summary.stopReason!)
                return (summary, .deletion(summary.stopReason!))
            }
        }
        summary.approved = true
        do {
            try ctx.store.addApproval(ApprovalRecord(
                at: Date(), command: command, deviceKey: session.device.deviceKey,
                sessionGeneration: session.generation, volume: ctx.volume, planHash: manifest.planHash,
                candidateFiles: summary.candidateFiles, candidateGroups: summary.candidateGroups,
                confirmationPhrase: phrase, iCloudWarningShown: true))
        } catch {
            summary.stopReason = "Failed to record approval: \(error)"
            return (summary, .destination(summary.stopReason!))
        }
        approvedOnce = true
        return await deleteCandidates(candidates, mapping: mapping, summary: summary)
    }

    private func deleteCandidates(_ candidates: [GroupRecord], mapping: [String: String],
                                  summary initial: DeleteSummary) async -> (DeleteSummary, MediaError?) {
        var summary = initial
        summary.approved = true
        for (gi, group) in candidates.enumerated() {
            if ctx.cancel.isCancelled { summary.stopReason = "Cancelled by user"; break }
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
            var records = group.recordIDs.compactMap { ctx.store.record($0) }
            var verifyFailure: String?
            var hardStop = false
            for r in records {
                let url = try! Posix.resolveInside(root: ctx.root, relative: r.relativePath!)
                do {
                    let d = try await IntegrityVerifier.digestOffMain(at: url, expectedBytes: r.digest!.bytes)
                    if d != r.digest { verifyFailure = "\(r.sourceName): backup file hash does not match the record"; hardStop = true; break }
                } catch {
                    verifyFailure = "\(r.sourceName): backup re-verification failed: \(error)"; hardStop = true; break
                }
                if r.verificationLevel == .v3 && r.sourceVerifiedSession == session.generation { continue }
                if trustTransfer {
                    // evaluate()에서 V2 이상, 이름 변경 없음, 보고 크기 = 백업 크기를 이미 확인했다.
                    var u = r
                    u.sourceVerificationMethod = "trusted-transfer"
                    u.sourceSession = session.generation
                    do { try ctx.store.update(u) } catch { verifyFailure = "Failed to save record: \(error)"; hardStop = true }
                    if verifyFailure != nil { break }
                    continue
                }
                let verifyStarted = Date()
                switch await verifier.verify(record: r, handle: mapping[r.id]!) {
                case .match(let method):
                    var u = r
                    u.verificationLevel = .v3
                    u.sourceVerifiedSession = session.generation
                    u.sourceVerificationMethod = method
                    u.sourceSession = session.generation
                    do { try ctx.store.update(u) } catch {
                        verifyFailure = "Failed to save record: \(error)"; hardStop = true
                    }
                    ctx.output.info("  Source check (\(method)) \(Format.seconds(Date().timeIntervalSince(verifyStarted))): \(r.sourceName)")
                case .mismatch(let m):
                    verifyFailure = "\(r.sourceName): \(m)"; hardStop = true
                case .unverifiable(let m):
                    verifyFailure = "\(r.sourceName): source cannot be verified: \(m)"
                }
                if verifyFailure != nil { break }
            }
            if let verifyFailure {
                summary.blocked.append(BlockedGroup(groupID: group.id, reasons: [verifyFailure]))
                summary.groupsSkippedAfterApproval += 1
                ctx.output.info("  Blocked: \(verifyFailure)")
                try? ctx.store.note("deleteBlocked", "\(group.id): \(verifyFailure)")
                if hardStop {
                    summary.stopReason = "Verification mismatch; stopping all further deletions: \(verifyFailure)"
                    break
                }
                continue
            }
            if let gate = sessionGate() { summary.stopReason = gate; break }
            if let reason = compositionCheck(group: group, mapping: mapping) {
                summary.blocked.append(BlockedGroup(groupID: group.id, reasons: [reason]))
                summary.groupsSkippedAfterApproval += 1
                ctx.output.info("  Blocked: \(reason)")
                try? ctx.store.note("deleteBlocked", "\(group.id): \(reason)")
                continue
            }

            // 삭제 의도를 먼저 영속화한다.
            records = group.recordIDs.compactMap { ctx.store.record($0) }
            do {
                for var r in records { r.state = .deletePending; try ctx.store.update(r) }
                try ctx.store.note("deleteIntent", "group \(group.id): \(records.map(\.id).joined(separator: ","))")
                for var r in records { r.state = .deleteRequested; try ctx.store.update(r) }
                try ctx.store.syncLog(full: true)
            } catch {
                summary.stopReason = "Failed to record deletion intent: \(error)"
                break
            }

            let handles = records.map { mapping[$0.id]! }
            requestedHandles.formUnion(handles)
            let deleteStarted = Date()
            var outcome: DeleteOutcome
            do {
                outcome = try await session.deleteFiles(handles: handles, timeout: deleteTimeout)
            } catch {
                outcome = DeleteOutcome(callError: "\(error)")
            }

            var groupComplete = true
            for var r in ctx.store.manifest.records where group.recordIDs.contains(r.id) {
                let h = mapping[r.id]!
                let ok = outcome.succeeded.contains(h)
                let failReason = outcome.failed[h]
                if ok && failReason == nil {
                    r.state = .deleted
                    r.lastError = nil
                    summary.deletedFiles += 1
                } else if let failReason, !ok {
                    r.state = .deleteFailed
                    r.lastError = failReason
                    summary.failedFiles += 1
                    groupComplete = false
                } else {
                    r.state = .deleteUnknown
                    r.lastError = outcome.callError ?? "Not included in the deletion result, or the result was contradictory"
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
                ctx.output.info("  Deleted from iPhone: \(group.id) (delete request \(Format.seconds(Date().timeIntervalSince(deleteStarted))), whole group \(Format.seconds(Date().timeIntervalSince(groupStarted))))")
            } else {
                summary.stopReason = summary.stopReason ?? "Deletion of group \(group.id) was incomplete; stopping further deletions"
                break
            }
        }

        // 보조 확인: 제거 이벤트 대조(불완전 카탈로그에서 안 보인다는 이유로 상태를 바꾸지 않는다).
        if requestedHandles.count > 0 && postDeleteSettle > 0 {
            try? await Task.sleep(nanoseconds: UInt64(postDeleteSettle * 1_000_000_000))
        }
        let deletedHandles = Set(ctx.store.manifest.records.filter { $0.state == .deleted }.compactMap { mapping[$0.id] })
        summary.removalEventsConfirmed = deletedHandles.intersection(session.changes.removedHandles).count
        if !incremental { try? ctx.store.checkpoint(full: true) }

        if ctx.cancel.isCancelled { return (summary, .cancelled) }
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
