// iGlucco - iOS/Mac CGM Monitor
// Services/DiagnosticLog.swift
// In-app diagnostic log for real-time debugging visible on the Sensors tab.
// print() goes to stdout (invisible when launched via `open`) and Logger
// is filtered by default in Console.app, so this provides an in-app buffer.

import Foundation

/// Thread-safe in-app diagnostic log buffer.
/// Entries are appended via the global `dlog()` function and displayed
/// in a scrollable text area on the Sensors tab.
///
/// Usage:
///   dlog("Some diagnostic message")         // appends + print()s
///   DiagnosticLog.shared.entries             // read from SwiftUI
///   DiagnosticLog.shared.clear()             // clear buffer
@MainActor
final class DiagnosticLog: ObservableObject {
    static let shared = DiagnosticLog()

    /// Maximum number of log lines to keep (oldest dropped first)
    private static let maxEntries = 500

    /// The log buffer — newest entries at the end
    @Published private(set) var entries: [String] = []

    /// Monotonically increasing entry ID for SwiftUI diffing
    @Published private(set) var entryCount: Int = 0

    private init() {}

    /// Append a line. Called from `dlog()`.
    func append(_ message: String) {
        let ts = Self.timestampFormatter.string(from: Date())
        let line = "[\(ts)] \(message)"
        entries.append(line)
        entryCount += 1

        // Trim oldest if over limit
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
    }

    /// Clear all log entries
    func clear() {
        entries.removeAll()
    }

    /// Full log text (for copy-to-clipboard)
    var fullText: String {
        entries.joined(separator: "\n")
    }

    // MARK: - Timestamp Formatter

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
}

// MARK: - Global dlog() function

/// Log a diagnostic message to both stdout (print) and the in-app DiagnosticLog buffer.
/// Safe to call from any thread — dispatches to MainActor for the buffer append.
///
/// Usage: `dlog("F003 frame received: 17 bytes")`
func dlog(_ message: String) {
    // Write directly to stdout using FileHandle — bypasses all buffering
    // (Swift's print() and C's stdout buffer don't always sync when piped/redirected)
    let line = message + "\n"
    if let data = line.data(using: .utf8) {
        FileHandle.standardOutput.write(data)
    }

    // Append to in-app buffer on main thread
    Task { @MainActor in
        DiagnosticLog.shared.append(message)
    }
}
