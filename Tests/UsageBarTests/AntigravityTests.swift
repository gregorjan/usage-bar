import Foundation
import Testing
@testable import UsageBar

private struct TestAntigravityToken: Codable, Sendable {
    var accessToken = "old"
    var refreshToken: String? = "refresh-old"
    var expiresAt: Date? = .distantPast
    var label = "user@example.com"
    var projectID: String? = "proj-1"
    var clientID = "12345-test.apps.googleusercontent.com"
    var clientSecret = "test-secret"
}

private actor AntigravityServer {
    enum Mode: Sendable {
        case summary
        case unauthorized
        case invalidGrant
        case availableModelsFallback
        case retrieveQuotaFallback
        case unsupportedConsumerClient
        case loadProjectObject
    }

    let mode: Mode
    private(set) var renewals = 0
    private(set) var loadCodeAssistCalls = 0
    private(set) var summaryCalls = 0

    init(_ mode: Mode = .summary) { self.mode = mode }

    func send(_ request: URLRequest) async throws -> Data {
        let url = request.url?.absoluteString ?? ""
        if url.contains("oauth2.googleapis.com/token") {
            renewals += 1
            try await Task.sleep(for: .milliseconds(50))
            if mode == .invalidGrant {
                throw ProviderError.http(400, #"{"error":"invalid_grant"}"#)
            }
            return Data(#"{"access_token":"new","expires_in":3600}"#.utf8)
        }
        if url.contains("retrieveUserQuotaSummary") {
            summaryCalls += 1
        }
        if mode == .unauthorized, request.value(forHTTPHeaderField: "Authorization") == "Bearer old" {
            throw ProviderError.http(401, "expired")
        }
        if url.contains("loadCodeAssist") {
            loadCodeAssistCalls += 1
            if mode == .unsupportedConsumerClient {
                return Data(#"{"ineligibleTiers":[{"reasonCode":"GOOGLE_TOS_NOT_SUPPORTED_BY_CLIENT"}]}"#.utf8)
            }
            if mode == .loadProjectObject {
                return Data(#"{"cloudaicompanionProject":{"id":"proj-obj"}}"#.utf8)
            }
            return Data(#"{"cloudaicompanionProject":"proj-1"}"#.utf8)
        }
        if url.contains("retrieveUserQuotaSummary") {
            if mode == .availableModelsFallback || mode == .retrieveQuotaFallback {
                throw ProviderError.http(404, "not found")
            }
            return Data(#"""
            {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.9, "reset_time": "2026-12-16T15:00:00Z"},
                    {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.75, "reset_time": "2026-12-09T20:00:00Z"}
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 1.0},
                    {"id": "3p-5h", "window": "5h", "reset_time": "2026-12-09T20:00:00Z"}
                  ]
                }
              ]
            }
            """#.utf8)
        }
        if url.contains("fetchAvailableModels") {
            if mode == .retrieveQuotaFallback { throw ProviderError.http(403, "forbidden") }
            return Data(#"""
            {
              "models": {
                "gemini-4-pro": {"displayName": "Gemini 4", "quotaInfo": {"remainingFraction": 0.6, "resetTime": "2026-12-09T20:00:00Z"}},
                "claude-sonnet": {"displayName": "Claude Sonnet", "quotaInfo": {"resetTime": "2026-12-09T21:00:00Z"}}
              }
            }
            """#.utf8)
        }
        if url.contains("retrieveUserQuota") {
            return Data(#"""
            {
              "buckets": [
                {"modelId": "gemini-4-pro", "remainingFraction": 0.4, "resetTime": "2026-12-09T20:00:00Z"}
              ]
            }
            """#.utf8)
        }
        throw ProviderError.http(404, url)
    }
}

private func antigravityStore(token: TestAntigravityToken = TestAntigravityToken()) async throws -> TokenStore {
    let store = TokenStore(loadVault: { [:] }, writeVault: { _ in })
    try await store.save(token, key: "antigravity.\(token.label)")
    return store
}

struct AntigravityTests {
    @Test func parsesQuotaSummaryInOrderHandlesProto3ZeroAndSkipsDisabled() throws {
        let json = Data(#"""
        {
          "groups": [
            {
              "name": "Gemini Models",
              "buckets": [
                {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.9, "reset_time": "2026-12-16T15:00:00Z"},
                {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.75, "reset_time": "2026-12-09T20:00:00Z"},
                {"id": "gemini-disabled", "window": "5h", "remaining_fraction": 0.1, "disabled": true}
              ]
            },
            {
              "name": "Claude and GPT models",
              "buckets": [
                {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 1.0},
                {"id": "3p-5h", "window": "5h", "reset_time": "2026-12-09T20:00:00Z"}
              ]
            }
          ]
        }
        """#.utf8)
        let body = try Net.decodeJSON(json)
        let windows = AntigravityProvider.windowsFromQuotaSummary(body)
        #expect(windows.map(\.label) == ["5h", "W", "3P 5h", "3P W"])
        #expect(windows[0].percentUsed == 25)
        #expect(windows[1].percentUsed?.rounded() == 10)
        #expect(windows[2].percentUsed == 100)
        #expect(windows[3].percentUsed == 0)
    }

    @Test func fallsBackToAvailableModelsAndRetrieveUserQuotaOn403() async throws {
        let store1 = try await antigravityStore(token: TestAntigravityToken(expiresAt: .distantFuture))
        let server1 = AntigravityServer(.availableModelsFallback)
        let provider1 = AntigravityProvider(store: store1, send: { try await server1.send($0) })
        let windows1 = try #require(await provider1.fetch().first).windows
        #expect(windows1.map(\.label) == ["Gemini", "3P"])
        #expect(windows1[0].percentUsed?.rounded() == 40)
        #expect(windows1[1].percentUsed == 100)

        let store2 = try await antigravityStore(token: TestAntigravityToken(expiresAt: .distantFuture))
        let server2 = AntigravityServer(.retrieveQuotaFallback)
        let provider2 = AntigravityProvider(store: store2, send: { try await server2.send($0) })
        let windows2 = try #require(await provider2.fetch().first).windows
        #expect(windows2.map(\.label) == ["Gemini"])
        #expect(windows2[0].percentUsed?.rounded() == 60)
    }

    @Test func loadCodeAssistCachesProjectIDAndRejectsUnsupportedConsumerClient() async throws {
        let store = try await antigravityStore(token: TestAntigravityToken(expiresAt: .distantFuture, projectID: nil))
        let server = AntigravityServer(.loadProjectObject)
        let provider = AntigravityProvider(store: store, send: { try await server.send($0) })
        #expect(await provider.fetch().first?.error == nil)
        #expect(await provider.fetch().first?.error == nil)
        #expect(await server.loadCodeAssistCalls == 1)
        #expect(await store.load(TestAntigravityToken.self, key: "antigravity.user@example.com")?.projectID == "proj-obj")

        let badStore = try await antigravityStore(token: TestAntigravityToken(expiresAt: .distantFuture, projectID: nil))
        let badServer = AntigravityServer(.unsupportedConsumerClient)
        let badProvider = AntigravityProvider(store: badStore, send: { try await badServer.send($0) })
        let snapshot = try #require(await badProvider.fetch().first)
        #expect(snapshot.windows.isEmpty)
        #expect(snapshot.error?.contains("consumer tier") == true)
    }

    @Test func concurrentExpiredRequestsShareOneRenewalAndRetry401() async throws {
        let store = try await antigravityStore()
        let server = AntigravityServer(.summary)
        let provider = AntigravityProvider(store: store, send: { try await server.send($0) })
        await withTaskGroup(of: [AccountSnapshot].self) { group in
            for _ in 0..<20 { group.addTask { await provider.fetch() } }
            for await result in group {
                #expect(result.first?.error == nil)
                #expect(result.first?.windows.first?.percentUsed == 25)
            }
        }
        #expect(await server.renewals == 1)
        #expect(await store.load(TestAntigravityToken.self, key: "antigravity.user@example.com")?.accessToken == "new")

        let store401 = try await antigravityStore(token: TestAntigravityToken(expiresAt: .distantFuture))
        let server401 = AntigravityServer(.unauthorized)
        let provider401 = AntigravityProvider(store: store401, send: { try await server401.send($0) })
        #expect(await provider401.fetch().first?.error == nil)
        #expect(await server401.renewals == 1)
        #expect(await server401.summaryCalls == 2)
    }

    @Test func invalidGrantAndSignOutDuringRenewalBehaveSafely() async throws {
        let store = try await antigravityStore()
        let badServer = AntigravityServer(.invalidGrant)
        let badProvider = AntigravityProvider(store: store, send: { try await badServer.send($0) })
        let failed = try #require(await badProvider.fetch().first)
        #expect(failed.error?.contains("refresh token") == true)
        #expect(await badProvider.accountIDs == ["user@example.com"])

        let store2 = try await antigravityStore()
        let server2 = AntigravityServer(.summary)
        let provider2 = AntigravityProvider(store: store2, send: { try await server2.send($0) })
        let fetching = Task { await provider2.fetch() }
        while await server2.renewals == 0 { await Task.yield() }
        await provider2.signOut(accountID: "user@example.com")
        _ = await fetching.value
        #expect(await provider2.accountIDs.isEmpty)
        #expect(await store2.load(TestAntigravityToken.self, key: "antigravity.user@example.com") == nil)
    }

    @Test func reconnectPreservesRefreshTokenAndRejectsMismatch() async throws {
        let store = TokenStore(loadVault: { [:] }, writeVault: { _ in })
        let provider = AntigravityProvider(store: store, send: { _ in throw CancellationError() })
        let client = AntigravityOAuthClient(clientID: "cid", clientSecret: "csec")
        try await provider.storeAuthorization(
            ["access_token": "old", "refresh_token": "keep-refresh", "expires_in": 3600.0],
            email: "user@example.com", client: client, replacing: nil
        )
        try await provider.storeAuthorization(
            ["access_token": "new", "expires_in": 3600.0],
            email: "USER@example.com", client: client, replacing: "user@example.com"
        )
        let saved = try #require(await store.load(TestAntigravityToken.self, key: "antigravity.user@example.com"))
        #expect(saved.accessToken == "new")
        #expect(saved.refreshToken == "keep-refresh")
        await #expect(throws: ProviderError.self) {
            try await provider.storeAuthorization(
                ["access_token": "other", "expires_in": 3600.0],
                email: "other@example.com", client: client, replacing: "user@example.com"
            )
        }
    }

    @Test func oauthClientDiscoveryFromEnvironmentAndTextArtifact() {
        let fakeSecret = ["GOCSPX", "ABCDEFGHIJKLMNOPQRSTUVWXYZ12"].joined(separator: "-")
        let fakeID = "987654321-abcdefghijk.apps.googleusercontent.com"
        let fromEnv = AntigravityOAuthClient.discover(
            environment: [
                "ANTIGRAVITY_OAUTH_CLIENT_ID": fakeID,
                "ANTIGRAVITY_OAUTH_CLIENT_SECRET": fakeSecret,
            ],
            applicationRoots: [],
            cliPaths: []
        )
        #expect(fromEnv == AntigravityOAuthClient(clientID: fakeID, clientSecret: fakeSecret))

        let js = #"// vs/platform/cloudCode/common/oauthClient.js const id="\#(fakeID)", s="\#(fakeSecret)";"#
        #expect(AntigravityOAuthClient.parse(artifact: Data(js.utf8)) == AntigravityOAuthClient(clientID: fakeID, clientSecret: fakeSecret))
    }
}
