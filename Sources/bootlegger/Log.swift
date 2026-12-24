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

    private static func emit(_ message: String, marker: String, colour: Colour?) {
        let line: String
        if isTerminal, let colour {
            line = "\(colour.rawValue)\(marker) \(message)\(Colour.reset.rawValue)\n"
        } else {
            line = "\(marker) \(message)\n"
        }
        FileHandle.standardError.write(Data(line.utf8))
    }
}
