import Foundation

/// Small console logger. Colour is used only when stderr is a terminal, so piped
/// output stays clean.
enum Log {
    nonisolated(unsafe) static var verbose = false

    private static let isTerminal = isatty(STDERR_FILENO) == 1

    private enum Colour: String {
        case grey = "\u{1B}[90m"
        case green = "\u{1B}[32m"
        case yellow = "\u{1B}[33m"
        case red = "\u{1B}[31m"
        case reset = "\u{1B}[0m"
    }

    static func debug(_ message: String) {
        guard verbose else { return }
        emit(message, marker: "·", colour: .grey)
    }

    static func info(_ message: String) { emit(message, marker: "•", colour: nil) }
    static func saved(_ message: String) { emit(message, marker: "✓", colour: .green) }
    static func warn(_ message: String) { emit(message, marker: "!", colour: .yellow) }
    static func error(_ message: String) { emit(message, marker: "✗", colour: .red) }

    /// Serialises output from the several threads that log, and guards `status`.
    private static let lock = NSLock()
    /// A one-line progress display kept at the bottom of the terminal.
    nonisolated(unsafe) private static var status: String?

    private static func emit(_ message: String, marker: String, colour: Colour?) {
        let line: String
        if isTerminal, let colour {
            line = "\(colour.rawValue)\(marker) \(message)\(Colour.reset.rawValue)\n"
        } else {
            line = "\(marker) \(message)\n"
        }
        lock.lock()
        defer { lock.unlock() }
        // Log lines scroll above the status line rather than overwrite it.
        let clear = status != nil ? "\r\u{1B}[K" : ""
        FileHandle.standardError.write(Data((clear + line + (status ?? "")).utf8))
    }

    /// Plain text on stderr, no marker: tables and instructions.
    static func plain(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let clear = status != nil ? "\r\u{1B}[K" : ""
        FileHandle.standardError.write(Data((clear + message + "\n" + (status ?? "")).utf8))
    }

    /// Shows, replaces or (with nil) removes the progress line. Only on a terminal.
    static func setStatus(_ text: String?) {
        guard isTerminal else { return }
        lock.lock()
        defer { lock.unlock() }
        let width = terminalWidth()
        let trimmed = text.map { $0.count > width - 1 ? String($0.prefix(width - 2)) + "…" : $0 }
        guard trimmed != status else { return }
        status = trimmed
        FileHandle.standardError.write(Data(("\r\u{1B}[K" + (trimmed ?? "")).utf8))
    }

    private static func terminalWidth() -> Int {
        var size = winsize()
        guard ioctl(STDERR_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 10 else { return 80 }
        return Int(size.ws_col)
    }
}
