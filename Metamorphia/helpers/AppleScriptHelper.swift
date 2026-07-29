/*
 * Metamorphia
 * Copyright (C) 2024-2026 Metamorphia Contributors
 *
 * Originally from boring.notch project
 * Modified and adapted for Metamorphia
 * See NOTICE for details.
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <https://www.gnu.org/licenses/>.
 */

import Foundation

class AppleScriptHelper {
    @discardableResult
    class func execute(_ scriptText: String, timeoutSeconds: TimeInterval? = nil) async throws -> NSAppleEventDescriptor? {
        if let timeoutSeconds {
            return try await executeWithTimeout(scriptText, timeoutSeconds: timeoutSeconds)
        }

        return try await executeWithoutTimeout(scriptText)
    }

    @discardableResult
    private class func executeWithTimeout(_ scriptText: String, timeoutSeconds: TimeInterval) async throws -> NSAppleEventDescriptor? {
        try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var didResume = false

            func resumeOnce(_ result: Result<NSAppleEventDescriptor?, Error>) {
                lock.lock()
                guard !didResume else {
                    lock.unlock()
                    return
                }
                didResume = true
                lock.unlock()

                switch result {
                case .success(let descriptor):
                    continuation.resume(returning: descriptor)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }

            Task.detached(priority: .userInitiated) {
                do {
                    let descriptor = try await executeWithoutTimeout(scriptText)
                    resumeOnce(.success(descriptor))
                } catch {
                    resumeOnce(.failure(error))
                }
            }

            Task.detached(priority: .userInitiated) {
                let nanoseconds = UInt64(max(timeoutSeconds, 0.1) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
                resumeOnce(.failure(NSError(
                    domain: "AppleScriptError",
                    code: 408,
                    userInfo: [NSLocalizedDescriptionKey: "AppleScript timed out after \(timeoutSeconds) seconds"]
                )))
            }
        }
    }

    @discardableResult
    private class func executeWithoutTimeout(_ scriptText: String) async throws -> NSAppleEventDescriptor? {
        // NSAppleScript is NOT thread-safe — the Carbon OSA engine must run on the
        // main thread (it needs the main run loop / Apple Event Manager). Running it
        // on a background/cooperative-pool thread intermittently returns nil or
        // corrupts the engine (EXC_BAD_ACCESS in TUASFrame::UnlinkTo). Serialize on main.
        try await MainActor.run {
            guard let script = NSAppleScript(source: scriptText) else {
                throw NSError(domain: "AppleScriptError", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Failed to compile AppleScript"])
            }
            var error: NSDictionary?
            let descriptor = script.executeAndReturnError(&error)
            if let error {
                throw NSError(domain: "AppleScriptError", code: 1, userInfo: error as? [String: Any])
            }
            return descriptor
        }
    }
    
    class func executeVoid(_ scriptText: String) async throws {
        _ = try await execute(scriptText)
    }

    /// Run a script OUT OF PROCESS via `/usr/bin/osascript`.
    ///
    /// `execute(_:)` above runs NSAppleScript inside `MainActor.run`, so the
    /// main thread is blocked for the entire Apple Event round-trip — and the
    /// timeout only abandons the *wait*, it can't unblock the run loop. For a
    /// script that talks to a heavyweight app (PowerPoint, Music) that's
    /// hundreds of milliseconds to tens of seconds of frozen UI. A subprocess
    /// is genuinely cancellable and never touches the main thread.
    ///
    /// Returns nil on failure or timeout; `errorOutput` carries stderr for
    /// callers that want to explain what went wrong.
    @discardableResult
    class func runOutOfProcess(
        _ scriptText: String,
        timeoutSeconds: TimeInterval = 30
    ) async -> (output: String?, errorOutput: String?) {
        await withCheckedContinuation { continuation in
            let process = Process()
            let stdout = Pipe()
            let stderr = Pipe()
            let lock = NSLock()
            var didResume = false
            func resumeOnce(_ value: (String?, String?)) {
                lock.lock(); defer { lock.unlock() }
                guard !didResume else { return }
                didResume = true
                continuation.resume(returning: value)
            }

            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", scriptText]
            process.standardOutput = stdout
            process.standardError = stderr
            process.terminationHandler = { proc in
                let out = String(
                    data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8
                )?.trimmingCharacters(in: .whitespacesAndNewlines)
                let err = String(
                    data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8
                )?.trimmingCharacters(in: .whitespacesAndNewlines)
                resumeOnce(proc.terminationStatus == 0 ? (out, nil) : (nil, err))
            }

            do {
                try process.run()
            } catch {
                resumeOnce((nil, error.localizedDescription))
                return
            }

            Task.detached(priority: .userInitiated) {
                try? await Task.sleep(nanoseconds: UInt64(max(timeoutSeconds, 0.1) * 1_000_000_000))
                if process.isRunning { process.terminate() }
                resumeOnce((nil, "timed out after \(Int(timeoutSeconds))s"))
            }
        }
    }
}
