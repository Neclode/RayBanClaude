import Foundation

/// Technical log for the PC: what happened when (route changes, microphone, connection, suspend).
/// Never what was said – only events, times and lengths.
///
/// Every line goes to a file at once, so the last moments before a crash survive and are sent on the next start.
final class AppLog: @unchecked Sendable {
    static let shared = AppLog(file: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("app-log.txt"))

    static let maxLines = 2000
    private let lock = NSLock()
    private let file: URL
    private var lines: [String]
    private var handle: FileHandle?
    private let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    init(file: URL) {
        self.file = file
        lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        rewrite()
    }

    func add(_ area: String, _ text: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = "\(clock.string(from: Date())) \(area): \(text.replacingOccurrences(of: "\n", with: " "))"
        lines.append(line)
        if lines.count > Self.maxLines {
            lines.removeFirst(lines.count - Self.maxLines / 2)
            lines.insert("… older lines were dropped", at: 0)
            rewrite()
        } else {
            try? handle?.write(contentsOf: Data((line + "\n").utf8))
        }
    }

    /// The oldest lines the PC does not have yet
    func waiting(max: Int = 200) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(lines.prefix(max))
    }

    /// The PC has stored the first `count` lines
    func confirm(count: Int) {
        lock.lock()
        defer { lock.unlock() }
        lines.removeFirst(min(max(count, 0), lines.count))
        rewrite()
    }

    private func rewrite() {
        try? handle?.close()
        try? Data(lines.map { $0 + "\n" }.joined().utf8).write(to: file)
        handle = try? FileHandle(forWritingTo: file)
        _ = try? handle?.seekToEnd()
    }

    /// Notes when iOS had put the app to sleep: a tick every 5 s that comes much too late
    static func recordSleep() {
        Task.detached(priority: .utility) {
            var last = Date()
            while true {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                let gap = Date().timeIntervalSince(last)
                if gap > 12 { AppLog.shared.add("app", "was asleep for about \(Int(gap)) s") }
                last = Date()
            }
        }
    }

    /// Writes the reason of a crash into the log before the app ends
    static func recordCrashes() {
        NSSetUncaughtExceptionHandler { exception in
            AppLog.shared.add("crash", "\(exception.name.rawValue): \(exception.reason ?? "no reason")")
        }
    }
}
