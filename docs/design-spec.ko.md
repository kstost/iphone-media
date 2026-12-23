# iPhone 미디어 USB 백업 및 안전한 삭제 CLI 구현 명세

- 작성 기준: 2026-12-17
- 대상: macOS에서 USB로 연결한 본인 소유 또는 접근 권한이 있는 iPhone
- 기술: Swift, Apple 공개 프레임워크, macOS 시스템 API
- 문서 성격: 개발 설계 및 핵심 코드 예제. 완성된 실행 파일이나 실기기 검증 결과는 아님.

## 1. 목표와 핵심 결정

Mac 터미널에서 iPhone이 USB로 제공하는 사진·동영상 및 관련 파일을 열거하고, 지정한 로컬 폴더 또는 외장 SSD에 복사한 뒤 검증된 항목에 한해 iPhone에서 삭제하는 CLI를 구현한다.

**Homebrew, macFUSE, ifuse, libimobiledevice, Python 패키지, 외부 Swift 패키지를 사용하지 않는다.** 빌드에는 Apple 공식 Xcode Command Line Tools가 필요할 수 있지만, 실행 시에는 서드파티 라이브러리가 필요하지 않다. `cp`, `rsync`만으로는 iPhone 미디어에 직접 접근할 수 없으므로 `ImageCaptureCore`를 사용한다.

가장 중요한 설계 결정은 복사와 삭제를 분리하는 것이다. Apple API에는 다운로드 완료 후 자동 삭제 옵션이 있지만, 프로그램 자체의 검증 및 복구 기록 작성보다 먼저 삭제가 수행될 수 있으므로 사용하지 않는다. 기본 동작은 복사만 수행하며, 명시적인 `move` 또는 `delete` 요청에서만 삭제를 허용한다.

### 1.1 범위와 한계

| 대상 | 지원 방침 |
|---|---|
| USB에서 노출되는 HEIC/JPEG/PNG/DNG/MOV/MP4 등 | 원본 형식 우선, 바이트 단위 복사 |
| Live Photo, RAW+JPEG, 편집 관련 AAE 등 | 관련 파일을 그룹으로 보존, 그룹 검증 전 삭제 금지 |
| 대용량 동영상 | 파일 기반 스트리밍 검증, 전체를 RAM에 올리지 않음 |
| 외장 SSD | 마운트 및 볼륨 식별 확인 후 직접 저장 |
| iCloud에만 있는 원본, 잠긴 가려진 앨범 등 | USB 목록에 없을 수 있음; 전체 보관함 백업을 보장하지 않음 |
| 앨범 분류, 즐겨찾기, 얼굴 인식, 편집 이력 전체 | 사진 보관함 DB 수준의 백업이 아니므로 보장하지 않음 |
| 최근 삭제된 항목 비우기 | 공개 API로 보장할 수 없어 구현 범위에서 제외 |

> **중요:** iCloud 사진을 사용 중인 iPhone에서 삭제가 가능하더라도 삭제가 iCloud 및 다른 기기로 동기화될 수 있다. iCloud 사진을 유지하면서 iPhone 공간만 확보하려는 목적이라면 저장 공간 최적화를 사용하는 편이 적합하다. CLI에서 iCloud 활성화 여부를 확실히 조회할 수 있다고 가정하지 않는다.

## 2. 개발 환경 및 빌드

설계상 초기 지원 기준은 macOS 14 이상으로 잡고, 실제 SDK의 API availability 및 iOS 조합을 확인해 최종 지원 범위를 확정한다.

```bash
sw_vers
xcode-select -p
swift --version
xcrun --sdk macosx --show-sdk-path
# 개발 도구가 없는 경우에만
xcode-select --install
```

Swift Package Manager는 Apple 개발 도구에 포함되며 외부 패키지 없이 사용 가능하다.

```bash
mkdir iphone-media && cd iphone-media
swift package init --type executable
swift build -c release
swift test
.build/release/iphone-media --help
```

예시 `Package.swift` (Swift 5.9 언어 모드로 시작하고 Swift 6 엄격 동시성 대응은 후속 단계에서 진행):

```swift
// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "iphone-media",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "iphone-media", targets: ["iPhoneMediaCLI"])],
    dependencies: [],
    targets: [
        .target(name: "MediaCore", linkerSettings: [
            .linkedFramework("ImageCaptureCore"),
            .linkedFramework("CryptoKit")
        ]),
        .executableTarget(name: "iPhoneMediaCLI", dependencies: ["MediaCore"]),
        .testTarget(name: "MediaCoreTests", dependencies: ["MediaCore"])
    ]
)
```

위 매니페스트에 맞춰 아래 디렉터리를 생성한다. 단일 파일 프로토타입은 `swiftc main.swift -framework ImageCaptureCore -o iphone-media`로도 빌드할 수 있다. 배포 시 `otool -L`로 링크 의존성을 확인한다. OS/아키텍처 호환성이 필요하면 별도로 arm64 및 x86_64 빌드를 검증한다.

## 3. 전체 아키텍처

```mermaid
flowchart TD
    A[CLI 명령 및 옵션] --> B[장치 탐색 및 사용자 승인]
    B --> C[세션 열기 및 완전한 카탈로그 대기]
    C --> D[스냅샷 및 미디어 그룹 생성]
    D --> E[다운로드 계획 저장]
    E --> F[임시 경로 다운로드]
    F --> G[크기 및 해시 검사]
    G --> H[최종 경로 확정 및 매니페스트 기록]
    H --> I{삭제 요청 및 모든 안전 조건 충족?}
    I -- 아니오 --> J[원본 유지 및 결과 출력]
    I -- 예 --> K[백업 재검증 및 삭제 의도 기록]
    K --> L[선택한 미디어 그룹 삭제 요청]
    L --> M[항목별 결과 기록 및 카탈로그 재조회]
    M --> N[세션 종료 및 요약]
    F -- 오류 --> J
    G -- 오류 --> J
    K -- 오류 --> J
```

```text
iphone-media/
├── Package.swift
├── Sources/
│   ├── iPhoneMediaCLI/
│   │   └── main.swift                 # 인자 파싱, 출력, 종료 코드
│   └── MediaCore/
│       ├── DeviceBrowser.swift        # 탐색 및 연결 이벤트
│       ├── CameraSession.swift        # 권한, 세션, 카탈로그
│       ├── CameraAdapter.swift        # ImageCaptureCore 어댑터
│       ├── MediaCatalog.swift         # 파일 메타데이터 및 그룹
│       ├── TransferPlanner.swift      # 대상 경로와 복사 계획
│       ├── TransferEngine.swift       # 다운로드, 진행률, 재시도
│       ├── IntegrityVerifier.swift    # 크기, SHA-256, 재검증
│       ├── ManifestStore.swift         # 영속 기록 및 복구
│       ├── DeleteEngine.swift         # 삭제 전 검증 및 결과 분류
│       └── VolumeGuard.swift          # 대상 볼륨 고정 및 점검
└── Tests/MediaCoreTests/
```

| 구성 요소 | 구현 기술 |
|---|---|
| USB 미디어 장치 탐색 및 제어 | ImageCaptureCore |
| 경로, 파일 I/O, JSON, 날짜 | Foundation |
| SHA-256 | CryptoKit |
| 이미지 및 영상 구조 점검(선택) | ImageIO, AVFoundation |
| 파일 동기화, 잠금, 종료 신호 | Darwin, Dispatch |
| 인자 파싱 | CommandLine.arguments (외부 ArgumentParser 사용하지 않음) |

## 4. CLI 인터페이스 설계

아래 명령은 개발할 프로그램의 인터페이스이며 macOS 내장 명령이 아니다.

```bash
iphone-media devices
iphone-media list --device <DEVICE_ID> --json
iphone-media plan --device <DEVICE_ID> --dest /Volumes/Archive/iPhone
iphone-media copy --device <DEVICE_ID> --dest /Volumes/Archive/iPhone
iphone-media verify --dest /Volumes/Archive/iPhone --run <RUN_ID>
iphone-media move --device <DEVICE_ID> --dest /Volumes/Archive/iPhone --dry-run
iphone-media move --device <DEVICE_ID> --dest /Volumes/Archive/iPhone
iphone-media delete --device <DEVICE_ID> --dest /Volumes/Archive/iPhone --run <RUN_ID>
iphone-media resume --dest /Volumes/Archive/iPhone --run <RUN_ID>
```

- `devices`: 탐색된 기기 목록 및 연결 정보. 자동으로 첫 기기를 선택해 삭제하지 않는다.
- `list`: 완전한 카탈로그에서 미디어 목록 출력. 사진 앱 자산 수와 파일 수를 구분한다.
- `plan`: 복사 파일 수·예상 용량·관련 파일·제외 항목 출력. 장치와 대상 경로를 확인한다.
- `copy`: 원본 유지, 검증된 백업과 매니페스트 생성.
- `verify`: 기존 로컬 파일을 다시 해시하여 기록과 일치하는지 검사.
- `move`: 전체 대상 복사를 먼저 끝낸 후 재검증과 사용자 확인을 거쳐 삭제. 하나라도 필수 파일에 실패하면 초기 버전에서는 모든 삭제 중지.
- `delete`: 이전 백업 기록을 기반으로 삭제 후보를 산출하되, 현재 소스의 동일성을 확실히 입증할 수 없으면 재다운로드 후 비교하거나 삭제하지 않는다.
- `resume`: 중단된 복사를 이어간다. 이전 삭제 승인은 자동 재사용하지 않는다.
- `--dry-run`: 목록과 예상 계획만 출력하고 파일 삭제·다운로드를 수행하지 않는다.
- `--yes`: 비대화형 삭제 옵션은 MVP에서 미지원. 추후 구현 시 기기·볼륨·계획 해시·iCloud 위험 수락을 묶은 별도 승인 방식 필요.

표준 출력은 결과 또는 JSON, 표준 오류는 진행률 및 진단에 사용한다. 파일 경로에 공백이 있는 경우 쉘에서 따옴표를 사용한다.

## 5. 권한과 사전 준비

1. Mac에 데이터 전송 가능한 USB 케이블로 연결한다. iPhone을 잠금 해제하고 컴퓨터 신뢰 요청을 승인한다.
2. macOS의 액세서리 연결 및 카메라/미디어 접근 권한 요청을 승인한다. 터미널에서 `sudo`를 쓰는 것으로 iOS 신뢰나 macOS 개인정보 보호 권한이 우회되지 않는다.
3. `ICDeviceBrowser`의 `requestContentsAuthorization` 및 `requestControlAuthorization` 계열을 사용해 해당 SDK와 환경에서 요구되는 권한 상태를 확인한다. 권한 거부 시 삭제 금지 및 원인 안내.
4. 원본 포맷 보존이 필요하면 iPhone 설정의 사진 관련 'Mac 또는 PC로 전송' 옵션이 존재하는 버전에서 '원본 유지'를 선택한다. 설정 위치와 문구는 iOS 버전에 따라 달라질 수 있다.
5. iCloud 사진의 원본 다운로드 여부를 확인한다. USB 접근 가능 목록이 보관함 전체와 같다는 가정은 금지한다.
6. 외장 SSD 사용 시 여유 공간, 쓰기 권한, 파일시스템 최대 파일 크기를 확인한다. APFS 권장. FAT32는 4 GiB 미만 파일 한계 때문에 대용량 영상에 부적합하다.

Apple의 프레임워크 문서는 `NSCameraUsageDescription`을 안내한다. 실제 배포 형태에 따라 안정적인 앱/실행 파일 식별자와 Info.plist를 마련하고 권한 프롬프트를 검증한다. 앱 샌드박스를 사용하는 macOS 14 이상 앱의 USB 접근에는 `com.apple.security.device.usb` entitlement를 검토해야 한다. 일반 비샌드박스 CLI에 이 entitlement를 무조건 추가할 필요는 없다. 권한 문제가 있는 환경에서는 서명된 최소 `.app` 번들의 실행 파일을 터미널에서 구동하는 배포 형태도 검토한다. `launchd` 자동 실행은 대화형 실행이 정상 동작한 이후 검토한다.

## 6. 핵심 ImageCaptureCore API

| API | 사용 목적 |
|---|---|
| `ICDeviceBrowser` / `ICDeviceBrowserDelegate` | 장치 추가·제거 탐색 |
| `ICDevice` / `ICDeviceDelegate` | 세션 열기·닫기와 연결 상태 |
| `ICCameraDevice` / `ICCameraDeviceDelegate` | 카탈로그 준비, 추가·제거, 장치 잠금 및 삭제 기능 |
| `ICCameraDevice.mediaFiles` | 현재 세션에서 노출되는 미디어 항목 |
| `ICCameraFile` | 파일명·크기·연관 파일 등의 메타데이터 |
| `ICCameraFile.requestDownload(options:completion:)` | 콜백 기반 파일 다운로드, `Progress?` 반환 |
| `ICCameraDevice.requestDownloadFile(...)` | 구형/대안 delegate 기반 다운로드 |
| `ICCameraDevice.requestReadData(from:atOffset:length:...)` | 원격 파일 범위 읽기, 고급 소스 검증에 활용 가능 |
| `ICCameraDevice.requestDeleteFiles(_:deleteFailed:completion:)` | 항목별 결과가 있는 삭제 요청 |
| `ICDeviceCapability.cameraDeviceCanDeleteOneFile` | 파일 삭제 기능 확인에 사용하는 capability 중 하나 |

### 6.1 탐색 및 세션 생명주기

`ICDeviceBrowser`와 delegate를 강한 참조로 유지한다. `deviceBrowser(_:didAdd:moreComing:)`에서 `ICCameraDevice` 후보를 수집하고, `didRemove`에서 연결 중단을 처리한다. 카메라 장치라고 모두 iPhone인 것은 아니므로 로컬 USB 장치 정보와 사용자 선택을 함께 확인한다.

```swift
// 장치 탐색의 핵심 조각. delegate 전체 구현 및 수명 관리는 별도.
let browser = ICDeviceBrowser()
browser.delegate = coordinator
browser.browsedDeviceTypeMask = .camera
browser.start()
// CLI의 메인 run loop를 살아 있게 유지해야 콜백이 처리된다.
```

```swift
// 선택한 camera에 대해 delegate를 먼저 설정한다.
camera.delegate = coordinator
camera.requestOpenSession(options: nil) { error in
    // error가 없더라도 카탈로그가 모두 로딩된 것은 아니다.
    // 실제 상태 변경은 coordinator의 직렬 실행 문맥에 전달한다.
}
```

카탈로그 완료 기준은 `ICCameraDeviceDelegate.deviceDidBecomeReady(withCompleteContentCatalog:)` 이벤트다. 이 이벤트를 받기 전에는 `mediaFiles == nil` 또는 빈 목록을 최종 결과로 처리하지 않는다. `contentCatalogPercentCompleted`는 진단 및 진행 표시용으로 사용한다.

```swift
// CameraSession의 delegate 메서드 조각
func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
    let files = (device.mediaFiles ?? []).compactMap { $0 as? ICCameraFile }
    // 파일 목록 스냅샷 생성 후 다음 단계로 전달.
    // 실제 구현에서는 nil, 연결 끊김, 세션 세대 번호를 별도로 확인.
    print("Visible files: \(files.count)")
}
```

`didAdd`/`didRemove` 파일 이벤트, 장치 잠금/해제, 장치 제거, 세션 실패를 상태 기계에 전달한다. 탐색 종료 후 `requestCloseSession(options:completion:)`으로 세션을 닫고 `browser.stop()`을 호출한다.

CLI에서는 `RunLoop.main.run()` 또는 메인 큐를 살리는 실행 구조를 사용한다. 메인 큐에서 `DispatchSemaphore.wait()`나 긴 파일 해시 연산을 수행하면 delegate 콜백이 막힐 수 있다. ImageCaptureCore 객체는 하나의 소유 실행 문맥에서 다루고, 검증 워커에는 URL 및 숫자 등 값 타입만 전달한다. Swift concurrency continuation을 사용할 경우 완료, 취소, 타임아웃의 중복 resume을 방지한다.

파일 목록의 기준은 iPhone의 PTP 목록이다. ImageCaptureCore의 전달이 15초간 멈췄고 빠진 것이 사진·영상이 아닌 작은 보조 파일(예: AAE, DAT)뿐이면, PTP `GetObject`(읽기 전용)로 직접 복사하고 그 파일과 이름이 관련된 원본은 삭제하지 않는다. 이런 파일은 선택 조건과 무관하게 가장 먼저 백업하며, 관련 원본을 알 수 없는 파일이 같은 run에 백업되어 있지 않으면 아무것도 삭제하지 않는다. 사진·영상이 빠졌으면 완전하지 않은 카탈로그로 보고 삭제를 금지한다.

### 6.2 카탈로그 데이터와 파일 식별

각 파일에 아래 정보를 기록한다. SDK에서 실제 제공되는 속성과 nullability는 로컬 헤더에서 확인한다.

| 필드 | 용도 |
|---|---|
| 기기 식별자 및 세션 세대 번호 | 다른 기기/이전 세션 객체 혼용 방지 |
| 원래 파일명, 가능한 상위 폴더 정보 | 원래 파일명과 계층 보존 |
| `fileSize` | 다운로드 예상 크기(변환 시 다를 수 있음) |
| 생성/수정 날짜, UTI | 분류 및 보조 식별 |
| PTP 식별 정보(제공되는 경우) | 현재 세션 내 객체 대조 |
| 관련 UUID, `sidecarFiles`(제공되는 경우) | Live Photo/RAW/편집 파일 그룹 구성 |
| 소스 fingerprint(제공되고 비교 의미를 확인한 경우) | 보조 동일성 검사 |

`IMG_0001.HEIC` 같은 파일명은 반복될 수 있다. 파일명·크기·날짜만으로 같은 파일이라고 단정하지 않는다. PTP 객체 ID 역시 재연결 후 안정적이라고 가정하지 않는다. 재실행 시 확실한 식별이 불가능하면 다시 받아서 콘텐츠를 비교하고, 삭제 여부는 더 보수적으로 결정한다.

### 6.3 관련 파일 그룹

Live Photo는 보통 정지 이미지와 영상의 조합이다. 가능한 API 연관 정보와 메타데이터를 우선 사용하고 동일한 파일명 stem은 보조 힌트로만 사용한다. RAW+JPEG, 편집본 및 AAE 등도 같은 정책으로 묶는다.

- 관련 항목이 `mediaFiles` 외부의 `sidecarFiles`로만 노출되면 별도 탐색한다. 동일 객체를 두 번 복사하지 않도록 현재 세션의 객체 참조와 식별 정보로 중복 제거한다.
- 명시적으로 모든 구성 파일을 다운로드하는 방식과 `.sidecarFiles: true` 자동 다운로드 방식 중 하나를 일관되게 적용한다. 후자는 실제 생성된 부가 파일도 모두 식별·검증해야 한다.
- 관계가 불명확한 항목은 복사는 허용하되 삭제는 차단한다. 파일명만 일치하는 사진과 영상을 임의로 삭제 그룹으로 합치지 않는다.
- 그룹 삭제는 원자적이라고 가정하지 않는다. 일부 삭제만 성공할 수 있으므로 각 항목 결과를 남긴다.

## 7. 다운로드 구현

현대적인 클로저 기반 API를 우선 사용한다. 다운로드 디렉터리는 파일별 고유 UUID를 사용해 다른 다운로드와 충돌하지 않도록 한다.

```swift
import Foundation
import ImageCaptureCore

// 호출자는 stagingDir을 미리 생성하고, 작업 및 Progress 수명을 관리한다.
@discardableResult
func beginDownload(
    file: ICCameraFile,
    stagingDir: URL,
    completion: @escaping (String?, Error?) -> Void
) -> Progress? {
    let options: [ICDownloadOption: Any] = [
        .downloadsDirectoryURL: stagingDir,
        .overwrite: false,
        .deleteAfterSuccessfulDownload: false,
        .sidecarFiles: false // 관련 항목을 개별 다운로드하는 설계
    ]
    return file.requestDownload(options: options, completion: completion)
}
```

완료 콜백에서 반환되는 저장 파일명을 확인하고 지정 디렉터리의 실제 파일을 검사한다. 반환 이름이 nil이거나 예상 디렉터리 밖을 가리키거나 결과가 모호하면 실패로 분류한다. 반환된 파일명에 경로 구분자 또는 `..`가 포함되는지 확인하고 심볼릭 링크 및 일반 파일 여부를 검증한다. 파일명 변경이나 변환이 발생했다면 기록하고 삭제를 보류한다.

`Progress?`는 보관하고 `fractionCompleted` 등을 이용해 진행률을 표시할 수 있다. nil 반환 자체만으로 성공·실패를 단정하지 말고 해당 API 계약과 완료 콜백을 확인한다. 취소 이후 늦은 콜백이 들어와도 새 작업에 반영되지 않도록 작업 ID를 사용한다.

초기 버전은 한 번에 한 파일씩 다운로드한다. 전송 실패 시 임시 파일을 격리하고, 연결이 유효한 경우에 한해 최대 2회 정도 재시도한다. 부분 바이트 재개를 지원한다고 가정하지 않고 파일 단위로 재개한다. 권한 거부, 디스크 부족, 기기 잠김은 무조건 재시도하지 않는다.

## 8. 저장 경로와 외장 SSD 보호

```text
/Volumes/Archive/iPhone/
├── media/
│   └── <device-key>/<YYYY>/<MM>/<group-id>/
│       ├── IMG_0001.HEIC
│       └── IMG_0001.MOV
└── .iphone-media/
    ├── lock
    ├── staging/<run-id>/<file-id>/
    ├── manifests/<run-id>.json
    └── logs/<run-id>.jsonl
```

- 원본 이름을 보존하되 안전한 경로 요소만 허용하고, 서로 다른 그룹은 별도 디렉터리로 구분한다. 날짜가 없으면 `unknown-date` 사용. 현지 시간대가 불명확한 촬영 일시는 임의로 보정하지 않는다.
- `.staging`에 대응하는 위 임시 경로와 최종 파일 경로를 같은 볼륨에 두어 원자적 이름 변경이 가능하도록 한다.
- 이미 있는 파일을 덮어쓰지 않는다. 원자적인 no-clobber 이동(예: Darwin `renamex_np`의 `RENAME_EXCL`, 지원 파일시스템 검증 필요)을 사용하거나 실패 시 안전하게 중지한다. `exists` 검사와 일반 rename 사이의 경쟁을 고려한다.
- 외장 디스크는 `/Volumes/...` 문자열만 믿지 않는다. 시작 시 볼륨 UUID(가능한 경우), 파일시스템 장치 식별자, 마운트 상태를 보관하고 쓰기/삭제 직전에 다시 확인한다. 일치하지 않으면 즉시 중지한다. SSD가 빠진 뒤 동일한 경로가 시스템 디스크의 디렉터리로 생성되는 상황을 막는다.
- 심볼릭 링크로 루트 밖을 벗어나는 경로를 거부하고 다른 프로세스의 동시 실행은 파일 잠금으로 방지한다. 엄격한 구현에서는 디렉터리 FD 기반 작업과 `O_NOFOLLOW`도 고려한다.
- 예상 크기 합계와 여유 공간을 비교한다. 모르는 크기가 있거나 공간이 부족하면 삭제 모드를 중지한다.

## 9. 파일 검증 및 영속 저장

다운로드 API의 성공만으로 삭제를 허용하지 않는다. 성공 콜백, 일반 파일 여부, 크기, 실제 읽기, SHA-256, 최종 저장 및 기록 성공을 모두 확인한다.

```swift
import Foundation
import CryptoKit

enum VerificationError: Error {
    case notRegularFile
    case sizeMismatch(expected: Int64, actual: Int64)
    case invalidExpectedSize
}

struct FileDigest: Codable, Equatable {
    let bytes: Int64
    let sha256: String
}

func digestFile(at url: URL, expectedBytes: Int64? = nil) throws -> FileDigest {
    let attrs = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard attrs.isRegularFile == true, attrs.isSymbolicLink != true else {
        throw VerificationError.notRegularFile
    }
    if let expectedBytes, expectedBytes <= 0 {
        throw VerificationError.invalidExpectedSize
    }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }

    var hash = SHA256()
    var bytes: Int64 = 0
    while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
        hash.update(data: chunk)
        bytes += Int64(chunk.count)
    }
    if let expectedBytes, expectedBytes != bytes {
        throw VerificationError.sizeMismatch(expected: expectedBytes, actual: bytes)
    }
    let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
    return FileDigest(bytes: bytes, sha256: hex)
}
```

이 코드는 4 MiB 단위로 읽어 대용량 영상도 메모리 부담을 줄인다. 파일이 검증 중 변경될 수 있으므로 구현 시 FD의 식별자·크기·변경 시간도 전후 비교하고, 외부 변경이 감지되면 삭제를 차단한다.

### 9.1 검증 수준의 구별

| 수준 | 의미 | 삭제 정책 |
|---|---|---|
| V0 | 다운로드 완료 콜백만 확인 | 불가 |
| V1 | 로컬 크기와 소스 보고 크기 일치, 로컬 SHA-256 계산 | 기본 복사 확인; 이것만으로 원격 바이트 동일성은 입증되지 않음 |
| V2 | 최종 저장 파일 재읽기 및 해시 일치, 기록 영속화 | 로컬 백업의 일관성 확인; 원격 동일성 증명은 아님 |
| V3 | 소스 직접 읽기 또는 독립 재다운로드 해시와 최종 백업 일치 | 원격 노출 데이터에 대한 추가 확인; 소스 식별과 그룹 검증도 필요 |

기본 동작과 `--full-verify`는 모두 원본 전체를 다시 읽어 SHA-256을 대조한다. `--prefer-fingerprint`를 명시하면 Apple 지문이 일치할 때 원본 재읽기를 생략한다. `--trust-transfer`를 명시하면 V2만 확인한다. 두 선택 옵션은 원본 전체 해시 검증보다 보장 범위가 좁으며 함께 사용할 수 없다.

Apple API가 iPhone 내부 원본의 SHA-256을 직접 제공한다고 가정하지 않는다. 가능한 경우 `requestReadData`를 작은 범위로 반복하여 원격에서 읽은 바이트를 해시한다. 범위 읽기가 지원되지 않으면 독립 staging 경로에 다시 다운로드해 해시를 비교한다. 비교 데이터는 같은 포맷·같은 소스 항목이어야 하며 변환된 결과를 iPhone 내부의 비변환 원본과 동일하다고 주장하지 않는다. 검증 불가능하면 복사만 완료하고 삭제하지 않는다.

고급 검증으로 ImageIO에서 이미지 구조를 읽고 AVFoundation에서 영상 길이와 트랙을 확인할 수 있다. 이는 완전한 콘텐츠 무결성을 대신하지 못한다. 중요한 자료는 삭제 전에 두 번째 독립 저장 장치에도 백업할 것을 권장한다.

### 9.2 영속성 및 확정 순서

1. 다운로드 결과를 임시 파일에서 검증한다.
2. 파일 쓰기가 완료된 뒤 파일을 동기화한다. Darwin `fsync`와 필요에 따라 `F_FULLFSYNC` 지원 여부를 확인하고 오류를 처리한다.
3. 같은 볼륨의 최종 경로로 덮어쓰기 없이 이동한다. 디렉터리 변경의 영속화도 파일시스템이 지원하는 방식으로 처리한다.
4. 최종 파일을 다시 읽어 크기·해시를 확인한다.
5. 매니페스트를 임시 기록 후 원자적으로 교체하거나 트랜잭션 방식으로 확정한다. `.atomic` 쓰기만으로 전원 장애 내구성을 보장할 수 없으므로 파일/디렉터리 동기화를 검토한다.
6. 모든 기록이 확정된 경우에만 삭제 후보가 될 수 있다. 동기화 오류 또는 대상 볼륨 불일치 시 삭제 금지.

## 10. 매니페스트 및 복구 설계

MVP는 `Codable` JSON 스냅샷과 JSON Lines 이벤트 로그를 사용한다. 대규모 보관함에서는 macOS 시스템 SQLite(`libsqlite3`)와 트랜잭션을 선택할 수 있지만 외부 DB 패키지는 필요하지 않다. 매니페스트는 대상 디스크에 저장한다.

```swift
struct MediaRecord: Codable {
    var id: String                 // 프로그램 내부 레코드 ID
    var deviceKey: String
    var sourceSession: String
    var sourceName: String
    var sourceIdentity: String?    // 안정성이 입증되지 않으면 nil 또는 힌트
    var groupID: String
    var expectedBytes: Int64?
    var relativePath: String?
    var digest: FileDigest?
    var verificationLevel: String?
    var state: RecordState
    var lastError: String?
}

enum RecordState: String, Codable {
    case discovered, downloading, staged, verified, committed
    case deletePending, deleteRequested, deleted, deleteFailed
    case deleteUnknown, copyFailed, skipped
}
```

실행 단위 매니페스트는 스키마 버전, run ID, 기기 식별, 대상 볼륨 식별, 생성 시간, 계획 스냅샷 해시, 레코드 배열 및 승인 정보를 포함한다. 삭제 직전 이벤트(대상, 시각, 검증 결과)를 먼저 기록한다. 매니페스트의 상대 경로는 항상 대상 루트 내부인지 검사한다. 해시가 있다고 해서 매니페스트 자체가 변조 방지되는 것은 아니다. 파일 및 로그 접근 권한도 제한한다.

```text
discovered -> downloading -> staged -> verified -> committed
committed -> deletePending -> deleteRequested -> deleted
                                           |-> deleteFailed
                                           `-> deleteUnknown
```

강제 종료 또는 재연결 시 처리:

| 마지막 상태 | 복구 동작 |
|---|---|
| downloading / staged | 임시 파일 격리 또는 재검증 후 파일 단위 재시작 |
| verified / committed | 실제 최종 파일을 다시 해시하고 기록과 비교 |
| deleteRequested / deleteUnknown | 현재 카탈로그를 새로 조회, 삭제 확정 여부 대조; 자동 재삭제 금지 |
| deleted | 백업 유지 및 무결성 검증; 소스 재사용 이름에 주의 |
| copyFailed | 원본 유지, 오류 원인 확인 후 재시도 |

중복 제거는 콘텐츠 해시 중심으로 설계하되, 같은 내용의 파일이 별도 사진 자산일 수 있다는 점을 고려한다. 하나의 로컬 파일에 여러 소스 레코드가 연결될 수 있어도 원래 파일명·그룹·개별 삭제 기록은 유지한다. MVP에서는 물리적 중복 제거보다 각 그룹별 복사를 우선한다.

## 11. 삭제 구현: 가장 중요한 부분

### 11.1 삭제 전 필수 게이트

다음 항목이 모두 충족된 경우에만 삭제 API를 호출한다.

- 사용자가 정확한 기기, 대상 볼륨, 파일 수를 확인하고 삭제를 명시적으로 승인함.
- iCloud 사진 삭제 전파 위험을 안내하고 확인받음.
- 연결과 세션이 유효하며, 기기 제어 권한 및 파일 삭제 capability가 확인됨.
- 카탈로그가 완료되었고 계획 이후 대상 파일 및 관련 그룹에 불확실한 변경이 없음.
- 현재 장치 객체가 검증한 소스와 동일함. 재연결 전 객체를 재사용하지 않음.
- 전체 대상 파일 및 관련 그룹의 최종 파일이 존재하며 검증 정책을 충족함.
- 매니페스트 및 삭제 의도가 영속화되었고 대상 볼륨이 여전히 동일함.
- 취소·타임아웃·권한 오류·파일시스템 오류가 발생하지 않음.

기본 `move`는 전체 계획의 복사를 마치고 삭제를 시작한다. `--each`는 첫 그룹 복사 후 전체 카탈로그 검증을 완료하고 그룹별로 진행한다. 삭제 의도 기록을 동기화한 직후에도 백업 경로와 파일 식별자, 크기, 수정 시각, 메타데이터 변경 시각, 취소 여부를 다시 확인한다. `copy` 명령에서 삭제 엔진으로 접근하지 못하도록 코드 구조도 분리한다.

### 11.2 삭제 요청 코드

현재 공개 API에서 결과 콜백을 제공하는 형태를 우선한다. 단순한 `requestDeleteFiles(_:)`는 구형 delegate 방식이며, 항목별 결과 추적에는 아래 형태가 더 편리하다.

```swift
import Foundation
import ImageCaptureCore

// 삭제 게이트를 통과한 호출부에서만 접근하도록 실제 코드에서는 접근 범위 제한.
@discardableResult
func requestVerifiedGroupDeletion(
    camera: ICCameraDevice,
    items: [ICCameraItem],
    onFailure: @escaping ([ICDeleteError: ICCameraItem]) -> Void,
    onCompletion: @escaping ([ICDeleteResult: [ICCameraItem]], Error?) -> Void
) -> Progress? {
    camera.requestDeleteFiles(
        items,
        deleteFailed: onFailure,
        completion: onCompletion
    )
}
```

이 함수는 API 호출을 보여주는 조각일 뿐, 자체적으로 삭제 게이트를 구현하지 않는다. 직접 외부 명령에서 호출해서는 안 된다.

기기 응답의 `.successful`, `.failed`, `.canceled`와 실패 이벤트를 요청 항목별로 대조한다. 첫 요청 전과 매 요청 후에 기기에서 PTP 객체 ID 목록을 직접 가져온다. 성공 응답과 해당 ID의 사라짐이 모두 확인되어야 삭제 완료로 기록한다. 목록 갱신이 늦으면 한 번 더 조회할 수 있다. 삭제 요청은 반복하지 않는다.

응답이 모순되거나 기기 목록을 확인할 수 없으면 결과를 `deleteUnknown`으로 기록하고 멈춘다. 요청하지 않은 객체가 사라지거나 알 수 없는 제거 이벤트가 와도 후속 삭제를 중단한다. 이미 처리된 삭제는 되돌릴 수 없으며 ‘최근 삭제된 항목’에서 복구할 수 있다고 보장하지 않는다.

삭제 요청은 한 그룹씩 순차 처리한다. 그룹 안 일부 성공이 발생하면 복구 기록을 저장하고 후속 삭제를 멈춘다. 전체 카메라 삭제 기능이나 모든 파일 일괄 삭제 API를 사용하지 않는다. 반환된 Progress 취소가 이미 수행된 삭제를 되돌린다고 가정하지 않는다.

### 11.3 승인 예시

```text
Device: My iPhone (ID: ...A17F)
Destination: /Volumes/Archive/iPhone
Verified: 1,247 files in 1,100 groups
Delete candidates: 1,247 files
Blocked: 0
WARNING: iCloud Photos may propagate deletion to other devices.
Type DELETE 1247 A17F to continue:
```

실제 값은 이번 실행의 카탈로그와 결과로 계산한다. 대화형 입력으로 승인한 직후에도 볼륨과 파일을 다시 검증한다. 취소 또는 입력 불일치 시 복사본을 그대로 남기고 원본은 유지한다.

## 12. 비동기 처리, 오류, 종료 코드

- 장치 탐색, 세션 열기, 카탈로그 생성, 전송 및 삭제에 개별 타임아웃을 둔다. 초기 예: 탐색 30초, 세션 60초, 카탈로그 5분(크기에 따라 조정), 다운로드 무진행 120초. 전체 영상 전송 시간에 고정된 짧은 제한을 걸지 않는다.
- `DispatchSourceSignal` 등으로 SIGINT를 처리하고 새 작업 시작을 중단한다. 진행 중 삭제는 결과 불명 상태가 될 수 있음을 기록한다. 메인 콜백 큐에서 블로킹 입출력이나 `readLine()`을 장시간 실행하지 않는다.
- 다운로드/검증 실패, 권한 거부, USB 분리, 저장 장치 분리를 구분해 진단한다. `NSError.domain`/`code`와 단계명을 로그에 남긴다.
- 재시도 중에도 다른 기기나 다른 볼륨으로 전환하지 않는다. 삭제 요청 타임아웃의 경우 무조건 재시도하지 않는다.

| 종료 코드(제안) | 의미 |
|---|---|
| 0 | 요청된 작업이 성공적으로 완료됨 |
| 2 | 인자 오류 |
| 3 | 장치 또는 권한 오류 |
| 4 | 카탈로그 또는 소스 식별 오류 |
| 5 | 복사 또는 검증 실패 |
| 6 | 대상 볼륨/디스크/기록 오류 |
| 7 | 삭제 실패, 차단 또는 결과 불명 |
| 130 | 사용자 중단 |

요약에는 발견 파일 수, 그룹 수, 다운로드 수, 검증 수, 중복/제외 수, 삭제 성공/실패/불명 수, 원본 유지 수 및 저장 경로를 출력한다. 파일 수와 사진 앱의 자산 수가 동일하다고 표시하지 않는다.

## 13. 테스트 및 단계별 구현 순서

| 단계 | 구현 | 완료 기준 |
|---|---|---|
| 1 | 장치 탐색과 권한 확인 | iPhone 선택, 연결/분리 이벤트 및 장치 ID 출력 |
| 2 | 세션과 카탈로그 | 완료 이벤트 이후 미디어 목록 및 크기 출력 |
| 3 | 단일 파일 복사 | HEIC 및 MOV가 지정 경로에 저장되고 원본 유지 |
| 4 | 전체 복사 및 그룹 | Live Photo/AAE 등 관련 파일 누락 방지, 이름 충돌 처리 |
| 5 | 매니페스트 및 검증 | 해시 검증, 중단 후 재개, 볼륨 분리 안전 처리 |
| 6 | 삭제 후보와 dry-run | 삭제 API 호출 없이 후보와 차단 원인 출력 |
| 7 | 소량 실기기 삭제 | 별도 테스트 사진으로 항목별 삭제 결과 검증 |
| 8 | 전체 move 및 운영 | 검증 실패 시 삭제 0건, 승인·감사 기록, 재개 가능 |

### 13.1 필수 시험 항목

- iPhone 미연결, 여러 장치, 신뢰 거부, 잠금/해제, 카탈로그 생성 중 분리.
- HEIC, JPEG, PNG, RAW, Live Photo, AAE, 4 GiB 이상 영상, 편집 파일, 이름 중복 및 날짜 누락.
- iCloud 사진 활성화/비활성화 및 저장 공간 최적화 환경. USB로 접근 가능한 범위만 보고하고 가려진 앨범 등 제외 가능성 표시.
- 파일 변환, 크기 불일치, 해시 불일치, 콜백 중복/지연, 다운로드 실패, 원격 재읽기 실패.
- 디스크 가득 참, 쓰기 거부, 파일명 충돌, 심볼릭 링크, 외장 SSD 전송 도중 제거 및 다른 SSD를 같은 이름으로 연결.
- 매니페스트 기록 실패, 강제 종료 후 재개, 삭제 직전 파일 훼손, 일부 삭제 성공, 삭제 결과 미수신.
- `copy`, `verify`, `--dry-run` 실행 중 삭제 API가 0회 호출되는지 자동 테스트.

`CameraAdapter`를 프로토콜 뒤로 분리해 가짜 장치로 단위 테스트한다. 예를 들어 실제 삭제 호출을 기록하는 mock을 주입하여 오류 상태에서 호출 횟수가 항상 0임을 검증한다. 삭제 성공 테스트에는 중요한 기존 사진을 사용하지 말고 별도로 생성한 테스트용 사진을 사용한다.

## 14. 실제 사용 예시 (완성 후)

```bash
# 외장 SSD로 백업만 수행
iphone-media copy --device "$DEVICE_ID" --dest "/Volumes/Archive/iPhone"

# 실제 삭제 전에 백업 검증
iphone-media verify --dest "/Volumes/Archive/iPhone" --run "$RUN_ID"

# 삭제 대상만 확인
iphone-media move --device "$DEVICE_ID" --dest "/Volumes/Archive/iPhone" --dry-run

# 복사 → 검증 → 명시적 승인 → 삭제
iphone-media move --device "$DEVICE_ID" --dest "/Volumes/Archive/iPhone"
```

macOS 자체 동작을 먼저 확인할 때는 기본 이미지 캡처 앱을 열어 테스트 사진의 가져오기 및 삭제 옵션 지원 여부를 확인할 수 있다.

```bash
open -a "Image Capture"
```

이미지 캡처에서 삭제 옵션이 지원되지 않거나 비활성화된 환경은 네이티브 CLI에서도 삭제가 제한될 수 있다. 이를 우회하는 비공개 API나 iPhone 내부 DB 변경은 구현하지 않는다.

## 15. Apple 공식 참고 자료 및 SDK 확인 방법

공식 문서에서 API의 역할과 시그니처를 확인하였다. 예제의 정확한 availability, delegate 필수 메서드, 권한 동작, 반환 값과 오류의 세부 의미는 개발 대상 Mac의 SDK 및 실제 iPhone에서 다시 확인해야 한다.

- [ImageCaptureCore 개요 및 권한](https://developer.apple.com/documentation/imagecapturecore)
- [ICDeviceBrowser](https://developer.apple.com/documentation/imagecapturecore/icdevicebrowser)
- [ICDeviceBrowserDelegate](https://developer.apple.com/documentation/imagecapturecore/icdevicebrowserdelegate)
- [ICDeviceDelegate](https://developer.apple.com/documentation/imagecapturecore/icdevicedelegate)
- [ICCameraDevice](https://developer.apple.com/documentation/imagecapturecore/iccameradevice)
- [ICCameraDeviceDelegate](https://developer.apple.com/documentation/imagecapturecore/iccameradevicedelegate)
- [카탈로그 완성 콜백](https://developer.apple.com/documentation/imagecapturecore/iccameradevicedelegate/devicedidbecomeready(withcompletecontentcatalog:))
- [ICCameraFile](https://developer.apple.com/documentation/imagecapturecore/iccamerafile)
- [requestDownload(options:completion:)](https://developer.apple.com/documentation/imagecapturecore/iccamerafile/requestdownload(options:completion:))
- [ICDownloadOption](https://developer.apple.com/documentation/imagecapturecore/icdownloadoption)
- [ICDeviceCapability](https://developer.apple.com/documentation/imagecapturecore/icdevicecapability)
- [ICDeleteResult](https://developer.apple.com/documentation/imagecapturecore/icdeleteresult)
- [ICDeleteError](https://developer.apple.com/documentation/imagecapturecore/icdeleteerror)
- [CryptoKit SHA256](https://developer.apple.com/documentation/cryptokit/sha256)
- [Mac 이미지 캡처 사용자 가이드: 가져오기 및 삭제](https://support.apple.com/guide/image-capture/image-capture-imgcp1003/mac)
- [iPhone에서 Mac으로 사진 및 비디오 전송](https://support.apple.com/120267)
- [iCloud 사진 설정 및 삭제 동기화](https://support.apple.com/108782)
- [iCloud 데이터 사본 보관](https://support.apple.com/108306)

로컬 SDK 헤더 확인:

```bash
SDK="$(xcrun --sdk macosx --show-sdk-path)"
ICC="$SDK/System/Library/Frameworks/ImageCaptureCore.framework/Headers"
ls "$ICC"
grep -nE 'requestDownload|requestDeleteFiles|requestReadData|API_AVAILABLE' \
  "$ICC/ICCameraDevice.h" "$ICC/ICCameraFile.h"
grep -nE 'Authorization|browsedDeviceTypeMask' "$ICC/ICDeviceBrowser.h"
```

## 16. 최종 인수 기준

외부 런타임 패키지 없이 실행할 수 있고, USB에서 접근 가능한 모든 미디어 파일의 복사 결과를 기록한다. 삭제는 명시적으로 승인된 현재 장치의 확인된 그룹에만 수행하며, 미검증·실패·불명 항목은 삭제하지 않는다. iCloud 원본이나 가려진 항목까지 포함한 전체 사진 보관함 복제라고 주장하지 않는다.

**핵심 원칙: 다운로드 성공은 삭제 가능과 동의어가 아니다. 검증된 백업, 기록의 영속성, 소스 동일성, 그룹 완전성, 사용자 승인까지 확인해야 삭제를 요청할 수 있다.**

이 문서에는 구현에 필요한 설계와 코드 조각을 포함했으나 작성 환경에서 macOS SDK 컴파일 및 iPhone USB 실기기 테스트를 수행하지 못했다. 따라서 실제 개발에서는 읽기 전용 단계부터 시작하고, 테스트 장치에서 충분히 검증한 후 삭제 기능을 활성화해야 한다.
