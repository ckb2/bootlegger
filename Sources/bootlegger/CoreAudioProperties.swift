import CoreAudio
import Foundation

/// Thin, throwing wrappers over the `AudioObjectGetPropertyData` family.
///
/// Core Audio's C API needs the same six-line dance for every read; these helpers
/// collapse it and turn `OSStatus` into Swift errors so call sites stay readable.
enum CAError: Error, CustomStringConvertible {
    case status(OSStatus, String)

    var description: String {
        switch self {
        case let .status(code, what):
            return "\(what) failed: \(fourCC(code)) (\(code))"
        }
    }

    /// Core Audio error codes are usually packed four-character codes.
    private func fourCC(_ code: OSStatus) -> String {
        let bytes = [
            UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF),
        ]
        guard bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return "\(code)" }
        return "'" + String(bytes: bytes, encoding: .ascii)! + "'"
    }
}

@discardableResult
func check(_ status: OSStatus, _ what: @autoclosure () -> String) throws -> OSStatus {
    guard status == noErr else { throw CAError.status(status, what()) }
    return status
}

extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    /// Reads a fixed-size property into a value of type `T`.
    func read<T>(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        qualifier: UnsafeRawBufferPointer? = nil,
        as _: T.Type = T.self,
        name: String = #function
    ) throws -> T {
        var addr = Self.address(selector, scope: scope, element: element)
        var size = UInt32(MemoryLayout<T>.size)
        let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { value.deallocate() }

        try check(
            AudioObjectGetPropertyData(
                self, &addr,
                UInt32(qualifier?.count ?? 0), qualifier?.baseAddress,
                &size, value),
            "read \(name)")
        return value.pointee
    }

    /// Reads a `CFString`-valued property as a Swift `String`.
    func readString(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        name: String = #function
    ) throws -> String {
        let cf: CFString = try read(selector, scope: scope, name: name)
        return cf as String
    }

    /// Reads a variable-size property into raw bytes.
    func readBytes(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        name: String = #function
    ) throws -> [UInt8] {
        var addr = Self.address(selector, scope: scope, element: element)
        var size: UInt32 = 0
        try check(
            AudioObjectGetPropertyDataSize(self, &addr, 0, nil, &size),
            "size of \(name)")

        var bytes = [UInt8](repeating: 0, count: Int(size))
        try bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Void in
            try check(
                AudioObjectGetPropertyData(self, &addr, 0, nil, &size, raw.baseAddress!),
                "read \(name)")
        }
        return bytes
    }

    func setProperty<T>(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        to value: T,
        name: String = #function
    ) throws {
        var addr = Self.address(selector, scope: scope, element: element)
        var value = value
        try withUnsafeBytes(of: &value) { (raw: UnsafeRawBufferPointer) -> Void in
            try check(
                AudioObjectSetPropertyData(
                    self, &addr, 0, nil, UInt32(raw.count), raw.baseAddress!),
                "set \(name)")
        }
    }
}
