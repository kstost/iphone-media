import Foundation
import MediaCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

let parsed: Arguments.ParseResult
do {
    parsed = try Arguments.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data("\(error)\n\n\(Arguments.usage)\n".utf8))
    exit(ExitCode.usage.rawValue)
}

let options: CommandOptions
switch parsed {
case .help:
    print(Arguments.usage)
    exit(0)
case .version:
    print(Arguments.versionString)
    exit(0)
case .options(let o):
    options = o
}

let cancelFlag = CancellationFlag()

// SIGINT: 첫 번째는 새 작업 시작을 멈추고 현재 단계를 기록한 뒤 종료, 두 번째는 즉시 종료.
signal(SIGINT, SIG_IGN)
// The main actor may be syncing the deletion intent. Set the flag independently.
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue(label: "iphone-media.interrupt"))
sigint.setEventHandler {
    if !cancelFlag.isCancelled {
        cancelFlag.cancel()
        FileHandle.standardError.write(Data("\nInterrupt requested. Stopping before the next delete request. Press again to exit immediately (an in-progress deletion may be left with an unknown result).\n".utf8))
    } else {
        exit(ExitCode.interrupted.rawValue)
    }
}
sigint.resume()

Task { @MainActor in
    let app = MediaApp(provider: makeDefaultDeviceProvider(),
                       confirmer: TerminalConfirmer(),
                       output: StandardOutput(),
                       cancel: cancelFlag)
    let code = await app.run(options)
    exit(code.rawValue)
}

// ImageCaptureCore 콜백과 Timer가 동작하도록 메인 run loop를 유지한다.
#if canImport(Darwin)
RunLoop.main.run()
#else
dispatchMain()
#endif
