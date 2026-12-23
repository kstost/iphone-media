import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 실행 단위 공용 문맥.
public final class RunContext {
    public let root: URL
    public let store: ManifestStore
    public let volume: VolumeIdentity
    public let output: Output
    public let cancel: CancellationFlag

    public init(root: URL, store: ManifestStore, volume: VolumeIdentity, output: Output, cancel: CancellationFlag) {
        self.root = root
        self.store = store
        self.volume = volume
        self.output = output
        self.cancel = cancel
    }

    var runID: String { store.runID }

    func checkVolume() throws { try VolumeGuard.check(root, expected: volume) }

    func stagingDir(_ parts: [String]) throws -> URL {
        try Posix.makeDirectories(root: root, [".iphone-media", "staging", runID] + parts, mode: 0o700)
    }

    /// 실패한 임시 파일을 지우지 않고 격리한다.
    func quarantine(_ dir: URL, label: String) {
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        do {
            let q = try Posix.makeDirectories(root: root, [".iphone-media", "quarantine", runID], mode: 0o700)
            let dest = q.appendingPathComponent("\(label)-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(4))")
            try FileManager.default.moveItem(at: dir, to: dest)
        } catch {
            output.info("  Warning: failed to quarantine temporary files (\(dir.path)): \(error)")
        }
    }
}

public struct CopySummary: Codable, Sendable {
    public var planned = 0
    public var committed = 0
    public var alreadyCommitted = 0
    public var failed = 0
    public var notAttempted = 0
    public var renamedByDevice = 0
    public var bytesCopied: Int64 = 0
    public var abortReason: String?
}

/// 다운로드 → 임시 경로 검증 → 동기화 → 덮어쓰기 없는 확정 → 재해시(V2).
/// 이 엔진은 CameraReading만 사용하며 삭제 경로에 접근하지 않는다.
@MainActor
public final class TransferEngine {
    let session: CameraReading
    let ctx: RunContext
    public var maxRetries = 2
    public var noProgressTimeout: TimeInterval = 120

    public init(session: CameraReading, context: RunContext) {
        self.session = session
        self.ctx = context
    }

    /// mapping: recordID → 현재 세션 핸들
    public func copy(recordIDs: [String], mapping: [String: String], checkpointAtEnd: Bool = true) async -> (CopySummary, MediaError?) {
        var summary = CopySummary()
        summary.planned = recordIDs.count
        var fatal: MediaError?
        for (n, rid) in recordIDs.enumerated() {
            guard var record = ctx.store.record(rid) else { continue }
            if record.state == .committed || record.state.isDeletePhase {
                summary.alreadyCommitted += 1
                continue
            }
            if ctx.cancel.isCancelled { fatal = .cancelled; break }
            guard let handle = mapping[rid] else {
                record.state = .copyFailed
                record.lastError = "No matching item found in the current catalog"
                try? ctx.store.update(record)
                summary.failed += 1
                continue
            }
            ctx.output.info("[\(n + 1)/\(recordIDs.count)] \(record.sourceName) (\(Format.bytes(record.expectedBytes)))")
            let started = Date()
            do {
                let result = try await transferOne(record: record, handle: handle)
                if result.state == .committed {
                    summary.committed += 1
                    summary.bytesCopied += result.digest?.bytes ?? 0
                    if result.renamedByDevice { summary.renamedByDevice += 1 }
                    ctx.output.info("  Committed: \(result.relativePath ?? "?") [\(result.verificationLevel?.rawValue ?? "-")] \(Format.seconds(Date().timeIntervalSince(started)))")
                } else {
                    summary.failed += 1
                    ctx.output.info("  Failed: \(result.lastError ?? "?")")
                }
            } catch let e as MediaError {
                fatal = e
                break
            } catch {
                fatal = .transfer("\(error)")
                break
            }
        }
        summary.notAttempted = recordIDs.count - summary.committed - summary.alreadyCommitted - summary.failed
        if let fatal { summary.abortReason = fatal.description }
        if checkpointAtEnd {
            do { try ctx.store.checkpoint(full: true) } catch {
                return (summary, fatal ?? (error as? MediaError) ?? .destination("\(error)"))
            }
        }
        return (summary, fatal)
    }

    /// 한 파일을 처리한다. 파일 단위 실패는 copyFailed 레코드로 반환하고,
    /// 계속 진행하면 안 되는 오류(볼륨 변경, 연결 끊김, 디스크 부족, 잠김, 취소)는 throw한다.
    func transferOne(record initial: MediaRecord, handle: String) async throws -> MediaRecord {
        var record = initial
        record.sourceSession = session.generation
        var lastError = "unknown"

        for attempt in 0...maxRetries {
            if attempt > 0 {
                if ctx.cancel.isCancelled { throw MediaError.cancelled }
                ctx.output.info("  Retry \(attempt)/\(maxRetries)")
            }
            try ctx.checkVolume()
            guard session.isConnected else { throw MediaError.device("iPhone disconnected") }
            guard !session.isAccessRestricted else { throw MediaError.device("iPhone is locked. Unlock it and run resume") }

            record.attempts += 1
            record.state = .downloading
            record.lastError = nil
            try ctx.store.update(record)

            let attemptDir = try ctx.stagingDir([record.id, "a\(record.attempts)"])
            logDetail("transfer start: record \(record.id), source \(record.sourceName), session handle \(handle), expected \(record.expectedBytes.map(String.init) ?? "?") bytes, attempt \(record.attempts), staging \(attemptDir.path)")
            do {
                let committed = try await attemptTransfer(record: record, handle: handle, stagingDir: attemptDir)
                try? FileManager.default.removeItem(at: attemptDir.deletingLastPathComponent())
                return committed
            } catch let e as MediaError {
                ctx.quarantine(attemptDir, label: "\(record.id)-a\(record.attempts)")
                logDetail("transfer stopped: record \(record.id): \(e)")
                throw e
            } catch let e as AttemptFailure {
                ctx.quarantine(attemptDir, label: "\(record.id)-a\(record.attempts)")
                logDetail("transfer attempt failed: record \(record.id), retryable \(e.retryable): \(e.message)")
                lastError = e.message
                if !e.retryable { break }
            } catch {
                ctx.quarantine(attemptDir, label: "\(record.id)-a\(record.attempts)")
                if let fs = error as? FSError, fs.isDiskFull { throw MediaError.destination("Out of disk space: \(fs)") }
                if !session.isConnected { throw MediaError.device("iPhone disconnected: \(error)") }
                if session.isAccessRestricted { throw MediaError.device("iPhone locked: \(error)") }
                if Self.isNonRetryable(error) { throw MediaError.transfer("Non-retryable error: \(error)") }
                lastError = "\(error)"
            }
        }
        record.state = .copyFailed
        record.lastError = lastError
        logDetail("transfer failed for good: record \(record.id): \(lastError)")
        try ctx.store.update(record)
        return record
    }

    struct AttemptFailure: Error {
        let message: String
        let retryable: Bool
    }

    static func isNonRetryable(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain && (ns.code == Int(ENOSPC) || ns.code == Int(EACCES) || ns.code == Int(EPERM)) {
            return true
        }
        if case MediaError.authorization = error { return true }
        return false
    }

    private func attemptTransfer(record initial: MediaRecord, handle: String, stagingDir: URL) async throws -> MediaRecord {
        var record = initial
        let returnedName: String
        let downloadStarted = Date()
        do {
            returnedName = try await session.download(handle: handle, to: stagingDir, noProgressTimeout: noProgressTimeout)
            logDetail(String(format: "download done: record %@ -> %@ in %.2fs", record.id, returnedName, Date().timeIntervalSince(downloadStarted)))
        } catch {
            logDetail("download error: record \(record.id): \(error) (connected \(session.isConnected), restricted \(session.isAccessRestricted))")
            if !session.isConnected { throw MediaError.device("iPhone disconnected: \(error)") }
            if session.isAccessRestricted { throw MediaError.device("iPhone locked: \(error)") }
            if case MediaError.catalog(let m) = error { throw AttemptFailure(message: m, retryable: false) }
            if case MediaError.authorization(let m) = error { throw MediaError.authorization(m) }
            if let fs = error as? FSError, fs.isDiskFull { throw MediaError.destination("Out of disk space: \(fs)") }
            if Self.isNonRetryable(error) { throw MediaError.transfer("Non-retryable error: \(error)") }
            throw AttemptFailure(message: "Download failed: \(error)", retryable: true)
        }

        // 반환 파일명 검증: 경로 구분자, "..", 빈 이름, 디렉터리 밖 참조 거부.
        guard (try? Posix.validateComponent(returnedName)) != nil else {
            throw AttemptFailure(message: "Unsafe file name returned by device: \(returnedName)", retryable: false)
        }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) ?? []
        let visible = entries.filter { $0 != ".DS_Store" }
        guard visible == [returnedName] else {
            throw AttemptFailure(message: "Ambiguous download result (expected \(returnedName), got \(visible))", retryable: true)
        }
        let staged = stagingDir.appendingPathComponent(returnedName)

        let renamed = returnedName.precomposedStringWithCanonicalMapping
            != initial.sourceName.precomposedStringWithCanonicalMapping
        record.renamedByDevice = renamed

        // V1: 크기 일치 + 로컬 해시. 이름이 바뀌었다면(변환 가능성) 크기 비교는 의미가 없으므로 V0로 둔다.
        let digest: FileDigest
        do {
            digest = try await IntegrityVerifier.digestOffMain(at: staged, expectedBytes: renamed ? nil : record.expectedBytes)
        } catch let e as VerificationError {
            throw AttemptFailure(message: e.description, retryable: true)
        }
        let baseLevel: VerificationLevel = (!renamed && record.expectedBytes != nil) ? .v1 : .v0
        logDetail("staged: record \(record.id), \(digest.bytes) bytes, sha256 \(digest.sha256), renamed by device \(renamed), level \(baseLevel.rawValue)")
        record.digest = digest
        record.verificationLevel = baseLevel
        record.state = .staged
        try ctx.store.update(record)

        try Posix.sync(staged, full: true)

        // 최종 경로 결정(이름이 바뀐 경우 장치가 준 이름 사용)
        var finalRel = record.plannedPath
        if renamed {
            var parts = finalRel.split(separator: "/").map(String.init)
            parts[parts.count - 1] = TransferPlanner.safeComponent(returnedName)
            finalRel = parts.joined(separator: "/")
        }
        let finalURL = try Posix.resolveInside(root: ctx.root, relative: finalRel)
        let dirParts = finalRel.split(separator: "/").map(String.init).dropLast()

        try ctx.checkVolume()
        let finalDir = try Posix.makeDirectories(root: ctx.root, Array(dirParts))
        do {
            try Posix.moveNoClobber(from: staged, to: finalURL)
        } catch FSError.destinationExists {
            // 이전 실행에서 이미 확정된 파일일 수 있다. 내용이 같을 때만 수용.
            let existing: FileDigest
            do { existing = try await IntegrityVerifier.digestOffMain(at: finalURL) } catch {
                throw AttemptFailure(message: "Failed to check existing file: \(error)", retryable: false)
            }
            guard existing == digest else {
                throw AttemptFailure(message: "Destination already has a different file with the same name: \(finalRel)", retryable: false)
            }
            // The earlier copy may have been interrupted before it was synced.
            try Posix.sync(finalURL, full: true)
            try? FileManager.default.removeItem(at: staged)
            ctx.output.info("  Already exists with identical content")
        }
        try Posix.sync(finalDir, full: true)
        try Posix.ensureNoSymlinkParents(root: ctx.root, relative: finalRel)

        // V2: 최종 파일 재읽기
        let again: FileDigest
        do { again = try await IntegrityVerifier.digestOffMain(at: finalURL, expectedBytes: digest.bytes, fromDisk: true) } catch {
            throw AttemptFailure(message: "Final file re-verification failed: \(error)", retryable: false)
        }
        guard again == digest else {
            throw AttemptFailure(message: "Final file hash mismatch", retryable: false)
        }
        logDetail("committed: record \(record.id) at \(finalURL.path), re-read sha256 matches")
        record.relativePath = finalRel
        record.state = .verified
        try ctx.store.update(record)
        record.verificationLevel = baseLevel == .v1 ? .v2 : .v0
        record.state = .committed
        try ctx.store.update(record)
        return record
    }
}

extension RecordState {
    var isDeletePhase: Bool {
        switch self {
        case .deletePending, .deleteRequested, .deleted, .deleteFailed, .deleteUnknown: return true
        default: return false
        }
    }
}
