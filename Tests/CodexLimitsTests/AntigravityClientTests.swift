import XCTest
@testable import CodexLimits

final class AntigravityClientTests: XCTestCase {
    func testDecodesActiveGeminiAndThirdPartyWindows() throws {
        let data = Data(#"""
        {
          "displayName": "Antigravity",
          "enabled": true,
          "installed": true,
          "status": "ready",
          "auth": { "status": "authenticated", "type": "oauth-personal", "label": "Google account" },
          "checkedAt": "2026-11-25T15:08:16.155Z",
          "usageLimits": {
            "checkedAt": "2026-11-25T15:08:15.704Z",
            "windows": [
              {
                "id": "3p-5h",
                "label": "Claude & GPT (shared) · 5-hour",
                "kind": "session",
                "usedPercent": 0,
                "windowDurationMins": 300
              },
              {
                "id": "gemini-5h",
                "label": "Gemini · 5-hour",
                "kind": "session",
                "usedPercent": 83.1327,
                "resetsAt": "2026-11-25T18:49:39.000Z",
                "windowDurationMins": 300
              },
              {
                "id": "3p-weekly",
                "label": "Claude & GPT (shared) · Weekly",
                "kind": "weekly",
                "usedPercent": 12.5,
                "resetsAt": "2026-12-01T18:44:13.000Z",
                "windowDurationMins": 10080
              },
              {
                "id": "gemini-weekly",
                "label": "Gemini · Weekly",
                "kind": "weekly",
                "usedPercent": 33.05486,
                "resetsAt": "2026-12-01T18:44:13.000Z",
                "windowDurationMins": 10080
              }
            ]
          }
        }
        """#.utf8)

        let now = try XCTUnwrap(AntigravityClient.parseTimestamp("2026-11-25T15:10:00Z"))
        let snapshot = try AntigravityClient.decode(data, now: now)

        XCTAssertEqual(snapshot.mainLimit.limitId, "antigravity")
        XCTAssertEqual(snapshot.mainLimit.name, "Antigravity")
        XCTAssertEqual(snapshot.mainLimit.window.durationMinutes, 300)
        XCTAssertEqual(snapshot.mainLimit.window.remainingPercent, 16.8673, accuracy: 0.0001)
        XCTAssertTrue(snapshot.mainLimit.window.hasResetTime)
        XCTAssertEqual(
            snapshot.fetchedAt,
            AntigravityClient.parseTimestamp("2026-11-25T15:08:15.704Z")
        )

        let weekly = try XCTUnwrap(UsageLimitWindow.weekly.reading(in: snapshot))
        XCTAssertEqual(weekly.window.remainingPercent, 66.94514, accuracy: 0.0001)
        XCTAssertTrue(weekly.window.hasResetTime)

        XCTAssertEqual(
            snapshot.otherLimits.map(\.name),
            [
                "Claude & GPT (shared) · 5-hour",
                "Claude & GPT (shared) · Weekly",
                "Weekly window"
            ]
        )
        XCTAssertFalse(snapshot.otherLimits[0].window.hasResetTime)
        XCTAssertEqual(snapshot.otherLimits[0].window.remainingPercent, 100)
        XCTAssertTrue(snapshot.otherLimits[1].window.hasResetTime)
        XCTAssertEqual(snapshot.otherLimits[1].window.remainingPercent, 87.5, accuracy: 0.0001)
    }

    func testDecodesFreshUnstartedWindowsWithoutResetsAt() throws {
        let data = Data(#"""
        {
          "enabled": true,
          "auth": { "status": "authenticated" },
          "usageLimits": {
            "checkedAt": "2026-11-25T15:28:57.538Z",
            "windows": [
              { "id": "3p-5h", "label": "Claude & GPT (shared) · 5-hour", "kind": "session", "usedPercent": 0, "windowDurationMins": 300 },
              { "id": "gemini-5h", "label": "Gemini · 5-hour", "kind": "session", "usedPercent": 0, "windowDurationMins": 300 },
              { "id": "3p-weekly", "label": "Claude & GPT (shared) · Weekly", "kind": "weekly", "usedPercent": 0, "windowDurationMins": 10080 },
              { "id": "gemini-weekly", "label": "Gemini · Weekly", "kind": "weekly", "usedPercent": 0, "windowDurationMins": 10080 }
            ]
          }
        }
        """#.utf8)

        let now = try XCTUnwrap(AntigravityClient.parseTimestamp("2026-11-25T15:30:00Z"))
        let snapshot = try AntigravityClient.decode(data, now: now)

        XCTAssertEqual(snapshot.mainLimit.window.remainingPercent, 100)
        XCTAssertFalse(snapshot.mainLimit.window.hasResetTime)
        XCTAssertEqual(UsageLimitWindow.available(in: snapshot), [.fiveHour, .weekly])
    }

    func testReportsExpectedErrors() {
        XCTAssertThrowsError(try AntigravityClient.readCache(
            at: FileManager.default.temporaryDirectory
                .appendingPathComponent("missing-antigravity-\(UUID().uuidString).json")
        )) { error in
            XCTAssertEqual(error as? AntigravityClientError, .cacheNotFound)
        }

        XCTAssertThrowsError(try AntigravityClient.decode(Data(#"{"enabled":false}"#.utf8))) { error in
            XCTAssertEqual(error as? AntigravityClientError, .disabled)
        }

        XCTAssertThrowsError(try AntigravityClient.decode(
            Data(#"{"enabled":true,"auth":{"status":"unauthenticated"}}"#.utf8)
        )) { error in
            XCTAssertEqual(error as? AntigravityClientError, .notAuthenticated)
        }

        XCTAssertThrowsError(try AntigravityClient.decode(
            Data(#"{"enabled":true,"auth":{"status":"authenticated"}}"#.utf8)
        )) { error in
            XCTAssertEqual(error as? AntigravityClientError, .usageNotCached)
        }

        XCTAssertThrowsError(try AntigravityClient.decode(
            Data(#"{"enabled":true,"usageLimits":{"windows":[],"unavailable":{"reason":"unsupported"}}}"#.utf8)
        )) { error in
            XCTAssertEqual(error as? AntigravityClientError, .usageUnavailable)
        }
    }

    func testActivityCacheParsesOutOfOrderEventsAndAppends() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("antigravity-activity-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let logsDir = root
            .appendingPathComponent("conv-1", isDirectory: true)
            .appendingPathComponent(".system_generated", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)

        let transcript = logsDir.appendingPathComponent("transcript.jsonl")
        let initialLines = """
        {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"2026-11-25T15:00:00Z"}
        {"step_index":2,"source":"MODEL","type":"RUN_COMMAND","created_at":"2026-11-25T15:02:00Z"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"2026-11-25T15:00:10Z"}
        {"step_index":3,"source":"SYSTEM","type":"SYSTEM_MESSAGE","created_at":"2026-11-25T15:05:00Z"}
        """ + "\n"
        try Data(initialLines.utf8).write(to: transcript)

        let cacheURL = root.appendingPathComponent("cache.json")
        let cache = AntigravityActivityCache(brainRoots: [root], cacheURL: cacheURL)
        let since = try XCTUnwrap(AntigravityClient.parseTimestamp("2026-11-25T14:00:00Z"))
        let now = try XCTUnwrap(AntigravityClient.parseTimestamp("2026-11-25T16:00:00Z"))

        let first = try cache.loadIntervals(since: since, now: now)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0].duration, 120, accuracy: 0.1)

        // Append a second turn after a 20-minute idle gap.
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("""
        {"step_index":4,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"2026-11-25T15:22:00Z"}
        {"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"2026-11-25T15:25:00Z"}
        """.utf8 + [0x0A]))
        try handle.close()

        let second = try cache.loadIntervals(since: since, now: now)
        XCTAssertEqual(second.count, 2)
        XCTAssertEqual(second[0].duration, 120, accuracy: 0.1)
        XCTAssertEqual(second[1].duration, 180, accuracy: 0.1)
    }

    func testUnifiedSourcesOrderingMigrationAndMenuBar() {
        let primary = ClaudeAccount.default
        let secondary = ClaudeAccount(configDirectory: "/tmp/.claude_account2")
        let claudeOptions = [
            ClaudeAccountOption(account: primary, label: "Claude Max 20×", email: nil),
            ClaudeAccountOption(account: secondary, label: "Claude Max 5×", email: nil)
        ]
        let available = UsageSourceOption.availableOptions(claudeOptions: claudeOptions)
        XCTAssertEqual(available.map(\.label), ["Claude Max 20×", "Claude Max 5×", "Antigravity", "Codex"])

        // Legacy migration from Claude with two accounts + Antigravity cache enables all 3.
        let migrated = UsageSourceOption.enabledOptions(
            available: available,
            orderIDs: [],
            savedEnabledIDs: nil,
            legacyActive: UsageSourceSelection(provider: .claude, claudeAccount: primary),
            legacyShowsBothClaudeAccounts: true,
            legacyShowsAntigravityAlongsideClaude: true,
            hasAntigravityCache: true
        )
        XCTAssertEqual(migrated.map(\.label), ["Claude Max 20×", "Claude Max 5×", "Antigravity"])

        // Custom order and arbitrary selection (e.g. Antigravity, Codex, Claude 20×).
        let customOrder = [
            UsageSourceSelection(provider: .antigravity).id,
            UsageSourceSelection(provider: .codex).id,
            UsageSourceSelection(provider: .claude, claudeAccount: primary).id,
            UsageSourceSelection(provider: .claude, claudeAccount: secondary).id
        ]
        let customEnabled = UsageSourceOption.enabledOptions(
            available: available,
            orderIDs: customOrder,
            savedEnabledIDs: Array(customOrder.prefix(3)),
            legacyActive: UsageSourceSelection(provider: .codex),
            legacyShowsBothClaudeAccounts: false,
            legacyShowsAntigravityAlongsideClaude: false,
            hasAntigravityCache: true
        )
        XCTAssertEqual(customEnabled.map(\.label), ["Antigravity", "Codex", "Claude Max 20×"])

        // Side-by-side menu bar follows the exact enabled order, or nil when disabled or single-source.
        XCTAssertEqual(
            UsageSourceOption.menuBarSources(enabled: customEnabled, showsAllEnabled: true),
            customEnabled.map(\.selection)
        )
        XCTAssertNil(UsageSourceOption.menuBarSources(enabled: customEnabled, showsAllEnabled: false))
        XCTAssertNil(UsageSourceOption.menuBarSources(
            enabled: Array(customEnabled.prefix(1)),
            showsAllEnabled: true
        ))

        // Selection ID round-trip for every provider and custom Claude folder.
        for option in available {
            XCTAssertEqual(UsageSourceSelection(id: option.id), option.selection)
        }
    }
}
