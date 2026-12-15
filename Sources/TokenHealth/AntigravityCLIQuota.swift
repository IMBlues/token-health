import Darwin
import Foundation
import Security

/// Reads Antigravity account quota via the official `agy` CLI (`agy usage --json`).
///
/// Antigravity 2.40+ no longer exposes `--csrf_token` on the local language server command line
/// and moved auth to the unified macOS Keychain layer instead of `~/.gemini/jetski-standalone-oauth-token`.
/// The official `agy` CLI shares that unified Keychain session and exposes structured quota output
/// without starting a conversation or consuming model turns.
enum AntigravityCLIQuota {
    static let arguments = ["usage", "--json"]
    static let defaultTimeout: TimeInterval = 30
    static let maxOutputBytes = 2_097_152
    static let maxStderrBytes = 65_536

    struct CommandOutput: Equatable, Sendable {
        var exitCode: Int32
        var stdout: Data
        var stderr: Data
    }

    /// Queries the installed, Google-signed `agy` binary. Returns `nil` if no trusted `agy`
    /// binary is installed; throws `GoogleAIError` when `agy` runs and reports a failure.
    static func liveSummary(timeout: TimeInterval = defaultTimeout) async throws -> Data? {
        guard let executableURL = AntigravityCLIResolver.resolve() else {
            return nil
        }
        let output = try await run(executableURL: executableURL, arguments: arguments, timeout: timeout)
        return try parse(output)
    }

    /// Runs `<executableURL> <arguments...>` without blocking Swift's cooperative thread pool.
    static func run(
        executableURL: URL,
        arguments: [String] = arguments,
        timeout: TimeInterval = defaultTimeout
    ) async throws -> CommandOutput {
        try await AntigravityCLIProcessRunner.run(
            executableURL: executableURL,
            arguments: arguments,
            timeout: timeout
        )
    }

    /// Parses `agy usage --json` output into the canonical summary JSON shape that
    /// `GoogleAIQuotaParser.summary(from:)` consumes.
    static func parse(_ output: CommandOutput) throws -> Data {
        if output.exitCode == 0 {
            return try unwrap(output.stdout)
        }

        // Some CLI failures still emit a JSON envelope on stdout with an `error` field.
        if let root = try? JSONSerialization.jsonObject(with: output.stdout) as? [String: Any],
           let message = errorMessage(in: root) {
            throw classifyFailure(message: message, exitCode: output.exitCode)
        }

        let diagnostic = firstDiagnosticLine(in: output.stderr)
            ?? firstDiagnosticLine(in: output.stdout)
            ?? ""
        throw classifyFailure(message: diagnostic, exitCode: output.exitCode)
    }

    /// Extracts `command.data.groups` from the `agy usage --json` envelope and normalizes
    /// snake_case CLI keys (`name`, `remaining_fraction`, `reset_time`) to the canonical
    /// `GoogleAIQuotaParser` summary schema.
    static func unwrap(_ data: Data) throws -> Data {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GoogleAIError.transport("Antigravity CLI returned an unreadable quota payload")
        }

        if let status = root["status"] as? String, status.uppercased() != "SUCCESS" {
            let message = errorMessage(in: root) ?? "Antigravity CLI returned status \(status)"
            throw classifyFailure(message: message, exitCode: nil)
        }

        let payload: [String: Any]?
        if let command = root["command"] as? [String: Any] {
            payload = command["data"] as? [String: Any]
        } else {
            payload = root
        }

        guard let rawGroups = payload?["groups"] as? [[String: Any]] else {
            throw GoogleAIError.transport("Antigravity CLI returned an unreadable quota payload")
        }

        let normalizedGroups: [[String: Any]] = rawGroups.map { rawGroup in
            let title = (rawGroup["name"] as? String)
                ?? (rawGroup["displayName"] as? String)
                ?? ""
            let rawBuckets = rawGroup["buckets"] as? [[String: Any]] ?? []
            let normalizedBuckets = rawBuckets.compactMap(normalizeBucket(_:))
            return [
                "displayName": title,
                "buckets": normalizedBuckets
            ]
        }

        guard let encoded = try? JSONSerialization.data(withJSONObject: ["groups": normalizedGroups]) else {
            throw GoogleAIError.transport("Antigravity CLI returned an unreadable quota payload")
        }
        return encoded
    }

    private static func normalizeBucket(_ raw: [String: Any]) -> [String: Any]? {
        guard let window = raw["window"] as? String, !window.isEmpty else {
            return nil
        }
        let fraction = raw["remaining_fraction"] ?? raw["remainingFraction"]
        let resetTime = (raw["reset_time"] as? String) ?? (raw["resetTime"] as? String)
        let remainingAmount = raw["remaining_amount"] ?? raw["remainingAmount"]
        let description = (raw["description"] as? String)?.lowercased() ?? ""

        // Skip count-only buckets and buckets whose quota is explicitly unavailable: treating a
        // missing `remaining_fraction` on those as proto3-omitted 0.0 would report 100% used.
        if fraction == nil {
            if remainingAmount != nil || description.contains("unavailable") {
                return nil
            }
            guard let resetTime, !resetTime.isEmpty else {
                return nil
            }
        }

        var normalized: [String: Any] = ["window": window]
        if let fraction {
            normalized["remainingFraction"] = fraction
        }
        if let resetTime, !resetTime.isEmpty {
            normalized["resetTime"] = resetTime
        }
        return normalized
    }

    private static func errorMessage(in root: [String: Any]) -> String? {
        for key in ["error", "message", "response"] {
            if let text = root[key] as? String {
                let cleaned = cleanDiagnosticLine(text)
                if !cleaned.isEmpty {
                    return cleaned
                }
            }
        }
        return nil
    }

    private static func firstDiagnosticLine(in data: Data) -> String? {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n")
            .map { cleanDiagnosticLine(String($0)) }
            .filter { !$0.isEmpty }
        if let explicitError = lines.first(where: { $0.lowercased().hasPrefix("error:") }) {
            return stripErrorPrefix(explicitError)
        }
        return lines.first.map(stripErrorPrefix)
    }

    private static func cleanDiagnosticLine(_ line: String) -> String {
        line.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripErrorPrefix(_ line: String) -> String {
        if line.lowercased().hasPrefix("error:") {
            return line.dropFirst("error:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return line
    }

    private static func classifyFailure(message: String, exitCode: Int32?) -> GoogleAIError {
        let lowered = message.lowercased()
        if lowered.contains("sign in")
            || lowered.contains("log in")
            || lowered.contains("authentication required")
            || lowered.contains("unauthenticated") {
            return .notLoggedIn
        }
        if !message.isEmpty {
            return .rpc(message)
        }
        if let exitCode {
            return .rpc("Antigravity CLI exited with status \(exitCode)")
        }
        return .rpc("Antigravity CLI failed")
    }
}

enum AntigravityCLIResolver {
    static func resolve(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        pathEnvironment: String? = ProcessInfo.processInfo.environment["PATH"]
    ) -> URL? {
        for candidate in candidates(homeDirectory: homeDirectory, pathEnvironment: pathEnvironment) {
            let standardized = candidate.standardizedFileURL
            let resolved = standardized.resolvingSymlinksInPath()
            guard standardized.path.hasPrefix("/"),
                  resolved.path.hasPrefix("/"),
                  FileManager.default.isExecutableFile(atPath: resolved.path),
                  AntigravityCLIVerifier.isTrustedGoogleExecutable(resolved) else {
                continue
            }
            return resolved
        }
        return nil
    }

    /// Standard install locations first (the official macOS installer writes `~/.local/bin/agy`),
    /// then any absolute directories on `PATH`. Signature verification filters out unrelated
    /// unsigned `agy` scripts.
    static func candidates(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        pathEnvironment: String? = ProcessInfo.processInfo.environment["PATH"]
    ) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()

        func append(_ url: URL) {
            let path = url.standardizedFileURL.path
            guard path.hasPrefix("/"), seen.insert(path).inserted else {
                return
            }
            result.append(url.standardizedFileURL)
        }

        append(homeDirectory.appendingPathComponent(".local/bin/agy"))
        append(URL(fileURLWithPath: "/opt/homebrew/bin/agy"))
        append(URL(fileURLWithPath: "/usr/local/bin/agy"))

        if let pathEnvironment {
            for entry in pathEnvironment.split(separator: ":") {
                let directory = String(entry).trimmingCharacters(in: .whitespacesAndNewlines)
                guard directory.hasPrefix("/") else {
                    continue
                }
                append(URL(fileURLWithPath: directory).appendingPathComponent("agy"))
            }
        }

        return result
    }
}

private enum AntigravityCLIVerifier {
    private static let googleTeamIdentifier = "EQHXZ8M8AV"
    private static let requirementText = """
    anchor apple generic and \
    certificate 1[field.1.2.840.113635.100.6.2.6] exists and \
    certificate leaf[field.1.2.840.113635.100.6.1.13] exists and \
    certificate leaf[subject.OU] = "EQHXZ8M8AV"
    """

    static func isTrustedGoogleExecutable(_ url: URL) -> Bool {
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        let validationFlags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode,
              SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCheckValidity(staticCode, validationFlags, requirement) == errSecSuccess else {
            return false
        }

        var signingInformation: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &signingInformation) == errSecSuccess,
              let information = signingInformation as? [CFString: Any],
              let teamIdentifier = information[kSecCodeInfoTeamIdentifier] as? String else {
            return false
        }
        return teamIdentifier == googleTeamIdentifier
    }
}

private final class AntigravityCLIProcessRunner: @unchecked Sendable {
    private let process = Process()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let stdoutQueue = DispatchQueue(label: "local.token-health.antigravity-cli.stdout")
    private let stderrQueue = DispatchQueue(label: "local.token-health.antigravity-cli.stderr")
    private let completionQueue = DispatchQueue(label: "local.token-health.antigravity-cli.complete")
    private let lock = NSLock()
    private let timeout: TimeInterval

    private var continuation: CheckedContinuation<AntigravityCLIQuota.CommandOutput, Error>?
    private var stdoutData = Data()
    private var stderrData = Data()
    private var timeoutWorkItem: DispatchWorkItem?
    private var isFinished = false

    private init(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval,
        continuation: CheckedContinuation<AntigravityCLIQuota.CommandOutput, Error>
    ) {
        self.timeout = timeout
        self.continuation = continuation
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
    }

    static func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> AntigravityCLIQuota.CommandOutput {
        try await withCheckedThrowingContinuation { continuation in
            let runner = AntigravityCLIProcessRunner(
                executableURL: executableURL,
                arguments: arguments,
                timeout: timeout,
                continuation: continuation
            )
            runner.start()
        }
    }

    private func start() {
        let group = DispatchGroup()
        group.enter()
        process.terminationHandler = { _ in
            group.leave()
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            complete(.failure(GoogleAIError.transport("Antigravity CLI could not start")))
            return
        }

        group.enter()
        stdoutQueue.async { [self] in
            defer { group.leave() }
            drainStdout()
        }

        group.enter()
        stderrQueue.async { [self] in
            defer { group.leave() }
            drainStderr()
        }

        let workItem = DispatchWorkItem { [self] in
            complete(.failure(GoogleAIError.transport("Antigravity CLI timed out")))
        }
        let shouldSchedule = lock.withLock { () -> Bool in
            guard !isFinished else {
                return false
            }
            timeoutWorkItem = workItem
            return true
        }
        if shouldSchedule {
            completionQueue.asyncAfter(deadline: .now() + timeout, execute: workItem)
        }

        group.notify(queue: completionQueue) { [self] in
            let (stdout, stderr) = lock.withLock { (stdoutData, stderrData) }
            complete(.success(AntigravityCLIQuota.CommandOutput(
                exitCode: process.terminationStatus,
                stdout: stdout,
                stderr: stderr
            )))
        }
    }

    private func drainStdout() {
        let handle = stdoutPipe.fileHandleForReading
        while true {
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                return
            }
            let exceeded = lock.withLock { () -> Bool in
                guard !isFinished else {
                    return false
                }
                stdoutData.append(chunk)
                return stdoutData.count > AntigravityCLIQuota.maxOutputBytes
            }
            if exceeded {
                complete(.failure(GoogleAIError.transport("Antigravity CLI response exceeded the safety limit")))
                return
            }
        }
    }

    private func drainStderr() {
        let handle = stderrPipe.fileHandleForReading
        while true {
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                return
            }
            lock.withLock {
                guard !isFinished, stderrData.count < AntigravityCLIQuota.maxStderrBytes else {
                    return
                }
                let remaining = AntigravityCLIQuota.maxStderrBytes - stderrData.count
                stderrData.append(chunk.prefix(remaining))
            }
        }
    }

    private func complete(_ result: Result<AntigravityCLIQuota.CommandOutput, Error>) {
        let pending: (CheckedContinuation<AntigravityCLIQuota.CommandOutput, Error>, DispatchWorkItem?)? = lock.withLock {
            guard !isFinished, let continuation else {
                return nil
            }
            isFinished = true
            self.continuation = nil
            let workItem = timeoutWorkItem
            timeoutWorkItem = nil
            return (continuation, workItem)
        }
        guard let (continuation, workItem) = pending else {
            return
        }

        workItem?.cancel()
        if process.isRunning {
            process.terminate()
            let process = process
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                guard process.isRunning else {
                    return
                }
                Darwin.kill(process.processIdentifier, SIGKILL)
            }
        }
        continuation.resume(with: result)
    }
}
