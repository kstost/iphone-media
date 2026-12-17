// swift-tools-version: 5.9
import PackageDescription
import Foundation

// Info.plist(NSCameraUsageDescription 등)를 실행 파일의 __TEXT,__info_plist 섹션에 넣는다.
// macOS 개인정보 보호 프롬프트가 CLI 실행 파일을 식별할 수 있게 하기 위함.
let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let infoPlist = packageDir + "/Sources/iPhoneMediaCLI/Info.plist"

let package = Package(
    name: "iphone-media",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "iphone-media", targets: ["iPhoneMediaCLI"])],
    dependencies: [],
    targets: [
        .target(
            name: "MediaCore",
            linkerSettings: [
                .linkedFramework("ImageCaptureCore", .when(platforms: [.macOS])),
                .linkedFramework("CryptoKit", .when(platforms: [.macOS]))
            ]
        ),
        .executableTarget(
            name: "iPhoneMediaCLI",
            dependencies: ["MediaCore"],
            exclude: ["Info.plist"],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", infoPlist
                ], .when(platforms: [.macOS]))
            ]
        ),
        .testTarget(name: "MediaCoreTests", dependencies: ["MediaCore"])
    ]
)
