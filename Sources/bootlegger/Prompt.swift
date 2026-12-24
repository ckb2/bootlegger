import Foundation

/// Questions asked on the terminal. Prompts go to stderr so stdout stays clean.
enum Prompt {
    /// Both ends are a terminal: someone is there to answer.
    static var isInteractive: Bool { isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1 }

    /// One line of input, trimmed, or `nil` at end of input.
    static func ask(_ question: String, default value: String? = nil) -> String? {
        Log.setStatus(nil)
        let suffix = value.map { $0.isEmpty ? "" : " [\($0)]" } ?? ""
        FileHandle.standardError.write(Data("\(question)\(suffix): ".utf8))
        guard let line = readLine() else {
            clearerr(stdin)
            FileHandle.standardError.write(Data("\n".utf8))
            return nil
        }
        let answer = line.trimmingCharacters(in: .whitespaces)
        return answer.isEmpty ? (value ?? "") : answer
    }

    static func confirm(_ question: String, default value: Bool) -> Bool {
        guard let answer = ask(question + (value ? " [Y/n]" : " [y/N]"), default: "") else { return false }
        if answer.isEmpty { return value }
        return answer.lowercased().hasPrefix("y")
    }

    /// A numbered menu. Returns the zero-based choice, or `nil` at end of input.
    static func choose(_ title: String, _ options: [String], default value: Int = 0) -> Int? {
        Log.plain(title)
        for (index, option) in options.enumerated() {
            Log.plain("  \(String(index + 1).leftPadded(to: 2))) \(option)")
        }
        while true {
            guard let answer = ask("Choice", default: String(value + 1)) else { return nil }
            if let number = Int(answer), (1...options.count).contains(number) { return number - 1 }
            Log.plain("Type a number from 1 to \(options.count).")
        }
    }

    /// Lines up to one that says END, or to end of input (Ctrl-D).
    static func readBlock() -> String {
        var lines: [String] = []
        while let line = readLine() {
            if line.trimmingCharacters(in: .whitespaces) == "END" { break }
            lines.append(line)
        }
        // A Ctrl-D leaves stdin at end of file; later questions still need it.
        clearerr(stdin)
        return lines.joined(separator: "\n")
    }
}
