//
//  Diagonostics.swift
//  Amplitude-Swift
//
//  Created by Qingzhuo Zhen on 3/4/24.
//

import Foundation

#if AMPLITUDE_DISABLE_UIKIT
@_spi(Internal) import AmplitudeCoreNoUIKit
#else
@_spi(Internal) import AmplitudeCore
#endif

public class Diagnostics {
    private static let MAX_ERROR_LOGS = 10

    private var errorLogs = NSMutableOrderedSet(capacity: 10)

    private let lock = NSLock()
    private var enabled: Bool

    init() {
        enabled = true
    }

    init(enabled: Bool) {
        self.enabled = enabled
    }

    func setEnabled(_ enabled: Bool) {
        lock.withLock {
            self.enabled = enabled
            if !enabled {
                errorLogs.removeAllObjects()
            }
        }
    }

    func addMalformedEvent(_ error: Error) {
        // Malformed JSON may still contain complete identifiers and event properties.
        addErrorLog("Malformed event JSON discarded: \(error.sanitizedDescription)")
    }

    func addErrorLog(_ log: String) {
        lock.lock()
        defer { lock.unlock() }

        guard enabled else { return }
        errorLogs.add(log)

        // trim to MAX_ERROR_LOGS elements
        while errorLogs.count > Self.MAX_ERROR_LOGS {
            errorLogs.removeObject(at: 0)
        }
    }

    /**
     * Extracts the diagnostics as a JSON string.
     * Warning: This will clear stored diagnostics.
     * @return JSON string of diagnostics or empty if no diagnostics are present.
     */
    func extractDiagnosticsToString() -> String? {
        lock.lock()
        defer { lock.unlock() }

        guard errorLogs.count > 0 else { return nil }

        var diagnostics = [String: [String]]()
        if errorLogs.count > 0, let errorStrings = errorLogs.array as? [String] {
            diagnostics["error_logs"] = errorStrings
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: diagnostics, options: [])
            errorLogs.removeAllObjects()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}
