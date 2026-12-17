import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 터미널 승인 입력. 메인 액터를 막지 않도록 readLine을 별도 스레드에서 실행한다.
@MainActor
public final class TerminalConfirmer: Confirmer {
    public init() {}

    public var isInteractive: Bool { isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1 }

    public func ask(_ prompt: String) async -> String? {
        FileHandle.standardError.write(Data(prompt.utf8))
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            Thread.detachNewThread {
                let line = readLine(strippingNewline: true)
                cont.resume(returning: line)
            }
        }
    }
}
