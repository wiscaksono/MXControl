import Foundation
import os

/// Structured loggers for MXControl. Prefer these over the legacy global
/// logger so Console/log stream can filter by subsystem category.
public enum MXLog {
    public static let discovery = Logger(subsystem: "com.wiscaksono.mxcontrol", category: "discovery")
    public static let transport = Logger(subsystem: "com.wiscaksono.mxcontrol", category: "transport")
    public static let scroll = Logger(subsystem: "com.wiscaksono.mxcontrol", category: "scroll")
    public static let device = Logger(subsystem: "com.wiscaksono.mxcontrol", category: "device")
    public static let audio = Logger(subsystem: "com.wiscaksono.mxcontrol", category: "audio")
    public static let input = Logger(subsystem: "com.wiscaksono.mxcontrol", category: "input")
    public static let app = Logger(subsystem: "com.wiscaksono.mxcontrol", category: "app")
}

/// Legacy global logger kept for callers that have not moved to MXLog.
public let logger = Logger(subsystem: "com.wiscaksono.mxcontrol", category: "general")

// MARK: - Debug File Logger

#if DEBUG
/// Write debug log directly to file, bypassing macOS privacy filtering.
private let debugLogFile: FileHandle? = {
    let path = "/tmp/mxcontrol_debug.log"
    FileManager.default.createFile(atPath: path, contents: nil)
    return FileHandle(forWritingAtPath: path)
}()

nonisolated(unsafe) private let debugDateFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

private let debugLogQueue = DispatchQueue(label: "com.mxcontrol.debuglog")

public func debugLog(_ message: String) {
    let ts = debugDateFormatter.string(from: Date())
    let line = "[\(ts)] \(message)\n"
    debugLogQueue.async {
        debugLogFile?.seekToEndOfFile()
        debugLogFile?.write(line.data(using: .utf8) ?? Data())
    }
}
#else
@inline(__always) public func debugLog(_ message: @autoclosure () -> String) {}
#endif
