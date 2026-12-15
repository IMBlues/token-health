import Foundation
import Testing
@testable import TokenHealth

struct AntigravityCLIQuotaTests {
    /// Captured `agy usage --json` payload (v1.5.31).
    private let sampleJSON = Data(#"""
    {
      "conversation_id": "",
      "status": "SUCCESS",
      "response": "Gemini Models\tWeekly Limit Remaining\t82%\t2026-12-21T17:53:11Z\n",
      "duration_seconds": 0,
      "num_turns": 0,
      "command": {
        "name": "usage",
        "data": {
          "description": "Within each group, models share a weekly limit and a 5-hour limit.",
          "groups": [
            {
              "name": "Gemini Models",
              "description": "Models within this group: Gemini 4 Neon, Gemini 4 Carbon",
              "buckets": [
                {
                  "id": "gemini-weekly",
                  "name": "Weekly Limit Remaining",
                  "window": "weekly",
                  "remaining_fraction": 0.823678731918335,
                  "reset_time": "2026-12-21T17:53:11Z"
                },
                {
                  "id": "gemini-5h",
                  "name": "Five Hour Limit Remaining",
                  "window": "5h",
                  "remaining_fraction": 0.7621393203735352,
                  "reset_time": "2026-12-15T13:04:03Z"
                }
              ]
            },
            {
              "name": "Claude and GPT models",
              "description": "Models within this group: Claude Opus 5.5, Claude Sonnet 5.5",
              "buckets": [
                {
                  "id": "3p-weekly",
                  "name": "Weekly Limit Remaining",
                  "window": "weekly",
                  "remaining_fraction": 0.5,
                  "reset_time": "2026-12-18T08:29:34Z"
                },
                {
                  "id": "3p-5h",
                  "name": "Five Hour Limit Remaining",
                  "window": "5h",
                  "remaining_fraction": 1
                }
              ]
            }
          ]
        }
      }
    }
    """#.utf8)

    @Test
    func unwrapsLiveCLIEnvelopeIntoAllFourQuotaWindows() throws {
        let output = AntigravityCLIQuota.CommandOutput(exitCode: 0, stdout: sampleJSON, stderr: Data())
        let summaryData = try AntigravityCLIQuota.parse(output)
        let summary = try GoogleAIQuotaParser.summary(from: summaryData)
        let usages = summary.usages

        #expect(usages.map(\.label) == [
            "Gemini Week", "Gemini 5h", "Claude & GPT Week", "Claude & GPT 5h"
        ])
        #expect(usages.map(\.used) == [18, 24, 50, 0])
        #expect(usages[0].resetDate == ISO8601DateFormatter().date(from: "2026-12-21T17:53:11Z"))
        #expect(usages[3].resetDate == nil)
    }

    @Test
    func skipsCountOnlyAndUnavailableBucketsWhileKeepingExhaustedFractionBuckets() throws {
        let json = Data(#"""
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    { "window": "weekly", "remaining_amount": 42, "reset_time": "2026-12-21T17:53:11Z" },
                    { "window": "5h", "description": "quota info unavailable", "reset_time": "2026-12-15T13:04:03Z" }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    { "window": "weekly", "reset_time": "2026-12-18T08:29:34Z" },
                    { "window": "5h", "remaining_fraction": 0 }
                  ]
                }
              ]
            }
          }
        }
        """#.utf8)

        let summaryData = try AntigravityCLIQuota.unwrap(json)
        let usages = try GoogleAIQuotaParser.summary(from: summaryData).usages

        #expect(usages.map(\.label) == ["Claude & GPT Week", "Claude & GPT 5h"])
        #expect(usages.map(\.used) == [100, 100])
    }

    @Test
    func signInStderrMessageMapsToNotLoggedIn() {
        let output = AntigravityCLIQuota.CommandOutput(
            exitCode: 1,
            stdout: Data(),
            stderr: Data("Error: Please sign in to view account usage. Launch the CLI without arguments to sign in.\n".utf8)
        )

        #expect(throws: GoogleAIError.self) {
            _ = try AntigravityCLIQuota.parse(output)
        }
        do {
            _ = try AntigravityCLIQuota.parse(output)
            Issue.record("expected error")
        } catch let error as GoogleAIError {
            #expect(error.state == .needsConfiguration)
            #expect(error.message == "Log in with Antigravity")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test
    func nonAuthCLIErrorPreservesCleanDiagnosticMessage() {
        let output = AntigravityCLIQuota.CommandOutput(
            exitCode: 1,
            stdout: Data(),
            stderr: Data("Error: Post \"https://oauth2.googleapis.com/token\": EOF\n".utf8)
        )

        do {
            _ = try AntigravityCLIQuota.parse(output)
            Issue.record("expected error")
        } catch let error as GoogleAIError {
            #expect(error.state == .unavailable)
            #expect(error.message == #"Post "https://oauth2.googleapis.com/token": EOF"#)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test
    func nonSuccessStatusEnvelopeReportsError() {
        let json = Data(#"{"status":"ERROR","error":"Usage is unavailable with GEMINI_API_KEY"}"#.utf8)
        let output = AntigravityCLIQuota.CommandOutput(exitCode: 0, stdout: json, stderr: Data())

        do {
            _ = try AntigravityCLIQuota.parse(output)
            Issue.record("expected error")
        } catch let error as GoogleAIError {
            #expect(error.state == .unavailable)
            #expect(error.message == "Usage is unavailable with GEMINI_API_KEY")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test
    func malformedOutputThrowsTransportError() {
        let output = AntigravityCLIQuota.CommandOutput(exitCode: 0, stdout: Data("not json".utf8), stderr: Data())

        do {
            _ = try AntigravityCLIQuota.parse(output)
            Issue.record("expected error")
        } catch let error as GoogleAIError {
            #expect(error.state == .unavailable)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test
    func resolverPrioritizesStandardInstallPathsAndDeduplicatesPathEntries() {
        let home = URL(fileURLWithPath: "/Users/tester")
        let candidates = AntigravityCLIResolver.candidates(
            homeDirectory: home,
            pathEnvironment: "/Users/tester/.local/bin:relative/dir:/custom/bin:/usr/local/bin"
        )

        #expect(candidates.map(\.path) == [
            "/Users/tester/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/custom/bin/agy"
        ])
    }

    @Test
    func processRunnerCapturesOutputAndEnforcesTimeout() async throws {
        let ok = try await AntigravityCLIQuota.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf 'hello-out'; printf 'hello-err' >&2"],
            timeout: 5
        )
        #expect(ok.exitCode == 0)
        #expect(String(decoding: ok.stdout, as: UTF8.self) == "hello-out")
        #expect(String(decoding: ok.stderr, as: UTF8.self) == "hello-err")

        do {
            _ = try await AntigravityCLIQuota.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "sleep 5"],
                timeout: 0.2
            )
            Issue.record("expected timeout error")
        } catch let error as GoogleAIError {
            #expect(error.state == .unavailable)
            #expect(error.message == "Antigravity CLI timed out")
        }
    }
}
