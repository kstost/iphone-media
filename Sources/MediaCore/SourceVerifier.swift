import Foundation

/// V3 검증: 현재 세션의 소스 바이트를 다시 읽어 확정된 백업의 해시와 비교한다.
/// 범위 읽기를 우선 시도하고, 지원되지 않으면 독립 staging 경로로 재다운로드한다.
@MainActor
public final class SourceVerifier {
    let session: CameraReading
    let ctx: RunContext
    public var chunkSize = 8 * 1024 * 1024
    /// true면 iPhone 제공 fingerprint가 로컬 백업과 일치할 때 전체 재읽기를 생략한다.
    /// 불일치·없음이면 전체 재읽기로 판정한다(fingerprint 불일치만으로 삭제/중지 판단을 하지 않음).
    public var preferFingerprint = false
    public var noProgressTimeout: TimeInterval = 120
    private var rangeReadUnsupported = false

    public init(session: CameraReading, context: RunContext) {
        self.session = session
        self.ctx = context
    }

    public enum Outcome: Equatable {
        case match(method: String)
        case mismatch(String)
        case unverifiable(String)
    }

    public func verify(record: MediaRecord, handle: String) async -> Outcome {
        let started = Date()
        let outcome = await verifyInner(record: record, handle: handle)
        logDetail(String(format: "source check: record %@ (%@): %@ in %.2fs", record.id, record.sourceName, "\(outcome)", Date().timeIntervalSince(started)))
        return outcome
    }

    private func verifyInner(record: MediaRecord, handle: String) async -> Outcome {
        guard let digest = record.digest, let expected = record.expectedBytes, expected == digest.bytes else {
            return .unverifiable("No recorded hash/size, or mismatch")
        }
        if preferFingerprint, let rel = record.relativePath,
           let url = try? Posix.resolveInside(root: ctx.root, relative: rel),
           let source = session.sourceFingerprint(handle: handle),
           let local = session.localFingerprint(of: url, handle: handle), source == local {
            return .match(method: "fingerprint")
        }
        if !rangeReadUnsupported {
            switch await viaRangeRead(handle: handle, expected: expected) {
            case .success(let hex):
                return hex == digest.sha256 ? .match(method: "range-read") : .mismatch("Source range-read hash differs from backup")
            case .failure(let reason):
                if case .unsupported = reason {
                    rangeReadUnsupported = true
                } else if case .failedAfterStart(let m) = reason {
                    return .unverifiable("Source range read failed: \(m)")
                }
            }
        }
        if ctx.cancel.isCancelled || Task.isCancelled { return .unverifiable("Cancelled") }
        return await viaRedownload(record: record, handle: handle, digest: digest)
    }

    private enum RangeFailure: Error {
        case unsupported
        case failedAfterStart(String)
    }

    private func viaRangeRead(handle: String, expected: Int64) async -> Result<String, RangeFailure> {
        var hasher = SHA256Hasher()
        var offset: Int64 = 0
        while offset < expected {
            if ctx.cancel.isCancelled || Task.isCancelled { return .failure(.failedAfterStart("Cancelled")) }
            let want = Int(min(Int64(chunkSize), expected - offset))
            let data: Data
            do {
                data = try await session.readData(handle: handle, offset: offset, length: want)
            } catch {
                return .failure(offset == 0 ? .unsupported : .failedAfterStart("\(error)"))
            }
            if data.isEmpty || data.count > want {
                return .failure(offset == 0 ? .unsupported : .failedAfterStart("Unexpected length \(data.count)"))
            }
            hasher.update(data: data)
            offset += Int64(data.count)
        }
        return .success(hasher.finalizeHex())
    }

    private func viaRedownload(record: MediaRecord, handle: String, digest: FileDigest) async -> Outcome {
        let dir: URL
        do { dir = try ctx.stagingDir(["v3-\(record.id)-\(UUID().uuidString.prefix(8))"]) } catch {
            return .unverifiable("Failed to create verification staging: \(error)")
        }
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let name = try await session.download(handle: handle, to: dir, noProgressTimeout: noProgressTimeout)
            try Posix.validateComponent(name)
            if name.precomposedStringWithCanonicalMapping != record.sourceName.precomposedStringWithCanonicalMapping {
                return .unverifiable("Re-downloaded file name differs (possible conversion): \(name)")
            }
            let again = try await IntegrityVerifier.digestOffMain(at: dir.appendingPathComponent(name),
                                                                  expectedBytes: digest.bytes)
            return again == digest ? .match(method: "re-download") : .mismatch("Re-downloaded hash differs from backup")
        } catch let e as VerificationError {
            if case .sizeMismatch = e { return .mismatch(e.description) }
            return .unverifiable(e.description)
        } catch {
            return .unverifiable("Re-download failed: \(error)")
        }
    }
}
