import Foundation

/// 한 번만 통과시키는 플래그. 완료·취소·타임아웃 콜백의 중복 resume 방지에 사용.
public final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    public init() {}
    public func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// SIGINT 등으로 설정되는 취소 플래그. 새 작업 시작 전에 확인한다.
public final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    public init() {}
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

/// 콜백 기반 API를 async로 감싼다. 타임아웃과 늦은 콜백은 OnceFlag로 한 번만 반영된다.
@MainActor
func awaitCallback<T>(
    timeout: TimeInterval?,
    stage: String,
    _ start: (@escaping (Result<T, Error>) -> Void) -> Void
) async throws -> T {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
        let once = OnceFlag()
        let finish: (Result<T, Error>) -> Void = { result in
            if once.claim() { cont.resume(with: result) }
        }
        if let timeout {
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                finish(.failure(MediaError.timeout(stage)))
            }
        }
        start(finish)
    }
}

/// 무거운 동기 작업(해시 등)을 메인 액터 밖에서 실행한다.
func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await Task.detached(priority: .userInitiated) { try work() }.value
}
