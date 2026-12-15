import Foundation
import Testing
@testable import TokenHealth

/// Records what the provider actually put on the wire and answers with canned payloads, so the
/// whole fetch path — credential file, token refresh, both RPCs — runs without a network.
private actor StubTransport {
    struct Call: Sendable {
        var url: String
        var bearer: String?
        var body: String
        var userAgent: String?
    }

    private(set) var calls: [Call] = []
    /// The client ids and secrets the token endpoint will accept. Anything else is `invalid_client`,
    /// which is exactly how Google answers a mismatched Antigravity client.
    private var acceptedClients: Set<String> = []
    private var responses: [String: (status: Int, body: String)] = [:]

    func accept(clientID: String, secret: String, accessToken: String) {
        acceptedClients.insert("\(clientID)|\(secret)")
        responses["POST \(tokenEndpoint)"] = (
            200,
            #"{"access_token":"\#(accessToken)","expires_in":3600,"token_type":"Bearer"}"#
        )
    }

    func respond(to url: String, status: Int = 200, with body: String) {
        responses["POST \(url)"] = (status, body)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url?.absoluteString ?? ""
        let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        calls.append(Call(
            url: url,
            bearer: request.value(forHTTPHeaderField: "Authorization"),
            body: body,
            userAgent: request.value(forHTTPHeaderField: "User-Agent")
        ))

        guard let canned = responses["POST \(url)"] else {
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }
        if url == tokenEndpoint {
            let fields = Self.formFields(body)
            let key = "\(fields["client_id"] ?? "")|\(fields["client_secret"] ?? "")"
            guard acceptedClients.contains(key) else {
                return (
                    Data(#"{"error":"invalid_client"}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                )
            }
        }
        return (
            Data(canned.body.utf8),
            HTTPURLResponse(url: request.url!, statusCode: canned.status, httpVersion: nil, headerFields: nil)!
        )
    }

    private static func formFields(_ body: String) -> [String: String] {
        var fields: [String: String] = [:]
        for pair in body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else {
                continue
            }
            fields[String(parts[0])] = String(parts[1]).removingPercentEncoding ?? String(parts[1])
        }
        return fields
    }
}

private let tokenEndpoint = "https://oauth2.googleapis.com/token"
private let codeAssistEndpoint = "https://cloudcode-pa.googleapis.com"

struct GoogleAIUsageProviderTests {
    private let config = ServiceConfig(displayName: "Google AI", providerKind: .googleAI, authMode: .api)

    private var loadCodeAssist: String {
        #"""
        {
          "currentTier": { "id": "free-tier", "name": "Antigravity" },
          "paidTier": { "id": "g1-pro-tier", "name": "Google AI Pro" },
          "cloudaicompanionProject": "aicode-consumers"
        }
        """#
    }

    private var quotaSummary: String {
        #"""
        {
          "groups": [
            { "displayName": "Gemini Models", "buckets": [
                { "window": "weekly", "resetTime": "2026-10-23T07:03:07Z", "remainingFraction": 0.4 },
                { "window": "5h", "resetTime": "2026-10-16T12:03:07Z", "remainingFraction": 1 }
              ] },
            { "displayName": "Claude and GPT models", "buckets": [
                { "window": "weekly", "resetTime": "2026-10-23T07:03:07Z", "remainingFraction": 1 },
                { "window": "5h", "resetTime": "2026-10-16T12:03:07Z", "remainingFraction": 1 }
              ] }
          ]
        }
        """#
    }

    private var availableModels: String {
        #"""
        {
          "models": {
            "gemini-3.6-flash-high": {
              "displayName": "Gemini 3.6 Flash (High)",
              "quotaInfo": { "remainingFraction": 0.6, "resetTime": "2026-10-16T12:16:27Z" }
            },
            "claude-opus-5-5-high": {
              "displayName": "Claude Opus 5.5 (High)",
              "quotaInfo": { "remainingFraction": 0.2, "resetTime": "2026-10-16T12:16:27Z" }
            }
          }
        }
        """#
    }

    private var localUserStatus: Data {
        Data(#"""
        {"userStatus":{
          "userTier":{"name":"Google AI Pro"},
          "planStatus":{"planInfo":{"planName":"Pro"}},
          "cascadeModelConfigData":{"clientModelConfigs":[
            {"modelId":"gemini-4-argon-high","label":"Gemini 4 Argon (High)",
             "quotaInfo":{"resetTime":"2026-10-23T06:38:56Z"}},
            {"modelId":"claude-opus-5-5-high","label":"Claude Opus 5.5 (High)",
             "quotaInfo":{"remainingFraction":0.2,"resetTime":"2026-10-16T12:16:27Z"}},
            {"modelId":"internal","label":"Internal"}
          ]}
        }}
        """#.utf8)
    }

    /// A token file plus an Antigravity binary carrying the two ids and two secrets, and a
    /// transport that accepts only the real pairing.
    ///
    /// The clock is pinned rather than left at `Date()`: the fixture's expiry is a fixed instant,
    /// so a test that reads the real clock flips from "fresh" to "expired" the moment the wall
    /// clock walks past it, and every assertion about the fresh path starts failing at 15:52.
    private func makeHarness(
        accessToken: String = "ya29.fresh",
        expiry: String = "2026-10-16T15:52:07.431752+08:00",
        now: Date? = ISO8601DateFormatter().date(from: "2026-10-16T07:00:00Z"),
        acceptClients: [(clientID: String, secret: String, accessToken: String)] = [],
        localSummary: Data? = nil,
        localStatus: Data? = nil,
        cliUsage: (@Sendable () async throws -> Data?)? = nil
    ) async throws -> (provider: GoogleAIUsageProvider, transport: StubTransport, credentialURL: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("google-ai-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let credentialURL = directory.appendingPathComponent("jetski-standalone-oauth-token")
        try Data(#"""
        {"token":{"access_token":"\#(accessToken)","refresh_token":"1//0e","expiry":"\#(expiry)"}}
        """#.utf8).write(to: credentialURL)

        let binaryURL = directory.appendingPathComponent("language_server")
        try Data(#"""
        ...runtime\#(GoogleAIFixtureCredentials.clientIDOne)[Auth...
        ...arena\#(GoogleAIFixtureCredentials.clientIDTwo)http:...
        ...authorize\#(GoogleAIFixtureCredentials.secretOne)https://cloudcode...
        ...\#(GoogleAIFixtureCredentials.secretTwo)decoding...
        """#.utf8).write(to: binaryURL)

        let transport = StubTransport()
        for client in acceptClients {
            await transport.accept(clientID: client.clientID, secret: client.secret, accessToken: client.accessToken)
        }
        let summary = quotaSummary
        let models = availableModels
        let codeAssist = loadCodeAssist
        await transport.respond(to: "\(codeAssistEndpoint)/v1internal:loadCodeAssist", with: codeAssist)
        await transport.respond(to: "\(codeAssistEndpoint)/v1internal:retrieveUserQuotaSummary", with: summary)
        await transport.respond(to: "\(codeAssistEndpoint)/v1internal:fetchAvailableModels", with: models)

        let clock = now ?? Date()
        let environment = GoogleAIUsageProvider.Environment(
            credentialFileURL: credentialURL,
            antigravityBinaryURL: binaryURL,
            tokenEndpoint: URL(string: tokenEndpoint)!,
            codeAssistEndpoint: URL(string: codeAssistEndpoint)!,
            userAgent: "antigravity/2.23.1",
            localSession: {
                localSummary == nil
                    ? nil
                    : AntigravityLocalQuota.Session(csrfToken: "csrf", ports: [1234])
            },
            sendLocal: { request in
                let data: Data?
                switch request.url?.lastPathComponent {
                case "RetrieveUserQuotaSummary": data = localSummary
                case "GetUserStatus": data = localStatus
                default: data = nil
                }
                return (
                    data ?? Data(),
                    HTTPURLResponse(
                        url: URL(string: "https://127.0.0.1:1234")!,
                        statusCode: data == nil ? 404 : 200, httpVersion: nil, headerFields: nil
                    )!
                )
            },
            cliUsage: cliUsage ?? { nil },
            now: { clock },
            send: { try await transport.send($0) }
        )
        return (GoogleAIUsageProvider(environment: environment), transport, credentialURL)
    }

    @Test
    func aFreshTokenIsUsedWithoutAskingForANewOne() async throws {
        let harness = try await makeHarness()

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .ready)
        let calls = await harness.transport.calls
        #expect(!calls.contains { $0.url == tokenEndpoint }, "the token was still fresh")
        #expect(calls.allSatisfy { $0.bearer == "Bearer ya29.fresh" })
    }

    @Test
    func anExpiredTokenIsRefreshedBeforeTheFirstCall() async throws {
        let harness = try await makeHarness(
            expiry: "2020-01-01T00:00:00Z",
            acceptClients: [(
                clientID: "\(GoogleAIFixtureCredentials.clientIDTwo)",
                secret: "\(GoogleAIFixtureCredentials.secretTwo)",
                accessToken: "ya29.renewed"
            )]
        )

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .ready)
        let calls = await harness.transport.calls
        // The renewal has to land before the first RPC: every later call carries the new token.
        #expect(calls.contains { $0.url == tokenEndpoint })
        #expect(calls.allSatisfy { $0.url == tokenEndpoint || $0.bearer == "Bearer ya29.renewed" })
    }

    @Test
    func anUnchangedCredentialReusesItsRefreshedToken() async throws {
        let harness = try await makeHarness(
            expiry: "2020-01-01T00:00:00Z",
            acceptClients: [(
                clientID: GoogleAIFixtureCredentials.clientIDOne,
                secret: GoogleAIFixtureCredentials.secretOne,
                accessToken: "ya29.renewed"
            )]
        )

        _ = await harness.provider.fetchUsage(config: config, secrets: .empty)
        let firstCalls = await harness.transport.calls
        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)
        let secondCalls = await harness.transport.calls.dropFirst(firstCalls.count)

        #expect(snapshot.state == .ready)
        #expect(!secondCalls.contains { $0.url == tokenEndpoint })
        #expect(secondCalls.allSatisfy { $0.bearer == "Bearer ya29.renewed" })
    }

    @Test
    func switchingAccountsInvalidatesThePreviouslyRefreshedToken() async throws {
        let harness = try await makeHarness(
            expiry: "2020-01-01T00:00:00Z",
            acceptClients: [(
                clientID: GoogleAIFixtureCredentials.clientIDOne,
                secret: GoogleAIFixtureCredentials.secretOne,
                accessToken: "ya29.account-a"
            )]
        )
        _ = await harness.provider.fetchUsage(config: config, secrets: .empty)

        for account in ["account-b", "account-a-returned"] {
            try Data(#"""
            {"token":{"access_token":"ya29.expired-\#(account)",
              "refresh_token":"1//\#(account)","expiry":"2020-01-01T00:00:00Z"}}
            """#.utf8).write(to: harness.credentialURL)
            await harness.transport.accept(
                clientID: GoogleAIFixtureCredentials.clientIDOne,
                secret: GoogleAIFixtureCredentials.secretOne,
                accessToken: "ya29.\(account)"
            )
            let previousCount = await harness.transport.calls.count

            let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)
            let calls = await harness.transport.calls.dropFirst(previousCount)

            #expect(snapshot.state == .ready)
            #expect(calls.contains { $0.url == tokenEndpoint })
            #expect(calls.allSatisfy { $0.url == tokenEndpoint || $0.bearer == "Bearer ya29.\(account)" })
        }
    }

    @Test
    func everyCandidateIsTriedUntilGoogleAcceptsOne() async throws {
        // The real pairing is the last of the four, so a scanner that stopped at the first
        // candidate — or that paired an id with the wrong secret — would never refresh.
        let harness = try await makeHarness(
            expiry: "2020-01-01T00:00:00Z",
            acceptClients: [(
                clientID: "\(GoogleAIFixtureCredentials.clientIDTwo)",
                secret: "\(GoogleAIFixtureCredentials.secretTwo)",
                accessToken: "ya29.renewed"
            )]
        )

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .ready)
        let tokenCalls = await harness.transport.calls.filter { $0.url == tokenEndpoint }
        #expect(tokenCalls.count == 4, "all four id-and-secret pairings, the accepted one last")
    }

    @Test
    func everyCallIdentifiesAsAnAntigravityClient() async throws {
        // Not decoration: without a User-Agent naming Antigravity, `loadCodeAssist` answers with an
        // `UNSUPPORTED_CLIENT` tier and withholds the account's project, and every quota call after
        // it comes back 403 SUBSCRIPTION_REQUIRED.
        let harness = try await makeHarness()

        _ = await harness.provider.fetchUsage(config: config, secrets: .empty)

        let calls = await harness.transport.calls
        #expect(!calls.isEmpty)
        #expect(calls.allSatisfy { $0.userAgent?.lowercased().contains("antigravity") == true })
    }

    @Test
    func everyCallCarriesTheAntigravityVersion() async throws {
        // The backend reads the version off the User-Agent and trims what it sends back to a client
        // it does not recognise: an unversioned `antigravity` came back with 29 models where
        // `antigravity/2.23.1` came back with 35, and the daily host dropped a whole quota group.
        let harness = try await makeHarness()

        _ = await harness.provider.fetchUsage(config: config, secrets: .empty)

        let calls = await harness.transport.calls
        #expect(calls.allSatisfy { $0.userAgent == "antigravity/2.23.1" })
    }

    @Test
    func aMissingTokenFileAsksTheUserToLogIn() async throws {
        let harness = try await makeHarness()
        try FileManager.default.removeItem(at: harness.credentialURL)

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .needsConfiguration)
        #expect(snapshot.statusMessage == "Log in with Antigravity")
    }

    @Test
    func aRefreshGoogleRefusesIsUnavailable() async throws {
        // No accepted client at all: every candidate comes back `invalid_client`.
        let harness = try await makeHarness(expiry: "2020-01-01T00:00:00Z")

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .unavailable)
        #expect(snapshot.usages.isEmpty)
    }

    @Test
    func aQuotaRpcThatFailsIsUnavailable() async throws {
        let harness = try await makeHarness()
        await harness.transport.respond(
            to: "\(codeAssistEndpoint)/v1internal:retrieveUserQuotaSummary",
            status: 500,
            with: "boom"
        )

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .unavailable)
    }

    @Test
    func aModelCatalogueThatFailsOnlyCostsTheTable() async throws {
        let harness = try await makeHarness()
        await harness.transport.respond(
            to: "\(codeAssistEndpoint)/v1internal:fetchAvailableModels",
            status: 500,
            with: "boom"
        )

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .ready)
        let detail = try #require(snapshot.detail)
        #expect(!detail.headline.isEmpty, "the quota rows are still there")
        #expect(detail.tables.isEmpty, "only the per-model table is missing")
    }

    // MARK: - the snapshot the fetch path builds

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TOKEN_HEALTH_LIVE_GOOGLE_AI"] == "1"))
    func readsLiveAntigravityQuota() async throws {
        let snapshot = await GoogleAIUsageProvider().fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .ready, "Live Google AI status: \(snapshot.statusMessage)")
        #expect(!snapshot.usages.isEmpty)
        #expect(snapshot.detail?.headline.isEmpty == false)
        #expect(snapshot.detail?.groups.isEmpty == false)
        print(
            "Google AI live: status=\(snapshot.statusMessage), plan=\(snapshot.planName ?? "nil"), "
                + "windows=\(snapshot.usages.count), groups=\(snapshot.detail?.groups.count ?? 0), "
                + "modelRows=\(snapshot.detail?.tables.first?.rows.count ?? 0)"
        )
    }

    @Test
    func officialCLISuppliesQuotaWithoutLegacyTokenFileOrLocalServer() async throws {
        let cliEnvelope = Data(#"""
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    { "window": "weekly", "remaining_fraction": 0.82, "reset_time": "2026-12-21T17:53:11Z" },
                    { "window": "5h", "remaining_fraction": 0.76, "reset_time": "2026-12-15T13:04:03Z" }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    { "window": "weekly", "remaining_fraction": 0.5, "reset_time": "2026-12-18T08:29:34Z" },
                    { "window": "5h", "remaining_fraction": 1 }
                  ]
                }
              ]
            }
          }
        }
        """#.utf8)
        let harness = try await makeHarness(
            cliUsage: { try AntigravityCLIQuota.unwrap(cliEnvelope) }
        )
        try FileManager.default.removeItem(at: harness.credentialURL)

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .ready)
        #expect(snapshot.statusMessage == "Antigravity CLI")
        #expect(snapshot.usages.map(\.label) == [
            "Gemini Week", "Gemini 5h", "Claude & GPT Week", "Claude & GPT 5h"
        ])
        #expect(snapshot.usages.map(\.used) == [18, 24, 50, 0])
        let detail = try #require(snapshot.detail)
        #expect(detail.headline.map(\.label) == ["Gemini 5h", "Gemini Week", "Claude & GPT 5h", "Claude & GPT Week"])
        #expect(detail.groups.map(\.title) == ["Gemini", "Claude & GPT"])
        #expect(await harness.transport.calls.isEmpty)
    }

    @Test
    func officialCLISignInFailureAsksUserToLogInInsteadOfUsingStaleTokenFile() async throws {
        let harness = try await makeHarness(
            cliUsage: { throw GoogleAIError.notLoggedIn }
        )

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .needsConfiguration)
        #expect(snapshot.statusMessage == "Log in with Antigravity")
        #expect(await harness.transport.calls.isEmpty)
    }

    @Test
    func officialCLITransportFailureIsSurfacedAsUnavailable() async throws {
        let harness = try await makeHarness(
            cliUsage: { throw GoogleAIError.transport("Antigravity CLI timed out") }
        )
        try FileManager.default.removeItem(at: harness.credentialURL)

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .unavailable)
        #expect(snapshot.statusMessage == "Antigravity CLI timed out")
        #expect(await harness.transport.calls.isEmpty)
    }

    @Test
    func theLiveProviderTalksToTheDailyHost() {
        // The two hosts are not interchangeable, and this is the whole of a reported bug where the
        // card disagreed with Antigravity's own Models & Usage page. At one and the same moment,
        // with one and the same token:
        //
        //   cloudcode-pa        both Gemini pools remainingFraction = 1
        //   daily-cloudcode-pa  weekly 0.99235, five-hour 0.97828
        //
        // and Antigravity's page was showing 99% and 98%. The prod host answers this RPC with a
        // uniformly untouched account; daily answers with what the account has actually spent.
        // Antigravity's own language server logs every call it makes, and it is calling daily.
        #expect(
            GoogleAIUsageProvider.Environment.live.codeAssistEndpoint.absoluteString
                == "https://daily-cloudcode-pa.googleapis.com"
        )
    }

    @Test
    func theLocalLanguageServerCarriesTheArgonPool() async throws {
        // Antigravity 界面上那份额度是本机语言服务器给的，它有三组；Google 的直连接口只回两组，
        // 无论换 host、project、UA 还是版本号都拿不到第三组。所以优先问本机这个。
        let harness = try await makeHarness(
            localSummary: Data(#"""
            {"response":{"groups":[
              {"displayName":"Gemini Models","buckets":[
                {"bucketId":"gemini-weekly","window":"weekly","remainingFraction":0.99,
                 "resetTime":"2026-10-23T07:01:50Z"}]},
              {"displayName":"Gemini 4 Argon","buckets":[
                {"bucketId":"gemini-argon-wtu-weekly","window":"weekly","remainingFraction":0.03,
                 "resetTime":"2026-10-23T06:38:56Z"}]}]}}
            """#.utf8)
        )

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .ready)
        #expect(snapshot.usages.map(\.label) == ["Gemini Week", "Gemini 4 Argon Week"])
        // 直连那份是拿不到的备份值，用了本地这份就不该再出现它。
        let calls = await harness.transport.calls
        #expect(!calls.contains { $0.url.contains("retrieveUserQuotaSummary") })
    }

    @Test
    func aLocalSessionStillWorksAfterSignOutRemovesTheLegacyTokenFile() async throws {
        let harness = try await makeHarness(
            localSummary: Data(quotaSummary.utf8),
            localStatus: localUserStatus
        )
        try FileManager.default.removeItem(at: harness.credentialURL)

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .ready)
        #expect(snapshot.planName == "Google AI Pro")
        #expect(snapshot.usages.map(\.used) == [60, 0, 0, 0])
        let table = try #require(snapshot.detail?.tables.first)
        #expect(table.rows.map(\.name) == ["Gemini 4 Argon (High)", "Claude Opus 5.5 (High)"])
        #expect(table.rows.map { $0.cells.first } == ["100%", "80%"])
        #expect(await harness.transport.calls.isEmpty, "the current local session needs no legacy OAuth token")
    }

    @Test
    func aRejectedLegacyTokenCannotBlockTheCurrentLocalSession() async throws {
        let harness = try await makeHarness(
            localSummary: Data(quotaSummary.utf8),
            localStatus: localUserStatus
        )
        await harness.transport.respond(
            to: "\(codeAssistEndpoint)/v1internal:loadCodeAssist",
            status: 401,
            with: #"{"error":{"status":"UNAUTHENTICATED"}}"#
        )

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .ready)
        #expect(snapshot.planName == "Google AI Pro")
        #expect(await harness.transport.calls.isEmpty)
    }

    @Test(arguments: [nil, Data("not json".utf8), Data(#"{"userStatus":{}}"#.utf8)])
    func localQuotaDoesNotDependOnOptionalUserStatus(localStatus: Data?) async throws {
        let harness = try await makeHarness(localSummary: Data(quotaSummary.utf8), localStatus: localStatus)
        try FileManager.default.removeItem(at: harness.credentialURL)

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .ready)
        #expect(snapshot.usages.count == 4)
        #expect(snapshot.planName == nil)
        #expect(snapshot.detail?.tables.isEmpty == true)
        #expect(await harness.transport.calls.isEmpty)
    }

    @Test
    func anInvalidLocalSummaryFallsBackToTheLegacyCloudSession() async throws {
        let harness = try await makeHarness(localSummary: Data(#"{"response":{"hello":"world"}}"#.utf8))

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .ready)
        #expect(snapshot.planName == "Google AI Pro")
        #expect(snapshot.usages.count == 4)
        #expect(await harness.transport.calls.contains { $0.url.contains("retrieveUserQuotaSummary") })
    }

    @Test
    func aLocalServerThatWillNotAnswerFallsBackToTheDirectCall() async throws {
        // 进程没跑、参数变了、端口猜错 —— 都只会让 Argon 少一根条子，别的数字照常。
        let harness = try await makeHarness(localSummary: nil)

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .ready)
        #expect(snapshot.usages.map(\.label) == ["Gemini Week", "Gemini 5h", "Claude & GPT Week", "Claude & GPT 5h"])
    }

    @Test
    func aSummaryBecomesFourLabelledQuotaWindows() async throws {
        let harness = try await makeHarness()

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.planName == "Google AI Pro")
        #expect(
            snapshot.usages.map(\.label) == [
                "Gemini Week", "Gemini 5h", "Claude & GPT Week", "Claude & GPT 5h"
            ]
        )
        #expect(snapshot.usages.map(\.used) == [60, 0, 0, 0])
    }

    @Test
    func theDetailCarriesTheQuotaRowsAndThePerModelTable() async throws {
        let harness = try await makeHarness()

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)
        let detail = try #require(snapshot.detail)

        // The headline is the same four windows the menu bar draws bars for, so it comes back in
        // the display order rather than the order the summary happened to list them in.
        #expect(detail.headline.map(\.label) == ["Gemini 5h", "Gemini Week", "Claude & GPT 5h", "Claude & GPT Week"])
        #expect(
            Set(detail.headline.map(\.label)) == Set(snapshot.usages.map(\.label)),
            "headline 就是那四条额度，不该另解析一遍"
        )
        let table = try #require(detail.tables.first)
        #expect(table.title == "By model")
        #expect(table.rows.map(\.name) == ["Claude Opus 5.5 (High)", "Gemini 3.6 Flash (High)"])
        #expect(table.rows.first?.cells.first == "80%")
    }

    @Test
    func aModelTableDeduplicatesAliasedDisplayNames() throws {
        let aliasedModels = Data(#"""
        {"models":{
          "gemini-2.5-flash":{"displayName":"Gemini 3.5 Flash Lite","quotaInfo":{"remainingFraction":0.96,"resetTime":"2026-12-01T11:12:10Z"}},
          "gemini-2.5-flash-lite":{"displayName":"Gemini 3.5 Flash Lite","quotaInfo":{"remainingFraction":0.96,"resetTime":"2026-12-01T11:12:10Z"}},
          "gemini-3.5-flash-lite":{"displayName":"Gemini 3.5 Flash Lite","quotaInfo":{"remainingFraction":0.96,"resetTime":"2026-12-01T11:12:10Z"}},
          "claude-opus-5-5-high":{"displayName":"Claude Opus 5.5 (High)","quotaInfo":{"remainingFraction":1,"resetTime":"2026-12-01T12:08:05Z"}}
        }}
        """#.utf8)

        let detail = try #require(
            GoogleAIUsageDetail.make(summary: Data(quotaSummary.utf8), models: aliasedModels, usages: stubSnapshotUsages())
        )
        let table = try #require(detail.tables.first)

        #expect(table.rows.map(\.name) == ["Gemini 3.5 Flash Lite", "Claude Opus 5.5 (High)"])
        #expect(Set(table.rows.map(\.name)).count == table.rows.count)
    }

    @Test
    func aCloudSummaryMissingGeminiIsSupplementedFromAvailableModels() async throws {
        let harness = try await makeHarness()
        await harness.transport.respond(
            to: "\(codeAssistEndpoint)/v1internal:retrieveUserQuotaSummary",
            with: #"""
            {"groups":[
              {"displayName":"Claude and GPT models","buckets":[
                {"window":"weekly","resetTime":"2026-10-23T07:03:07Z","remainingFraction":0.72},
                {"window":"5h","resetTime":"2026-10-16T12:03:07Z","remainingFraction":1}
              ]}
            ]}
            """#
        )

        let snapshot = await harness.provider.fetchUsage(config: config, secrets: .empty)

        #expect(snapshot.state == .ready)
        #expect(snapshot.usages.map(\.label) == ["Gemini 5h", "Claude & GPT Week", "Claude & GPT 5h"])
        #expect(snapshot.usages.map(\.used) == [40, 28, 0])
        let detail = try #require(snapshot.detail)
        #expect(detail.headline.map(\.label) == ["Gemini 5h", "Claude & GPT 5h", "Claude & GPT Week"])
        #expect(detail.groups.map(\.title) == ["Gemini", "Claude & GPT"])
    }

    @Test
    func theHeadlineLabelsAreUniqueForThePopoversForEach() throws {
        // `DetailStat.id` is the label, so a repeated one breaks the popover's ForEach.
        let usage = stubSnapshotUsages()
        let detail = try #require(
            GoogleAIUsageDetail.make(summary: Data(quotaSummary.utf8), models: Data(availableModels.utf8), usages: usage)
        )

        #expect(Set(detail.headline.map(\.label)).count == detail.headline.count)
        for table in detail.tables {
            #expect(Set(table.rows.map(\.name)).count == table.rows.count)
        }
    }

    private func stubSnapshotUsages() -> [TokenUsage] {
        [
            TokenUsage(window: .week, label: "Gemini Week", used: 60, limit: 100, unit: "%"),
            TokenUsage(window: .fiveHours, label: "Gemini 5h", used: 0, limit: 100, unit: "%")
        ]
    }
}
