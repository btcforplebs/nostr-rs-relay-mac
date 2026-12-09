import Foundation

/// Appends the relay's stdout/stderr to ~/Library/Logs/NostrRelayApp-relay.log,
/// rotating to `.1` past `maxBytes` so the pair can never exceed 2 × maxBytes.
/// The in-app log view keeps only the last 500 lines; this is the durable copy
/// (spam and web-of-trust rejections land here as WARN lines).
final class RelayLogFile: @unchecked Sendable {
    static let shared = RelayLogFile()

    let url: URL
    private let maxBytes: UInt64
    private let queue = DispatchQueue(label: "relay.logfile")
    private var handle: FileHandle?
    private var size: UInt64 = 0

    init(directory: URL? = nil, name: String = "NostrRelayApp-relay.log", maxBytes: UInt64 = 10 * 1024 * 1024) {
        let dir = directory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.url = dir.appendingPathComponent(name)
        self.maxBytes = maxBytes
    }

    /// Raw relay output, written as-is.
    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        queue.async { self.append(data) }
    }

    /// A line from the app itself (start, exit, refusals), timestamped.
    func note(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        write(Data("\(stamp) [app] \(line)\n".utf8))
    }

    /// Blocks until queued writes are on disk (used at quit and in tests).
    func flush() {
        queue.sync { try? handle?.synchronize() }
    }

    private func append(_ data: Data) {
        if handle == nil { open() }
        if size + UInt64(data.count) > maxBytes { rotate() }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            size += UInt64(data.count)
        } catch {
            self.handle = nil // reopen on next write
        }
    }

    private func open() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        size = (try? handle?.seekToEnd()) ?? 0
    }

    private func rotate() {
        try? handle?.close()
        handle = nil
        let old = url.appendingPathExtension("1")
        try? FileManager.default.removeItem(at: old)
        try? FileManager.default.moveItem(at: url, to: old)
        open()
    }
}
