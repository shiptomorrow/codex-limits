import Foundation

enum AntigravityClientError: LocalizedError, Equatable {
    case cacheNotFound
    case disabled
    case notAuthenticated
    case usageNotCached
    case usageUnavailable
    case invalidCache
    case mainLimitMissing
    case languageServerNotRunning

    var errorDescription: String? {
        switch self {
        case .cacheNotFound:
            "T3 Code’s Antigravity cache was not found. Open T3 Code with Antigravity enabled, then refresh."
        case .disabled:
            "Antigravity is disabled in T3 Code."
        case .notAuthenticated:
            "Antigravity is not signed in in T3 Code."
        case .usageNotCached:
            "T3 Code hasn’t cached Antigravity usage yet. Wait for T3 Code to refresh, then try again."
        case .languageServerNotRunning:
            "Antigravity isn’t running in T3 Code. Open an Antigravity thread in T3 Code, then refresh."
        case .usageUnavailable:
            "T3 Code reported Antigravity usage as unavailable."
        case .invalidCache:
            "T3 Code’s Antigravity cache could not be read."
        case .mainLimitMissing:
            "T3 Code hasn’t reported an Antigravity usage window yet."
        }
    }
}

/// Reads Antigravity usage limits from the Antigravity language server that T3 Code runs locally,
/// falling back to T3 Code's provider cache (`~/.t3/caches/antigravity.json`) for older T3 builds.
/// Only talks to 127.0.0.1 and never reads Antigravity's credentials or spawns processes.
@MainActor
final class AntigravityClient: UsageClient {
    nonisolated static var defaultCacheURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".t3", isDirectory: true)
            .appendingPathComponent("caches", isDirectory: true)
            .appendingPathComponent("antigravity.json")
    }

    nonisolated static var isCacheAvailable: Bool {
        FileManager.default.fileExists(atPath: defaultCacheURL.path)
    }

    /// The tier rarely changes, so it's checked far less often than usage.
    nonisolated static let tierRefreshInterval: TimeInterval = 10 * 60
    nonisolated static let tierRetryInterval: TimeInterval = 60

    private let cacheURL: URL
    private let languageServer: AntigravityLanguageServer
    private let now: () -> Date
    private var tier: PlanIdentity?
    private var nextTierCheckAt: Date?

    var retryAt: Date? { nil }

    /// `lastPlan` is the tier from the saved reading, shown until the server reports one.
    init(
        cacheURL: URL = AntigravityClient.defaultCacheURL,
        languageServer: AntigravityLanguageServer = AntigravityLanguageServer(),
        lastPlan: PlanIdentity? = nil,
        now: @escaping () -> Date = { Date() }
    ) {
        tier = lastPlan
        self.cacheURL = cacheURL
        self.languageServer = languageServer
        self.now = now
    }

    func fetch() async throws -> UsageSnapshot {
        let url = cacheURL
        let server = languageServer
        let currentDate = now()
        let checksTier = nextTierCheckAt.map { currentDate >= $0 } ?? true
        let (snapshot, checkedTier, triedTier) = try await Task.detached(priority: .utility) {
            if let windows = await server.fetchWindows() {
                let snapshot = try Self.makeSnapshot(windows: windows, observedAt: currentDate)
                let tier = checksTier ? await server.fetchUserTier() : nil
                return (snapshot, tier, checksTier)
            }
            do {
                return (try Self.readCache(at: url, now: currentDate), nil, false)
            } catch AntigravityClientError.usageNotCached, AntigravityClientError.cacheNotFound {
                // Current T3 Code builds no longer cache usage, so the live server is the only source.
                throw AntigravityClientError.languageServerNotRunning
            }
        }.value

        if triedTier {
            if let checkedTier { tier = checkedTier }
            nextTierCheckAt = currentDate.addingTimeInterval(
                checkedTier == nil ? Self.tierRetryInterval : Self.tierRefreshInterval
            )
        }
        guard let tier else { return snapshot }
        return snapshot.withPlan(tier)
    }

    func shutdown() {}

    nonisolated static func readCache(at url: URL, now: Date = Date()) throws -> UsageSnapshot {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw AntigravityClientError.cacheNotFound
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            CodexDiagnostics.record(
                "Could not read T3 Code Antigravity cache",
                details: "Path: \(url.path)\nError: \(error)"
            )
            throw AntigravityClientError.invalidCache
        }
        let modificationDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
        return try decode(data, fallbackDate: modificationDate, now: now)
    }

    nonisolated static func decode(
        _ data: Data,
        fallbackDate: Date? = nil,
        now: Date = Date()
    ) throws -> UsageSnapshot {
        let payload: CachePayload
        do {
            payload = try JSONDecoder().decode(CachePayload.self, from: data)
        } catch {
            CodexDiagnostics.record(
                "Could not decode T3 Code Antigravity cache",
                details: "Decode error: \(error)\nPayload: \(String(decoding: data.prefix(4_000), as: UTF8.self))"
            )
            throw AntigravityClientError.invalidCache
        }

        if payload.enabled == false {
            throw AntigravityClientError.disabled
        }
        if let authStatus = payload.auth?.status?.lowercased(),
           !authStatus.isEmpty,
           authStatus != "authenticated" {
            throw AntigravityClientError.notAuthenticated
        }
        guard let usageLimits = payload.usageLimits else {
            throw AntigravityClientError.usageNotCached
        }
        let rawWindows = usageLimits.windows ?? []
        if rawWindows.isEmpty {
            if usageLimits.unavailable != nil {
                throw AntigravityClientError.usageUnavailable
            }
            throw AntigravityClientError.mainLimitMissing
        }

        let observedAt = [
            usageLimits.checkedAt.flatMap(parseTimestamp),
            payload.checkedAt.flatMap(parseTimestamp),
            fallbackDate
        ]
            .compactMap { $0 }
            .first
            .map { min($0, now) } ?? now

        return try makeSnapshot(windows: rawWindows, observedAt: observedAt)
    }

    nonisolated static func makeSnapshot(
        windows rawWindows: [WindowPayload],
        observedAt: Date
    ) throws -> UsageSnapshot {
        let parsed = rawWindows.compactMap { entry -> ParsedWindow? in
            guard let duration = durationMinutes(for: entry),
                  entry.usedPercent.isFinite else { return nil }
            let remaining = min(max(100 - entry.usedPercent, 0), 100)
            let resetDate = entry.resetsAt.flatMap(parseResetDate)
            let window = UsageWindow(
                remainingPercent: remaining,
                resetsAt: resetDate ?? observedAt.addingTimeInterval(Double(duration) * 60),
                durationMinutes: duration,
                hasResetTime: resetDate != nil
            )
            return ParsedWindow(
                id: entry.id,
                label: entry.label ?? entry.id,
                window: window
            )
        }

        let hasGeminiWindows = parsed.contains { $0.id.lowercased().hasPrefix("gemini") }
        let isMainWindow: (ParsedWindow) -> Bool = { entry in
            let lowered = entry.id.lowercased()
            if hasGeminiWindows {
                return lowered.hasPrefix("gemini")
            }
            return !lowered.hasPrefix("3p")
        }

        let mainCandidates = parsed.filter(isMainWindow)
        guard let mainWindow = mainCandidates
            .map(\.window)
            .min(by: { $0.remainingPercent < $1.remainingPercent }) else {
            throw AntigravityClientError.mainLimitMissing
        }

        let mainID = UsageProvider.antigravity.mainLimitID
        let extraMainWindows = mainCandidates
            .map(\.window)
            .filter { $0 != mainWindow }
            .map {
                LimitReading(
                    limitId: mainID,
                    name: windowName($0.durationMinutes),
                    window: $0
                )
            }

        let scopedLimits = parsed
            .filter { !isMainWindow($0) }
            .map { entry in
                LimitReading(
                    limitId: "\(mainID)-\(entry.id)",
                    name: entry.label,
                    window: entry.window
                )
            }

        let others = (extraMainWindows + scopedLimits)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        return UsageSnapshot(
            mainLimit: LimitReading(limitId: mainID, name: "Antigravity", window: mainWindow),
            otherLimits: others,
            tokenHistory: [],
            emergencyResetCount: 0,
            nextEmergencyResetExpiration: nil,
            fetchedAt: observedAt,
            planType: nil
        )
    }

    private struct ParsedWindow {
        let id: String
        let label: String
        let window: UsageWindow
    }

    private struct CachePayload: Decodable {
        let enabled: Bool?
        let status: String?
        let auth: AuthPayload?
        let checkedAt: String?
        let usageLimits: UsageLimitsPayload?
    }

    private struct AuthPayload: Decodable {
        let status: String?
        let type: String?
        let label: String?
    }

    private struct UsageLimitsPayload: Decodable {
        let checkedAt: String?
        let windows: [WindowPayload]?
        let unavailable: UnavailablePayload?
    }

    private struct UnavailablePayload: Decodable {
        let reason: String?
    }

    struct WindowPayload: Decodable, Equatable, Sendable {
        let id: String
        let label: String?
        let kind: String?
        let usedPercent: Double
        let resetsAt: String?
        let windowDurationMins: Int?
    }

    nonisolated private static func durationMinutes(for entry: WindowPayload) -> Int? {
        if let minutes = entry.windowDurationMins, minutes > 0 {
            return minutes
        }
        switch entry.kind?.lowercased() {
        case "weekly": return UsageLimitWindow.weekly.durationMinutes
        case "session": return UsageLimitWindow.fiveHour.durationMinutes
        default: return nil
        }
    }

    nonisolated private static func windowName(_ minutes: Int) -> String {
        if minutes == 10_080 { return "Weekly window" }
        if minutes.isMultiple(of: 60) { return "\(minutes / 60)-hour window" }
        return "Additional window"
    }

    /// Parses an ISO-8601 timestamp, preserving fractional seconds when present.
    nonisolated static func parseTimestamp(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) {
            return date
        }
        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]
        return whole.date(from: value)
    }

    /// Parses reset timestamps while dropping fractional seconds so sub-second jitter
    /// doesn't split history windows.
    nonisolated static func parseResetDate(_ value: String) -> Date? {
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
