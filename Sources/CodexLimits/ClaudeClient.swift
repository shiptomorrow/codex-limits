import Foundation

enum ClaudeClientError: LocalizedError, Equatable {
    case credentialsNotFound
    case authenticationFailed
    case invalidResponse
    case mainLimitMissing
    case timedOut
    case connectionFailed
    case serviceUnavailable
    case rateLimited
    case requestFailed

    var errorDescription: String? {
        switch self {
        case .credentialsNotFound:
            "Claude Code sign-in was not found. Install Claude Code, run /login, and try again."
        case .authenticationFailed:
            "Claude Code sign-in expired. Open Claude Code to renew it, then try refreshing."
        case .invalidResponse:
            "Claude returned usage data this app could not read."
        case .mainLimitMissing:
            "Claude has not reported a usage window yet. Use Claude Code, then refresh."
        case .timedOut:
            "Claude took too long to respond. Try refreshing again."
        case .connectionFailed:
            "Couldn’t reach Claude. Check your internet connection and try refreshing."
        case .serviceUnavailable:
            "Claude usage service is temporarily unavailable. Try refreshing again shortly."
        case .rateLimited:
            "Claude is limiting usage checks. The app will try again in a few minutes."
        case .requestFailed:
            "Claude usage service returned an error. Try refreshing again."
        }
    }
}

struct ClaudeCredentials: Equatable, Sendable {
    let accessToken: String
    let expiresAt: Date?
    let subscriptionType: String?
    let rateLimitTier: String?

    func isExpired(at date: Date) -> Bool {
        expiresAt.map { $0 <= date } ?? false
    }

    var planType: String? {
        let tier = rateLimitTier?.lowercased() ?? ""
        switch subscriptionType?.lowercased() {
        case "max":
            if tier.contains("20x") { return "claude_max_20x" }
            if tier.contains("5x") { return "claude_max_5x" }
            return "claude_max"
        case "pro": return "claude_pro"
        case "team": return "claude_team"
        case "enterprise": return "claude_enterprise"
        case "free": return "claude_free"
        default: return nil
        }
    }

    static func decode(_ data: Data) -> ClaudeCredentials? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = object["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String,
              !token.isEmpty else { return nil }
        let expiresAt = (oauth["expiresAt"] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue / 1_000)
        }
        return ClaudeCredentials(
            accessToken: token,
            expiresAt: expiresAt,
            subscriptionType: oauth["subscriptionType"] as? String,
            rateLimitTier: oauth["rateLimitTier"] as? String
        )
    }
}

/// Reads Claude subscription limits with the OAuth token Claude Code stores.
/// The token is never refreshed here: refresh tokens rotate, and refreshing
/// outside Claude Code would sign Claude Code out. An expired token is renewed
/// by sending Claude Code a one-word prompt instead, like the server logger does.
@MainActor
final class ClaudeClient: UsageClient {
    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    /// The usage endpoint allows about one request a minute per account, shared with
    /// servers and other apps, so poll it at most every 90 seconds.
    nonisolated static let minimumFetchInterval: TimeInterval = 90
    /// Timers can fire slightly early; without slack an early tick would skip a whole interval.
    private static let fetchIntervalSlack: TimeInterval = 5
    /// Delays after consecutive rate limits; the last one repeats until a request succeeds.
    /// Retrying sooner than a minute almost always hits the limit again.
    nonisolated static let rateLimitBackoffSchedule: [TimeInterval] = [60, 3 * 60, 5 * 60]
    /// Mirrors `CLAUDE_LOGIN_RETRY_INTERVAL` in the server logger.
    private static let loginRenewalRetryInterval: TimeInterval = 15 * 60
    nonisolated private static let loginRenewalTimeout: TimeInterval = 60

    private let account: ClaudeAccount
    private let session: URLSession
    private let now: () -> Date
    private var credentials: ClaudeCredentials?
    /// The plan last read from Claude Code's config, kept when a later read fails.
    private var configPlanType: String?
    private var lastSnapshot: UsageSnapshot?
    /// When `lastSnapshot`'s data was read, so a newer Claude Code cache can replace it.
    private var lastSnapshotReadAt: Date?
    /// Request timing outlives the client, so switching accounts or restarting
    /// the app doesn't send a request the rate limit would refuse.
    private var lastRequestAt: Date? { didSet { saveRequestState() } }
    private var backoffUntil: Date? { didSet { saveRequestState() } }
    private var consecutiveRateLimits = 0 { didSet { saveRequestState() } }
    private var lastLoginRenewalAt: Date?

    var retryAt: Date? { backoffUntil }

    /// `lastSnapshot` is the account's saved reading, returned until a new request is allowed.
    init(
        account: ClaudeAccount = .default,
        lastSnapshot: UsageSnapshot? = nil,
        session: URLSession? = nil,
        now: @escaping () -> Date = { Date() }
    ) {
        self.account = account
        self.lastSnapshot = lastSnapshot
        self.lastSnapshotReadAt = lastSnapshot?.fetchedAt
        if let data = UserDefaults.standard.data(forKey: account.storageKey(Self.requestStateKey)),
           let state = try? JSONDecoder().decode(RequestState.self, from: data) {
            lastRequestAt = state.lastRequestAt
            backoffUntil = state.backoffUntil
            consecutiveRateLimits = state.consecutiveRateLimits
        }
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 15
            configuration.timeoutIntervalForResource = 30
            self.session = URLSession(configuration: configuration)
        }
        self.now = now
    }

    func fetch() async throws -> UsageSnapshot {
        let local = await localCaches()
        if let planType = local.configPlanType { configPlanType = planType }
        var snapshot = try await fetchUsage(cached: local.usage)
        // The snapshot's plan comes from the credentials, which may have just been reloaded.
        if let planType = ClaudeAccountOption.preferredPlanType(
            config: configPlanType,
            credentials: snapshot.planType
        ), planType != snapshot.planType {
            snapshot = snapshot.withPlan(PlanIdentity(
                id: planType,
                name: UsageSnapshot.subscriptionName(forPlanType: planType) ?? planType
            ))
        }
        guard let resets = local.resets else { return snapshot }
        return snapshot.withResets(count: resets.resetsLeft, nextExpiration: resets.nextExpiration)
    }

    private func fetchUsage(cached: (fetchedAt: Date, snapshot: UsageSnapshot)?) async throws -> UsageSnapshot {
        let currentDate = now()
        // While our own requests are rate limited, Claude Code keeps refreshing its cache;
        // fall back to that reading whenever it is newer than the one we hold.
        if let cached, cached.fetchedAt > (lastSnapshotReadAt ?? .distantPast) {
            lastSnapshot = cached.snapshot
            lastSnapshotReadAt = cached.fetchedAt
        }
        if let cached,
           currentDate.timeIntervalSince(cached.fetchedAt) < Self.minimumFetchInterval,
           lastRequestAt.map({ cached.fetchedAt > $0 }) ?? true {
            // Claude Code's request counts toward the same per-account limit,
            // so the next request of our own waits a full interval after it.
            lastRequestAt = cached.fetchedAt
            lastSnapshot = cached.snapshot
            return cached.snapshot.refetched(at: currentDate)
        }
        if let backoffUntil, currentDate < backoffUntil {
            guard let lastSnapshot else { throw ClaudeClientError.rateLimited }
            return lastSnapshot.refetched(at: currentDate)
        }
        if consecutiveRateLimits == 0, let lastSnapshot, let lastRequestAt,
           currentDate.timeIntervalSince(lastRequestAt) < Self.minimumFetchInterval - Self.fetchIntervalSlack {
            return lastSnapshot.refetched(at: currentDate)
        }

        for attempt in 0...1 {
            var credentials = try await currentCredentials(forceReload: attempt > 0)
            if credentials.isExpired(at: currentDate) {
                // Claude Code may have renewed the token since it was cached.
                if attempt == 0 { continue }
                // Claude Code only renews its sign-in while it runs, so it lapses after a few idle hours.
                guard await renewLogin(at: currentDate) else {
                    throw ClaudeClientError.authenticationFailed
                }
                credentials = try await currentCredentials(forceReload: true)
                if credentials.isExpired(at: currentDate) {
                    throw ClaudeClientError.authenticationFailed
                }
            }

            var request = URLRequest(url: Self.usageURL)
            request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
            request.setValue("codex-limits/\(version)", forHTTPHeaderField: "User-Agent")

            let data: Data
            let response: URLResponse
            do {
                lastRequestAt = currentDate
                (data, response) = try await session.data(for: request)
            } catch let error as URLError {
                CodexDiagnostics.record("Claude usage request failed", details: "\(error)")
                throw error.code == .timedOut
                    ? ClaudeClientError.timedOut
                    : ClaudeClientError.connectionFailed
            }

            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200:
                backoffUntil = nil
                consecutiveRateLimits = 0
                let snapshot = try Self.decode(
                    data,
                    planType: credentials.planType,
                    fetchedAt: now()
                )
                lastSnapshot = snapshot
                lastSnapshotReadAt = snapshot.fetchedAt
                return snapshot
            case 401, 403:
                if attempt == 0 { continue }
                CodexDiagnostics.record(
                    "Claude usage request was not authorized",
                    details: "Status: \(status)"
                )
                throw ClaudeClientError.authenticationFailed
            case 429:
                let serverRetryAfter = (response as? HTTPURLResponse)?
                    .value(forHTTPHeaderField: "Retry-After")
                    .flatMap(TimeInterval.init) ?? 0
                let delay = Self.rateLimitBackoff(
                    afterConsecutiveRateLimits: consecutiveRateLimits,
                    serverRetryAfter: serverRetryAfter
                )
                consecutiveRateLimits += 1
                backoffUntil = currentDate.addingTimeInterval(delay)
                CodexDiagnostics.record(
                    "Claude usage request was rate limited",
                    details: "Server retry after: \(Int(serverRetryAfter)) seconds; retrying in \(Int(delay)) seconds"
                )
                guard let lastSnapshot else { throw ClaudeClientError.rateLimited }
                return lastSnapshot.refetched(at: currentDate)
            case 500...599:
                throw ClaudeClientError.serviceUnavailable
            default:
                CodexDiagnostics.record(
                    "Claude usage request failed",
                    details: "Status: \(status)\n\(String(decoding: data.prefix(2_000), as: UTF8.self))"
                )
                throw ClaudeClientError.requestFailed
            }
        }
        throw ClaudeClientError.authenticationFailed
    }

    func shutdown() {
        session.invalidateAndCancel()
    }

    private static let requestStateKey = "claudeRequestState"

    private struct RequestState: Codable {
        let lastRequestAt: Date?
        let backoffUntil: Date?
        let consecutiveRateLimits: Int
    }

    private func saveRequestState() {
        let state = RequestState(
            lastRequestAt: lastRequestAt,
            backoffUntil: backoffUntil,
            consecutiveRateLimits: consecutiveRateLimits
        )
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: account.storageKey(Self.requestStateKey))
        }
    }

    /// Steps through the backoff schedule, unless the server asks for a longer wait.
    nonisolated static func rateLimitBackoff(
        afterConsecutiveRateLimits count: Int,
        serverRetryAfter: TimeInterval
    ) -> TimeInterval {
        let scheduled = rateLimitBackoffSchedule[min(max(count, 0), rateLimitBackoffSchedule.count - 1)]
        return max(scheduled, serverRetryAfter.isFinite ? serverRetryAfter : 0)
    }

    private func renewLogin(at date: Date) async -> Bool {
        if let lastLoginRenewalAt,
           date.timeIntervalSince(lastLoginRenewalAt) < Self.loginRenewalRetryInterval {
            return false
        }
        lastLoginRenewalAt = date
        let account = account
        let renewed = await Task.detached(priority: .utility) { Self.pingClaudeCode(as: account) }.value
        CodexDiagnostics.record(
            renewed ? "Renewed Claude Code sign-in with a ping" : "Couldn’t renew Claude Code sign-in with a ping"
        )
        return renewed
    }

    /// Sends a one-word prompt on the cheapest model, with no tools, settings, MCP servers or saved session.
    nonisolated private static func pingClaudeCode(as account: ClaudeAccount) -> Bool {
        guard let executable = claudeExecutable() else { return false }
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "-p", "ping", "--model", "haiku", "--effort", "low", "--tools", "",
            "--no-session-persistence", "--setting-sources", "", "--strict-mcp-config"
        ]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        var environment = account.environment(ProcessInfo.processInfo.environment)
        environment["PATH"] = [
            executable.deletingLastPathComponent().path,
            environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        ].joined(separator: ":")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return false
        }
        if finished.wait(timeout: .now() + loginRenewalTimeout) == .timedOut {
            process.terminate()
            return false
        }
        return process.terminationStatus == 0
    }

    /// Apps launched from Finder don't get the login PATH, so check where Claude Code installs itself.
    nonisolated private static func claudeExecutable() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/claude",
            "\(home)/.claude/local/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "\(home)/.npm-global/bin/claude",
            "\(home)/.bun/bin/claude"
        ]
        return candidates
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    /// Claude Code keeps its latest usage response in the account's `.claude.json`; reusing a recent
    /// one saves a request against the usage endpoint's shared rate limit. Limit resets
    /// come from the Claude desktop app's cache, keyed by the organization named there.
    private func localCaches() async -> (
        usage: (fetchedAt: Date, snapshot: UsageSnapshot)?,
        resets: ClaudeResetGrants?,
        configPlanType: String?
    ) {
        let credentialsPlanType = (try? await currentCredentials(forceReload: false))?.planType
        let currentDate = now()
        let file = account.configFile
        return await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: file) else { return (nil, nil, nil) }
            let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let organization = (config?["oauthAccount"] as? [String: Any])?["organizationUuid"] as? String
            return (
                Self.cachedUsage(fromClaudeCodeConfig: data, planType: credentialsPlanType),
                organization.flatMap { ClaudeResetCache.read(organizationUUID: $0, now: currentDate) },
                config.flatMap(ClaudeAccountOption.planType(inConfig:))
            )
        }.value
    }

    nonisolated static func cachedUsage(
        fromClaudeCodeConfig data: Data,
        planType: String?
    ) -> (fetchedAt: Date, snapshot: UsageSnapshot)? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cache = object["cachedUsageUtilization"] as? [String: Any],
              let fetchedAtMs = (cache["fetchedAtMs"] as? NSNumber)?.doubleValue,
              let usage = cache["utilization"] as? [String: Any] else { return nil }
        // A cache left over from another signed-in account must not be shown as this one.
        let account = (object["oauthAccount"] as? [String: Any])?["accountUuid"] as? String
        guard let account, cache["accountUuid"] as? String == account else { return nil }
        let fetchedAt = Date(timeIntervalSince1970: fetchedAtMs / 1_000)
        guard let snapshot = try? decode(usage, planType: planType, fetchedAt: fetchedAt) else {
            return nil
        }
        return (fetchedAt, snapshot)
    }

    private func currentCredentials(forceReload: Bool) async throws -> ClaudeCredentials {
        if !forceReload, let credentials {
            return credentials
        }
        let account = account
        guard let loaded = await Task.detached(priority: .utility, operation: {
            Self.loadCredentials(of: account)
        }).value else {
            credentials = nil
            throw ClaudeClientError.credentialsNotFound
        }
        credentials = loaded
        return loaded
    }

    nonisolated private static func loadCredentials(of account: ClaudeAccount) -> ClaudeCredentials? {
        if let data = keychainCredentials(service: account.keychainService),
           let credentials = ClaudeCredentials.decode(data) {
            return credentials
        }
        return (try? Data(contentsOf: account.credentialsFile)).flatMap(ClaudeCredentials.decode)
    }

    nonisolated private static func keychainCredentials(service: String) -> Data? {
        // Claude Code writes this item with the security tool, which is therefore
        // trusted to read it back without a keychain prompt.
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service, "-w"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return data
    }

    nonisolated static func decode(
        _ data: Data,
        planType: String?,
        fetchedAt: Date
    ) throws -> UsageSnapshot {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            CodexDiagnostics.record(
                "Could not decode Claude usage response",
                details: String(decoding: data.prefix(4_000), as: UTF8.self)
            )
            throw ClaudeClientError.invalidResponse
        }
        return try decode(object, planType: planType, fetchedAt: fetchedAt)
    }

    nonisolated private static func decode(
        _ object: [String: Any],
        planType: String?,
        fetchedAt: Date
    ) throws -> UsageSnapshot {
        let mainWindows = [
            window(object["five_hour"], durationMinutes: 300),
            window(object["seven_day"], durationMinutes: 10_080)
        ].compactMap { $0 }
        guard let mainWindow = mainWindows.min(by: {
            $0.remainingPercent < $1.remainingPercent
        }) else {
            throw ClaudeClientError.mainLimitMissing
        }
        let mainID = UsageProvider.claude.mainLimitID

        let extraMainWindows = mainWindows
            .filter { $0 != mainWindow }
            .map {
                LimitReading(
                    limitId: mainID,
                    name: $0.durationMinutes == 10_080 ? "Weekly window" : "5-hour window",
                    window: $0
                )
            }

        var scopedLimits: [LimitReading] = []
        if let limits = object["limits"] as? [[String: Any]] {
            scopedLimits = limits.compactMap(scopedLimit)
        } else {
            for (key, name) in [("seven_day_opus", "Opus"), ("seven_day_sonnet", "Sonnet")] {
                guard let window = window(object[key], durationMinutes: 10_080) else { continue }
                scopedLimits.append(LimitReading(
                    limitId: "\(mainID)-\(name.lowercased())",
                    name: "\(name) weekly",
                    window: window
                ))
            }
        }

        // Fable weekly always sorts last; everything else is alphabetical.
        let isFableWeekly = { (limit: LimitReading) in limit.name.lowercased() == "fable weekly" }
        let others = (extraMainWindows + scopedLimits).sorted {
            if isFableWeekly($0) != isFableWeekly($1) { return isFableWeekly($1) }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        return UsageSnapshot(
            mainLimit: LimitReading(limitId: mainID, name: "Claude", window: mainWindow),
            otherLimits: others,
            tokenHistory: [],
            emergencyResetCount: 0,
            nextEmergencyResetExpiration: nil,
            fetchedAt: fetchedAt,
            planType: planType
        )
    }

    nonisolated private static func scopedLimit(_ limit: [String: Any]) -> LimitReading? {
        guard let scope = limit["scope"] as? [String: Any],
              let percent = (limit["percent"] as? NSNumber)?.doubleValue,
              let resetsAt = (limit["resets_at"] as? String).flatMap(date) else { return nil }
        let scopeName = [scope["model"], scope["surface"]]
            .compactMap { value -> String? in
                if let value = value as? String { return value }
                let named = value as? [String: Any]
                return named?["display_name"] as? String ?? named?["id"] as? String
            }
            .first
        guard let scopeName, !scopeName.isEmpty else { return nil }
        let isWeekly = (limit["group"] as? String) != "session"
        let slug = scopeName.lowercased().filter { $0.isLetter || $0.isNumber }
        return LimitReading(
            limitId: "\(UsageProvider.claude.mainLimitID)-\(slug)",
            name: "\(scopeName) \(isWeekly ? "weekly" : "session")",
            window: UsageWindow(
                remainingPercent: min(max(100 - percent, 0), 100),
                preciseRemainingPercent: preciseRemaining(limit["percent_precise"], used: percent),
                resetsAt: resetsAt,
                durationMinutes: isWeekly ? 10_080 : 300
            )
        )
    }

    nonisolated private static func window(_ value: Any?, durationMinutes: Int) -> UsageWindow? {
        guard let value = value as? [String: Any],
              let utilization = (value["utilization"] as? NSNumber)?.doubleValue,
              let resetsAt = (value["resets_at"] as? String).flatMap(date) else { return nil }
        return UsageWindow(
            remainingPercent: min(max(100 - utilization, 0), 100),
            preciseRemainingPercent: preciseRemaining(value["utilization_precise"], used: utilization),
            resetsAt: resetsAt,
            durationMinutes: durationMinutes
        )
    }

    /// The usage response pairs each whole-number percentage, rounded up, with a
    /// one-decimal `_precise` one. The field is undocumented, so a value more than a
    /// point from the whole number is ignored rather than displayed.
    nonisolated private static func preciseRemaining(_ value: Any?, used: Double) -> Double? {
        guard let precise = (value as? NSNumber)?.doubleValue,
              precise.isFinite,
              abs(precise - used) < 1 else { return nil }
        return min(max(100 - precise, 0), 100)
    }

    /// Parses reset timestamps, dropping the microseconds the API includes.
    /// Resets fall on whole minutes, and the jitter would split history windows.
    nonisolated static func date(_ value: String) -> Date? {
        var text = value
        if let dot = text.firstIndex(of: "."),
           let end = text[dot...].firstIndex(where: { "+-Z".contains($0) }) {
            text.removeSubrange(dot ..< end)
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
