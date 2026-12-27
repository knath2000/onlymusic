import Foundation
import os

/// How serious a log line is. Raw values are what the injected scripts send.
enum LogLevel: String {
    case debug, info, warn, error

    /// Unknown levels count as `info`.
    init(scriptLevel: String?) {
        self = scriptLevel.flatMap(LogLevel.init(rawValue:)) ?? .info
    }
}

/// os_log categories used across the app. Filter Console.app by process "Onlymusic"
/// (subsystem `com.knath88.onlymusic`).
enum Log {
    private static let subsystem = "com.knath88.onlymusic"

    static let web = Logger(subsystem: subsystem, category: "web")
    static let bridge = Logger(subsystem: subsystem, category: "bridge")
    static let ads = Logger(subsystem: subsystem, category: "ads")
    static let background = Logger(subsystem: subsystem, category: "background")
    static let diagnostics = Logger(subsystem: subsystem, category: "diagnostics")

    /// Maps an injected script's bridge name to its os_log category.
    static func logger(forScript script: String) -> Logger {
        switch script {
        case "adblock": return ads
        case "background": return background
        case "music": return bridge
        case "ui-cleanup": return web
        default: return bridge
        }
    }

    static func log(script: String, level: LogLevel, message: String) {
        let logger = logger(forScript: script)
        switch level {
        case .error:
            logger.error("[\(script, privacy: .public)] \(message, privacy: .public)")
        case .warn:
            logger.warning("[\(script, privacy: .public)] \(message, privacy: .public)")
        case .debug:
            logger.debug("[\(script, privacy: .public)] \(message, privacy: .public)")
        case .info:
            logger.info("[\(script, privacy: .public)] \(message, privacy: .public)")
        }
    }
}
