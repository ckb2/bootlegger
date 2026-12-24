import CoreAudio
import Foundation

enum BootleggerError: Error, CustomStringConvertible {
    case invalidArgument(String)
    case appNotRunning(String)
    case unsupportedTapFormat(AudioStreamBasicDescription)
    case appleScript(String)
    case unexpectedReply(String)
    case encoder(String)

    var description: String {
        switch self {
        case let .invalidArgument(message):
            return message
        case let .appNotRunning(bundleID):
            return "\(bundleID) is not running."
        case let .unsupportedTapFormat(asbd):
            return
                "The tap produced a format bootlegger cannot handle "
                + "(\(asbd.mChannelsPerFrame) ch, \(asbd.mSampleRate) Hz, format ID \(asbd.mFormatID))."
        case let .appleScript(message):
            return "Music.app scripting failed: \(message)"
        case let .unexpectedReply(message):
            return "Music.app returned something unexpected: \(message)"
        case let .encoder(message):
            return "Encoding failed: \(message)"
        }
    }
}
