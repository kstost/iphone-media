import Foundation

/// 권한 상태(ImageCaptureCore의 ICAuthorizationStatus를 단순화).
public enum AuthorizationState: String, Codable, Sendable {
    case authorized, denied, restricted, notDetermined, unknown
    /// 조회 API가 없고 운영체제가 세션 사용 시점에 권한을 강제하는 경우(macOS).
    case systemManaged

    /// 진행해도 되는 상태인지. systemManaged는 실제 거부 시 장치 API가 오류를 반환한다.
    public var permitsAccess: Bool { self == .authorized || self == .systemManaged }
}

/// 카탈로그 완료 이후 관측된 변경. 삭제 게이트가 계획 이후 변화를 판단하는 데 사용한다.
public struct CatalogChanges: Equatable, Sendable {
    public var addedCount = 0
    public var renamedCount = 0
    /// 세션 핸들을 알 수 있는 제거 이벤트.
    public var removedHandles: Set<String> = []
    /// 핸들을 알 수 없는 제거 이벤트(스냅샷에 없던 항목 등).
    public var unknownRemovedCount = 0
    public init() {}
}

/// 삭제 요청의 항목별 결과. 요청 목록에 있었지만 어느 쪽에도 없는 항목은 결과 불명이다.
public struct DeleteOutcome: Sendable {
    public var succeeded: Set<String> = []
    public var failed: [String: String] = [:]
    public var callError: String?
    public init(succeeded: Set<String> = [], failed: [String: String] = [:], callError: String? = nil) {
        self.succeeded = succeeded
        self.failed = failed
        self.callError = callError
    }
}

/// 읽기 전용 카메라 세션. copy/verify 경로는 이 프로토콜만 사용한다.
@MainActor
public protocol CameraReading: AnyObject {
    var device: DeviceInfo { get }
    /// 세션 세대 번호. 재연결하면 바뀌며 이전 핸들은 무효가 된다.
    var generation: String { get }
    var isConnected: Bool { get }
    /// iPhone 잠김 등 접근 제한 상태.
    var isAccessRestricted: Bool { get }
    var changes: CatalogChanges { get }

    /// 완전한 카탈로그 이벤트와 이후 항목 추가가 멈출 때까지 기다린 뒤 스냅샷을 반환한다.
    /// progress에는 진행 상황 문장이 전달된다.
    /// certify=true: 삭제 가능성이 있어 iPhone 보고 목록과 파일 단위 대조로 완전성을 확인한다.
    func loadCatalog(timeout: TimeInterval, certify: Bool, progress: ((String) -> Void)?) async throws -> [SourceFile]
    /// directory에 다운로드하고 장치가 실제로 저장한 파일명을 반환한다.
    func download(handle: String, to directory: URL, noProgressTimeout: TimeInterval) async throws -> String
    /// 원격 파일 범위 읽기(V3 소스 검증용). 지원하지 않으면 오류를 던진다.
    func readData(handle: String, offset: Int64, length: Int) async throws -> Data
    /// iPhone이 계산해 제공하는 원본 파일 fingerprint(없으면 nil).
    func sourceFingerprint(handle: String) -> String?
    /// 같은 방식으로 계산한 로컬 파일 fingerprint(계산 불가면 nil).
    func localFingerprint(of url: URL, handle: String) -> String?
    /// 장치가 지금 노출하는 목록(확정 이후 추가·제거 반영). 같은 항목은 같은 핸들을 유지한다.
    func currentCatalog() throws -> [SourceFile]
    /// iPhone이 보고한 전체 객체가 모두 수신되었음이 확인되었는지(시간 추정 아님). false면 삭제 금지.
    var catalogCertified: Bool { get }
    var catalogCertificationNote: String { get }
    /// 추가/제거/이름변경 이벤트마다 증가. 최신 목록을 다시 계산할지 판단하는 데 쓴다.
    var catalogVersion: Int { get }
    func close() async
}

/// 삭제 기능. DeleteEngine만 이 프로토콜을 통해 삭제를 요청한다.
@MainActor
public protocol CameraDeleting: AnyObject {
    var canDeleteFiles: Bool { get }
    /// 기기에 직접 요청한 현재 PTP 객체 ID 목록. 삭제 응답과 별도로 검증한다.
    func deviceObjectHandles() async throws -> Set<UInt32>
    func deleteFiles(handles: [String], timeout: TimeInterval) async throws -> DeleteOutcome
}

public typealias CameraSession = CameraReading & CameraDeleting

/// Read-only raw PTP access: diagnostics (`ptp-info`) and copying files ImageCaptureCore does
/// not deliver. Never used for deletion.
@MainActor
public protocol PTPProbing: AnyObject {
    /// Waits for the content-catalog completion event only (no reconciliation).
    func waitForCatalogEvent(timeout: TimeInterval) async throws
    /// Sends one PTP command with no data-out phase. Returns the response code (nil if the
    /// response container was missing) and the data-in payload (possibly empty).
    func sendPTP(code: UInt16, params: [UInt32], timeout: TimeInterval) async throws -> (response: UInt16?, data: Data)
}

@MainActor
public protocol DeviceProvider: AnyObject {
    /// 콘텐츠(필수)와 제어(삭제 시) 권한을 확인·요청한다.
    func requestAuthorization(control: Bool) async throws -> (contents: AuthorizationState, control: AuthorizationState)
    func discover(timeout: TimeInterval) async throws -> [DeviceInfo]
    func openSession(deviceKey: String, timeout: TimeInterval) async throws -> CameraSession
    func shutdown()
}

/// ImageCaptureCore가 없는 플랫폼용.
@MainActor
public final class UnsupportedDeviceProvider: DeviceProvider {
    public init() {}
    public func requestAuthorization(control: Bool) async throws -> (contents: AuthorizationState, control: AuthorizationState) {
        throw MediaError.unsupportedPlatform
    }
    public func discover(timeout: TimeInterval) async throws -> [DeviceInfo] { throw MediaError.unsupportedPlatform }
    public func openSession(deviceKey: String, timeout: TimeInterval) async throws -> CameraSession {
        throw MediaError.unsupportedPlatform
    }
    public func shutdown() {}
}

@MainActor
public func makeDefaultDeviceProvider() -> DeviceProvider {
    #if canImport(ImageCaptureCore)
    return ImageCaptureDeviceProvider()
    #else
    return UnsupportedDeviceProvider()
    #endif
}
