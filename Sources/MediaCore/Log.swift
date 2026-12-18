import Foundation

/// Append-only operation log (~/.iphone-media/log.txt by default).
/// Everything shown on screen is written here too, plus detail lines that are not shown.
/// Thread-safe; disabled until `open` is called (tests never write a file).
public final class Log: @unchecked Sendable {
    public static let shared = Log()

    private let lock = NSLock()
    private var handle: FileHandle?
    public private(set) var url: URL?
    private let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ"
        return f
    }()

    /// Opens (creating if needed) the log file. When it exceeds `maxBytes`, it is renamed to
    /// log.1.txt (replacing an older one) and a new file is started.
    @discardableResult
    public func open(directory: URL, fileName: String = "log.txt", maxBytes: Int64 = 50 * 1024 * 1024) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let file = directory.appendingPathComponent(fileName)
            if let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? NSNumber,
               size.int64Value > maxBytes {
                let old = directory.appendingPathComponent((fileName as NSString).deletingPathExtension + ".1.txt")
                try? fm.removeItem(at: old)
                try fm.moveItem(at: file, to: old)
            }
            if !fm.fileExists(atPath: file.path) {
                guard fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return false }
            }
            let h = try FileHandle(forWritingTo: file)
            h.seekToEndOfFile()
            handle = h
            url = file
            return true
        } catch {
            return false
        }
    }

    public var isEnabled: Bool { lock.lock(); defer { lock.unlock() }; return handle != nil }

    public func write(_ level: String, _ message: String) {
        lock.lock(); defer { lock.unlock() }
        guard let handle else { return }
        let prefix = "\(stamp.string(from: Date())) [\(level)] "
        let lines = message.split(separator: "\n", omittingEmptySubsequences: false)
        var text = ""
        for (i, line) in lines.enumerated() {
            text += (i == 0 ? prefix : String(repeating: " ", count: prefix.count)) + line + "\n"
        }
        handle.write(Data(text.utf8))
    }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        try? handle?.synchronize()
        try? handle?.close()
        handle = nil
    }
}

/// Detail line for the log only (not shown on screen). The message is built only when logging is on.
public func logDetail(_ message: @autoclosure () -> String) {
    guard Log.shared.isEnabled else { return }
    Log.shared.write("DETAIL", message())
}

/// Screen output that is also written to the log.
public final class LoggingOutput: Output {
    private let inner: Output
    public init(_ inner: Output) { self.inner = inner }
    public func result(_ text: String) { Log.shared.write("OUT", text); inner.result(text) }
    public func info(_ text: String) { Log.shared.write("INFO", text); inner.info(text) }
}
