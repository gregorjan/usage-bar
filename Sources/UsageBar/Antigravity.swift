import AppKit
import Foundation

struct AntigravityOAuthClient: Codable, Sendable, Equatable {
    let clientID: String
    let clientSecret: String

    static let consumerClientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"

    static func discover(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        applicationRoots: [URL]? = nil,
        cliPaths: [URL]? = nil
    ) -> AntigravityOAuthClient? {
        if let id = environment["ANTIGRAVITY_OAUTH_CLIENT_ID"]?.trimmedNonEmpty,
           let secret = environment["ANTIGRAVITY_OAUTH_CLIENT_SECRET"]?.trimmedNonEmpty {
            return AntigravityOAuthClient(clientID: id, clientSecret: secret)
        }
        let fm = FileManager.default
        for url in candidateArtifacts(applicationRoots: applicationRoots, cliPaths: cliPaths, fileManager: fm)
            where fm.fileExists(atPath: url.path) {
            if let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
               let client = parse(artifact: data) {
                return client
            }
        }
        return nil
    }

    static func parse(artifact: Data) -> AntigravityOAuthClient? {
        let data = artifact.startIndex == 0 ? artifact : Data(artifact)
        if let text = String(data: data, encoding: .utf8) {
            let marker = "vs/platform/cloudCode/common/oauthClient.js"
            let start = text.range(of: marker)?.lowerBound ?? text.startIndex
            let end = text.index(start, offsetBy: 4000, limitedBy: text.endIndex) ?? text.endIndex
            if let client = unambiguousClient(in: Data(text[start..<end].utf8)) { return client }
            if start != text.startIndex, let client = unambiguousClient(in: data) { return client }
            return nil
        }
        return machOClient(in: data) ?? unambiguousClient(in: data)
    }

    private static func candidateArtifacts(
        applicationRoots: [URL]?,
        cliPaths: [URL]?,
        fileManager: FileManager
    ) -> [URL] {
        let home = fileManager.homeDirectoryForCurrentUser
        let roots = applicationRoots ?? [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            home.appendingPathComponent("Applications", isDirectory: true),
        ]
        let relativePaths = [
            "Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm",
            "Contents/Resources/app/extensions/antigravity/bin/language_server_macos_x64",
            "Contents/Resources/app/extensions/antigravity/bin/language_server_macos",
            "Contents/Resources/app/out/main.js",
            "Contents/Resources/bin/language_server",
            "Contents/Resources/bin/language_server_macos",
            "Contents/MacOS/Gemini",
        ]
        let bundleIDs: Set<String> = [
            "com.google.antigravity",
            "com.google.antigravity-ide",
            "com.google.GeminiMacOS",
        ]
        var bundles: [URL] = []
        for root in roots {
            bundles.append(root.appendingPathComponent("Antigravity.app", isDirectory: true))
            let gemini = root.appendingPathComponent("Gemini.app", isDirectory: true)
            if let bid = Bundle(url: gemini)?.bundleIdentifier, bundleIDs.contains(bid) {
                bundles.append(gemini)
            }
            let apps = (try? fileManager.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )) ?? []
            for app in apps where app.pathExtension == "app" {
                if let bid = Bundle(url: app)?.bundleIdentifier, bundleIDs.contains(bid) {
                    bundles.append(app)
                }
            }
        }
        var urls: [URL] = []
        var seen = Set<String>()
        for bundle in bundles {
            let key = bundle.standardizedFileURL.path
            guard seen.insert(key).inserted else { continue }
            for rel in relativePaths { urls.append(bundle.appendingPathComponent(rel)) }
        }
        let defaultCLI = [
            URL(fileURLWithPath: "/opt/homebrew/bin/agy"),
            URL(fileURLWithPath: "/usr/local/bin/agy"),
            home.appendingPathComponent(".local/bin/agy"),
        ]
        for path in (cliPaths ?? defaultCLI) {
            let resolved = path.resolvingSymlinksInPath()
            if seen.insert(resolved.path).inserted { urls.append(resolved) }
        }
        return urls
    }

    private static func unambiguousClient(in data: Data) -> AntigravityOAuthClient? {
        func extract(marker: String, pattern: String, trailing: Int) -> String? {
            var search = data.startIndex..<data.endIndex
            var values = Set<String>()
            let needle = Data(marker.utf8)
            while let match = data.range(of: needle, in: search) {
                search = match.upperBound..<data.endIndex
                var start = match.lowerBound
                let end = match.upperBound + trailing
                guard end <= data.endIndex else { continue }
                if trailing == 0 {
                    let floor = max(data.startIndex, match.lowerBound - 256)
                    while start > floor, isIDByte(data[start - 1]) { start -= 1 }
                }
                guard let text = String(data: data[start..<end], encoding: .ascii),
                      let found = text.range(of: pattern, options: .regularExpression) else { continue }
                values.insert(String(text[found]))
                if values.count > 1 { return nil }
            }
            return values.first
        }
        guard let id = extract(marker: ".apps.googleusercontent.com",
                               pattern: #"[0-9]+-[A-Za-z0-9_-]+\.apps\.googleusercontent\.com$"#,
                               trailing: 0),
              let secret = extract(marker: "GOCSPX-",
                                   pattern: #"^GOCSPX-[A-Za-z0-9_-]{28}$"#,
                                   trailing: 28)
        else { return nil }
        return AntigravityOAuthClient(clientID: id, clientSecret: secret)
    }

    private static func isIDByte(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
    }

    // Decodes adjacent Go ClientID/ClientSecret struct writes in macOS Mach-O binaries.
    private static func machOClient(in data: Data) -> AntigravityOAuthClient? {
        func word(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
        }
        guard data.count >= 32, word(0) == 0xFEED_FACF,
              [0x0100_000C, 0x0100_0007].contains(word(4)),
              Int(word(20)) <= data.count - 32 else { return nil }
        var firstClient: AntigravityOAuthClient?
        let commandsEnd = 32 + Int(word(20))
        var command = 32
        for _ in 0..<min(word(16), 4096) {
            guard command <= commandsEnd - 8 else { return nil }
            let size = Int(word(command + 4))
            guard size >= 8, size <= commandsEnd - command else { return nil }
            defer { command += size }
            guard word(command) == 0x19, size >= 72,
                  data[command + 8..<command + 24].starts(with: Data("__TEXT\0".utf8)),
                  word(command + 24) & 4095 == 0,
                  word(command + 40) == 0, word(command + 44) == 0, word(command + 52) == 0,
                  Int(word(command + 48)) <= data.count else { continue }
            let textEnd = Int(word(command + 48))
            let sections = Int(word(command + 64))
            guard sections <= (size - 72) / 80 else { continue }
            for index in 0..<sections {
                let section = command + 72 + index * 80
                guard data[section..<section + 16].starts(with: Data("__text\0".utf8)),
                      word(section + 44) == 0 else { continue }
                let start = Int(word(section + 48))
                let length = Int(word(section + 40))
                guard start >= commandsEnd, start <= textEnd, length <= textEnd - start else { continue }
                let intel = word(4) == 0x0100_0007
                let marker = Data(intel ? [0x48, 0xC7, 0x40, 0x08] : [0x01, 0x08, 0x00, 0xA9])
                var range = start..<(start + length)
                while let match = data.range(of: marker, in: range) {
                    range = match.upperBound..<range.upperBound
                    let record = match.lowerBound - (intel ? 0 : 12)
                    guard record >= start, record <= start + length - (intel ? 37 : 32) else { continue }
                    func reference(_ offset: Int) -> (Int, Int)? {
                        if intel {
                            guard word(offset) & 0x00FF_FFFF == 0x000D_8D48 else { return nil }
                            return (offset + 7 + Int(Int32(bitPattern: word(offset + 3))), 0)
                        }
                        let page = word(offset)
                        let add = word(offset + 4)
                        let count = word(offset + 8)
                        guard offset % 4 == 0,
                              page & 0x9F00_001F == 0x9000_0001,
                              add & 0xFFC0_03FF == 0x9100_0021,
                              count & 0xFFE0_001F == 0xD280_0002 else { return nil }
                        let immediate = ((page >> 5) & 0x7FFFF) << 2 | ((page >> 29) & 3)
                        let pages = Int(Int32(bitPattern: immediate << 11) >> 11)
                        return ((offset & ~4095) + pages * 4096 + Int((add >> 10) & 4095), Int((count >> 5) & 0xFFFF))
                    }
                    let idRef: (Int, Int)
                    let secretRef: (Int, Int)
                    if intel {
                        guard let i = reference(record + 8), let s = reference(record + 26),
                              data[record + 15..<record + 22] == Data([0x48, 0x89, 0x08, 0x48, 0xC7, 0x40, 0x18]),
                              word(record + 33) == 0x1048_8948 else { continue }
                        idRef = (i.0, Int(word(record + 4)))
                        secretRef = (s.0, Int(word(record + 22)))
                    } else {
                        guard let i = reference(record), let s = reference(record + 16),
                              word(record + 28) == 0xA901_0801 else { continue }
                        idRef = i
                        secretRef = s
                    }
                    guard (30...256).contains(idRef.1), secretRef.1 == 35,
                          idRef.0 >= commandsEnd, idRef.0 <= textEnd - idRef.1,
                          secretRef.0 >= commandsEnd, secretRef.0 <= textEnd - secretRef.1,
                          let id = String(data: data[idRef.0..<idRef.0 + idRef.1], encoding: .ascii),
                          let secret = String(data: data[secretRef.0..<secretRef.0 + secretRef.1], encoding: .ascii),
                          id.range(of: #"^[0-9]+-[A-Za-z0-9_-]+\.apps\.googleusercontent\.com$"#,
                                   options: .regularExpression) != nil,
                          secret.range(of: #"^GOCSPX-[A-Za-z0-9_-]{28}$"#,
                                       options: .regularExpression) != nil else { continue }
                    let client = AntigravityOAuthClient(clientID: id, clientSecret: secret)
                    if id == consumerClientID { return client }
                    if firstClient == nil { firstClient = client }
                }
            }
        }
        return firstClient
    }
}

private struct AntigravityToken: Codable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    var label: String
    var projectID: String?
    var clientID: String
    var clientSecret: String
}

actor AntigravityProvider: UsageProvider {
    nonisolated let id = "antigravity"
    nonisolated let displayName = "Antigravity"
    nonisolated let glyph = "antigravity"

    private let port: UInt16 = 51121
    private let callbackPath = "/oauth-callback"
    private let keyPrefix = "antigravity."
    private let clientKey = "oauth.antigravity"
    private let scopes = "https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/userinfo.email"
    private let loopback = Loopback()
    private let tokenRequests = SingleFlight<String, AntigravityToken>()
    private let store: TokenStore
    private let send: @Sendable (URLRequest) async throws -> Data
    private let resolveClient: @Sendable () -> AntigravityOAuthClient?
    private let promptClient: @Sendable () async throws -> AntigravityOAuthClient
    private var credentialGeneration: [String: UInt64] = [:]

    private static let cloudCodeBase = "https://cloudcode-pa.googleapis.com"
    private static let quotaSummaryURL = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!
    private static let loadCodeAssistURL = URL(string: "\(cloudCodeBase)/v1internal:loadCodeAssist")!
    private static let onboardUserURL = URL(string: "\(cloudCodeBase)/v1internal:onboardUser")!
    private static let availableModelsURL = URL(string: "\(cloudCodeBase)/v1internal:fetchAvailableModels")!
    private static let retrieveQuotaURL = URL(string: "\(cloudCodeBase)/v1internal:retrieveUserQuota")!
    private static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    private static let userInfoURL = URL(string: "https://www.googleapis.com/oauth2/v2/userinfo")!
    private static let clientMetadata: [String: String] = [
        "ideType": "ANTIGRAVITY",
        "platform": "PLATFORM_UNSPECIFIED",
        "pluginType": "GEMINI",
    ]
    private static let userAgent: String = {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        return "antigravity/hub/2.38.0 darwin/\(arch)"
    }()

    private var redirect: String { "http://localhost:\(port)\(callbackPath)" }

    init(
        store: TokenStore = .shared,
        send: @escaping @Sendable (URLRequest) async throws -> Data = Net.data,
        resolveClient: @escaping @Sendable () -> AntigravityOAuthClient? = { AntigravityOAuthClient.discover() },
        promptClient: @escaping @Sendable () async throws -> AntigravityOAuthClient = { try await AntigravityProvider.askForOAuthClient() }
    ) {
        self.store = store
        self.send = send
        self.resolveClient = resolveClient
        self.promptClient = promptClient
    }

    private func json(_ request: URLRequest) async throws -> [String: Any] {
        try Net.decodeJSON(await send(request))
    }

    var accountIDs: [String] {
        get async {
            await store.keys(prefix: keyPrefix).map { String($0.dropFirst(keyPrefix.count)) }
        }
    }

    func signOut(accountID: String) async {
        credentialGeneration[accountID, default: 0] &+= 1
        await store.delete(key: keyPrefix + accountID)
    }

    func signIn(replacing existingAccountID: String?, showing _: @Sendable @escaping (String, URL) -> Void) async throws {
        let client: AntigravityOAuthClient
        if let discovered = resolveClient() {
            client = discovered
        } else if let saved = await store.load(AntigravityOAuthClient.self, key: clientKey) {
            client = saved
        } else {
            client = try await promptClient()
        }
        let pkce = PKCE()
        let state = UUID().uuidString
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        components.queryItems = [
            .init(name: "response_type", value: "code"),
            .init(name: "client_id", value: client.clientID),
            .init(name: "redirect_uri", value: redirect),
            .init(name: "scope", value: scopes),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "select_account consent"),
            .init(name: "code_challenge", value: pkce.challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
        ]
        if let existingAccountID {
            components.queryItems?.append(.init(name: "login_hint", value: existingAccountID))
        }

        async let callback = loopback.waitForCode(port: port, path: callbackPath, state: state)
        await PasteFlow.open(components.url!)
        let params = try await callback
        if params["error"] == "access_denied" { throw CancellationError() }
        guard let code = params["code"], !code.isEmpty else {
            throw ProviderError.malformed(params["error_description"] ?? params["error"] ?? "no code in callback")
        }

        let body = try await json(Net.form(
            Self.tokenURL,
            [
                "grant_type": "authorization_code",
                "code": code,
                "redirect_uri": redirect,
                "client_id": client.clientID,
                "client_secret": client.clientSecret,
                "code_verifier": pkce.verifier,
            ]
        ))
        guard let access = body["access_token"] as? String, !access.isEmpty else {
            throw ProviderError.malformed("no access_token")
        }
        let email: String?
        if let fromToken = Self.email(fromIDToken: body["id_token"] as? String) {
            email = fromToken
        } else {
            email = try? await fetchUserEmail(accessToken: access)
        }
        try await storeAuthorization(body, email: email, client: client, replacing: existingAccountID)
        try? await store.save(client, key: clientKey)
    }

    func storeAuthorization(
        _ body: [String: Any],
        email: String?,
        client: AntigravityOAuthClient,
        replacing accountID: String?
    ) async throws {
        guard let access = body["access_token"] as? String, !access.isEmpty else {
            throw ProviderError.malformed("no access_token")
        }
        let authenticated = Self.email(fromIDToken: body["id_token"] as? String)
            ?? email?.trimmedNonEmpty
            ?? "antigravity"
        let label = try AccountIdentity.storageID(authenticated: authenticated, replacing: accountID)
        let existing = await store.load(AntigravityToken.self, key: keyPrefix + label)
        let refresh = (body["refresh_token"] as? String)?.trimmedNonEmpty ?? existing?.refreshToken
        let expires = (body["expires_in"] as? Double).map { Date().addingTimeInterval($0) }
        credentialGeneration[label, default: 0] &+= 1
        try await store.save(
            AntigravityToken(
                accessToken: access,
                refreshToken: refresh,
                expiresAt: expires,
                label: label,
                projectID: existing?.clientID == client.clientID ? existing?.projectID : nil,
                clientID: client.clientID,
                clientSecret: client.clientSecret
            ),
            key: keyPrefix + label
        )
    }

    func fetch() async -> [AccountSnapshot] {
        let ids = await accountIDs
        guard !ids.isEmpty else {
            return [AccountSnapshot(providerID: id, glyph: glyph, accountID: "-", accountLabel: displayName,
                                    windows: [], error: ProviderError.notAuthenticated.localizedDescription,
                                    fetchedAt: Date())]
        }
        var out: [AccountSnapshot] = []
        for accountID in ids { out.append(await snapshot(accountID: accountID)) }
        return out
    }

    private func snapshot(accountID: String) async -> AccountSnapshot {
        do {
            let token = try await validToken(accountID: accountID)
            let windows: [UsageWindow]
            do {
                windows = try await fetchWindows(accountID: accountID, token: token)
            } catch ProviderError.http(401, _) {
                let renewed = try await validToken(accountID: accountID, rejectedToken: token.accessToken)
                windows = try await fetchWindows(accountID: accountID, token: renewed)
            }
            return AccountSnapshot(providerID: id, glyph: glyph, accountID: accountID, accountLabel: accountID,
                                   windows: windows, error: windows.isEmpty ? "No usage in response" : nil,
                                   fetchedAt: Date())
        } catch {
            return AccountSnapshot(providerID: id, glyph: glyph, accountID: accountID, accountLabel: accountID,
                                   windows: [], error: error.localizedDescription, fetchedAt: Date())
        }
    }

    private func fetchWindows(accountID: String, token: AntigravityToken) async throws -> [UsageWindow] {
        let generation = credentialGeneration[accountID, default: 0]
        let headers = ["User-Agent": Self.userAgent]
        var projectID = token.projectID?.trimmedNonEmpty
        if projectID == nil {
            let codeAssist = try await json(Net.postJSON(
                Self.loadCodeAssistURL, ["metadata": Self.clientMetadata], bearer: token.accessToken, headers: headers
            ))
            projectID = Self.extractProjectID(codeAssist["cloudaicompanionProject"])
            if projectID == nil, Self.rejectsClientForConsumerTier(codeAssist) {
                // Quota endpoints otherwise return placeholder 100% buckets for unonboarded consumer tokens.
                throw ProviderError.message("Antigravity OAuth client rejected for consumer tier. Reconnect Antigravity.")
            }
            if projectID == nil, let tierID = Self.pickOnboardTier(codeAssist) {
                if let onboard = try? await json(Net.postJSON(
                    Self.onboardUserURL, ["tierId": tierID, "metadata": Self.clientMetadata],
                    bearer: token.accessToken, headers: headers
                )), let response = onboard["response"] as? [String: Any] {
                    projectID = Self.extractProjectID(response["cloudaicompanionProject"])
                }
            }
            if let resolved = projectID,
               credentialGeneration[accountID, default: 0] == generation,
               var latest = await store.load(AntigravityToken.self, key: keyPrefix + accountID) {
                latest.projectID = resolved
                try? await store.save(latest, key: keyPrefix + accountID)
            }
        }

        let payload: [String: Any] = projectID.map { ["project": $0] } ?? [:]
        do {
            let summary = try await json(Net.postJSON(
                Self.quotaSummaryURL, payload, bearer: token.accessToken, headers: headers
            ))
            let windows = Self.windowsFromQuotaSummary(summary)
            if !windows.isEmpty { return windows }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ProviderError {
            if case .http(401, _) = error { throw error }
        } catch {}

        do {
            let models = try await json(Net.postJSON(
                Self.availableModelsURL, payload, bearer: token.accessToken, headers: headers
            ))
            let windows = Self.windowsFromAvailableModels(models)
            if !windows.isEmpty { return windows }
        } catch ProviderError.http(403, _) {
            let quotas = try await json(Net.postJSON(
                Self.retrieveQuotaURL, payload, bearer: token.accessToken, headers: headers
            ))
            return Self.windowsFromQuotaBuckets(quotas)
        }
        return []
    }

    static func windowsFromQuotaSummary(_ body: [String: Any]) -> [UsageWindow] {
        let groups = (body["groups"] as? [[String: Any]])
            ?? ((body["response"] as? [String: Any])?["groups"] as? [[String: Any]])
            ?? ((body["summary"] as? [String: Any])?["groups"] as? [[String: Any]])
            ?? []
        var result: [UsageWindow] = []
        for group in groups {
            let groupName = (group["displayName"] as? String ?? group["name"] as? String)?.trimmedNonEmpty ?? ""
            guard let buckets = group["buckets"] as? [[String: Any]] else { continue }
            var entries: [(order: Int, window: UsageWindow)] = []
            for (index, bucket) in buckets.enumerated() {
                if bucket["disabled"] as? Bool == true { continue }
                let bucketID = (bucket["bucketId"] as? String ?? bucket["id"] as? String)?.trimmedNonEmpty?.lowercased() ?? ""
                let windowKind = (bucket["window"] as? String)?.trimmedNonEmpty?.lowercased() ?? ""
                let reset = ((bucket["resetTime"] as? String) ?? (bucket["reset_time"] as? String)).flatMap(Dates.internetDate)
                let rawFraction = (bucket["remainingFraction"] as? Double)
                    ?? (bucket["remaining_fraction"] as? Double)
                    ?? nestedRemaining(bucket["remaining"])
                // Proto3 omits 0.0 remainingFraction while keeping resetTime when a bucket is exhausted.
                guard let fraction = rawFraction ?? (reset != nil ? 0.0 : nil) else { continue }
                let used = max(0, min(100, (1 - fraction) * 100))
                let is5h = windowKind == "5h" || bucketID.contains("5h")
                let isWeekly = windowKind == "weekly" || bucketID.contains("weekly")
                let shortWindow = is5h ? "5h" : (isWeekly ? "W" : ((bucket["displayName"] as? String ?? bucket["name"] as? String)?.trimmedNonEmpty ?? bucketID))
                let lowerGroup = groupName.lowercased()
                let isGemini = bucketID.hasPrefix("gemini") || lowerGroup.contains("gemini")
                let is3P = bucketID.hasPrefix("3p") || lowerGroup.contains("claude") || lowerGroup.contains("gpt")
                let label = isGemini ? shortWindow : (is3P ? "3P \(shortWindow)" : (groupName.isEmpty ? shortWindow : "\(groupName) \(shortWindow)"))
                let order = is5h ? 0 : (isWeekly ? 1 : 2 + index)
                entries.append((order, UsageWindow(label: label, percentUsed: used, resetsAt: reset)))
            }
            entries.sort { $0.order < $1.order }
            result.append(contentsOf: entries.map(\.window))
        }
        return result
    }

    static func windowsFromAvailableModels(_ body: [String: Any]) -> [UsageWindow] {
        guard let models = body["models"] as? [String: Any] else { return [] }
        let items: [(id: String, name: String, remaining: Double, reset: Date?)] = models.compactMap { modelID, value in
            guard let model = value as? [String: Any],
                  let quota = model["quotaInfo"] as? [String: Any] else { return nil }
            let reset = (quota["resetTime"] as? String).flatMap(Dates.internetDate)
            guard let fraction = (quota["remainingFraction"] as? Double) ?? (reset != nil ? 0.0 : nil) else { return nil }
            let name = (model["displayName"] as? String ?? model["label"] as? String)?.trimmedNonEmpty ?? modelID
            return (modelID, name, fraction, reset)
        }
        return groupedModelWindows(items)
    }

    static func windowsFromQuotaBuckets(_ body: [String: Any]) -> [UsageWindow] {
        guard let buckets = body["buckets"] as? [[String: Any]] else { return [] }
        let items: [(id: String, name: String, remaining: Double, reset: Date?)] = buckets.compactMap { bucket in
            guard let modelID = (bucket["modelId"] as? String)?.trimmedNonEmpty else { return nil }
            let reset = (bucket["resetTime"] as? String).flatMap(Dates.internetDate)
            guard let fraction = (bucket["remainingFraction"] as? Double) ?? (reset != nil ? 0.0 : nil) else { return nil }
            return (modelID, modelID, fraction, reset)
        }
        return groupedModelWindows(items)
    }

    private static func groupedModelWindows(_ items: [(id: String, name: String, remaining: Double, reset: Date?)]) -> [UsageWindow] {
        func aggregate(_ label: String, matching predicate: (String) -> Bool) -> UsageWindow? {
            let matches = items.filter { predicate("\($0.id) \($0.name)".lowercased()) }
            guard let lowest = matches.min(by: { $0.remaining < $1.remaining }) else { return nil }
            let reset = matches.compactMap(\.reset).min()
            return UsageWindow(label: label, percentUsed: max(0, min(100, (1 - lowest.remaining) * 100)), resetsAt: reset)
        }
        let gemini = aggregate("Gemini") { $0.contains("gemini") }
        let thirdParty = aggregate("3P") { $0.contains("claude") || $0.contains("gpt") }
        return [gemini, thirdParty].compactMap { $0 }
    }

    private static func nestedRemaining(_ raw: Any?) -> Double? {
        guard let dict = raw as? [String: Any] else { return nil }
        if let value = dict["remainingFraction"] as? Double ?? dict["remaining_fraction"] as? Double { return value }
        if (dict["case"] as? String) == "remainingFraction" { return dict["value"] as? Double }
        return nil
    }

    private static func extractProjectID(_ raw: Any?) -> String? {
        if let string = (raw as? String)?.trimmedNonEmpty { return string }
        guard let dict = raw as? [String: Any] else { return nil }
        return (dict["id"] as? String)?.trimmedNonEmpty ?? (dict["projectId"] as? String)?.trimmedNonEmpty
    }

    private static func rejectsClientForConsumerTier(_ body: [String: Any]) -> Bool {
        guard body["currentTier"] as? [String: Any] == nil,
              let ineligible = body["ineligibleTiers"] as? [[String: Any]] else { return false }
        return ineligible.contains { ($0["reasonCode"] as? String) == "GOOGLE_TOS_NOT_SUPPORTED_BY_CLIENT" }
    }

    private static func pickOnboardTier(_ body: [String: Any]) -> String? {
        guard let allowed = body["allowedTiers"] as? [[String: Any]] else { return nil }
        let preferred = allowed.first { $0["isDefault"] as? Bool == true } ?? allowed.first
        return (preferred?["id"] as? String)?.trimmedNonEmpty
    }

    private func fetchUserEmail(accessToken: String) async throws -> String? {
        let user = try await json(Net.get(Self.userInfoURL, bearer: accessToken))
        return (user["email"] as? String)?.trimmedNonEmpty
    }

    private static func email(fromIDToken idToken: String?) -> String? {
        guard let segment = idToken?.split(separator: ".").dropFirst().first else { return nil }
        var base64 = String(segment).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (claims["email"] as? String)?.trimmedNonEmpty
    }

    private func validToken(accountID: String, rejectedToken: String? = nil) async throws -> AntigravityToken {
        if let current = await store.load(AntigravityToken.self, key: keyPrefix + accountID),
           current.accessToken != rejectedToken,
           let expiry = current.expiresAt, expiry.timeIntervalSinceNow >= 120 {
            return current
        }
        return try await tokenRequests.run(key: accountID) {
            try await self.loadOrRefresh(accountID: accountID, rejectedToken: rejectedToken)
        }
    }

    private func loadOrRefresh(accountID: String, rejectedToken: String?) async throws -> AntigravityToken {
        let generation = credentialGeneration[accountID, default: 0]
        guard var stored = await store.load(AntigravityToken.self, key: keyPrefix + accountID) else {
            throw ProviderError.notAuthenticated
        }
        let rejected = rejectedToken == stored.accessToken
        let expiring = stored.expiresAt.map { $0.timeIntervalSinceNow < 120 } ?? true
        guard rejected || expiring else { return stored }
        guard let refresh = stored.refreshToken?.trimmedNonEmpty else {
            throw ProviderError.message("Google rejected the saved refresh token. Session authorization has expired.")
        }
        let body: [String: Any]
        do {
            body = try await json(Net.form(
                Self.tokenURL,
                [
                    "grant_type": "refresh_token",
                    "refresh_token": refresh,
                    "client_id": stored.clientID,
                    "client_secret": stored.clientSecret,
                ]
            ))
        } catch ProviderError.http(400, let response) {
            if let error = try? JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any],
               error["error"] as? String == "invalid_grant" {
                throw ProviderError.message("Google rejected the saved refresh token. Session authorization has expired.")
            }
            throw ProviderError.http(400, response)
        }
        guard let access = body["access_token"] as? String, !access.isEmpty else {
            throw ProviderError.malformed("no access_token in token refresh")
        }
        guard credentialGeneration[accountID, default: 0] == generation else {
            throw ProviderError.notAuthenticated
        }
        stored.accessToken = access
        stored.refreshToken = (body["refresh_token"] as? String)?.trimmedNonEmpty ?? stored.refreshToken
        stored.expiresAt = (body["expires_in"] as? Double).map { Date().addingTimeInterval($0) }
        try await store.save(stored, key: keyPrefix + accountID)
        Log.write("antigravity token renewed and saved")
        return stored
    }

    private static func askForOAuthClient() async throws -> AntigravityOAuthClient {
        try await MainActor.run {
            let idField = NSTextField(frame: NSRect(x: 0, y: 32, width: 340, height: 24))
            idField.stringValue = AntigravityOAuthClient.consumerClientID
            idField.placeholderString = "OAuth Client ID"
            let secretField = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
            secretField.placeholderString = "OAuth Client Secret"
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 60))
            container.addSubview(idField)
            container.addSubview(secretField)

            let alert = NSAlert()
            alert.messageText = "Antigravity OAuth client"
            alert.informativeText = "Antigravity is not installed on this Mac. Enter the Antigravity OAuth client secret once (saved in Keychain) to continue sign-in."
            alert.accessoryView = container
            alert.addButton(withTitle: "Continue")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            alert.window.initialFirstResponder = secretField
            guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
            guard let id = idField.stringValue.trimmedNonEmpty,
                  let secret = secretField.stringValue.trimmedNonEmpty else {
                throw ProviderError.malformed("empty OAuth client ID or secret")
            }
            return AntigravityOAuthClient(clientID: id, clientSecret: secret)
        }
    }
}

private extension String {
    var trimmedNonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
