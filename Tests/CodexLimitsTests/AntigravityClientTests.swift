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

    func testDecodesLanguageServerQuotaSummary() throws {
        let data = Data(#"""
        {"response":{"groups":[
          {"displayName":"Gemini Models","buckets":[
            {"bucketId":"gemini-weekly","window":"weekly","remainingFraction":0.20239572,"resetTime":"2026-12-03T19:00:29Z"},
            {"bucketId":"gemini-5h","window":"5h","remainingFraction":0.9197639,"resetTime":"2026-11-28T02:01:56Z"}
          ]},
          {"displayName":"Claude and GPT models","buckets":[
            {"bucketId":"3p-weekly","window":"weekly","remainingFraction":1},
            {"bucketId":"3p-5h","window":"5h","remainingFraction":1},
            {"bucketId":"3p-off","window":"5h","remainingFraction":0.5,"disabled":true}
          ]}
        ]}}
        """#.utf8)

        let windows = try AntigravityLanguageServer.decodeQuotaSummary(data)
        XCTAssertEqual(windows.map(\.id), ["gemini-weekly", "gemini-5h", "3p-weekly", "3p-5h"])
        XCTAssertEqual(windows[1].label, "Gemini · 5-hour")
        XCTAssertEqual(windows[1].kind, "session")
        XCTAssertEqual(windows[1].windowDurationMins, 300)
        XCTAssertEqual(windows[2].label, "Claude & GPT (shared) · Weekly")

        let now = try XCTUnwrap(AntigravityClient.parseTimestamp("2026-11-27T21:45:00Z"))
        let snapshot = try AntigravityClient.makeSnapshot(windows: windows, observedAt: now)
        XCTAssertEqual(snapshot.mainLimit.window.durationMinutes, 10_080)
        XCTAssertEqual(snapshot.mainLimit.window.remainingPercent, 20.239572, accuracy: 0.0001)
        XCTAssertEqual(snapshot.fetchedAt, now)
        XCTAssertEqual(snapshot.otherLimits.count, 3)
    }

    func testParsesLanguageServerLogs() {
        XCTAssertEqual(AntigravityLanguageServer.processID(fromLogName: "acp-server-20261127_233209-79690.log"), 79690)
        XCTAssertNil(AntigravityLanguageServer.processID(fromLogName: "other-79690.log"))
        XCTAssertNil(AntigravityLanguageServer.processID(fromLogName: "acp-server-20261127_233209-x.log"))

        let log = """
        I1127 23:32:09.337657      67 server.go:1313] Language server will attempt to listen on host localhost
        I1127 23:32:09.338503      67 server.go:1328] Language server listening on random port at 58437 for HTTPS (gRPC)
        I1127 23:32:09.338774      67 server.go:1336] Language server listening on random port at 58438 for HTTP
        """
        XCTAssertEqual(AntigravityLanguageServer.httpPort(inLog: log), 58438)
    }

    func testDiscoversPortsOnlyForRunningProcesses() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("antigravity-ls-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let logs = root.appendingPathComponent("profile/antigravity-acp/log", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        func writeLog(pid: Int32, port: Int, age: TimeInterval) throws {
            let url = logs.appendingPathComponent("acp-server-20261127_000000-\(pid).log")
            try "x] Language server listening on random port at \(port) for HTTP\n"
                .write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-age)],
                ofItemAtPath: url.path
            )
        }
        try writeLog(pid: 100, port: 5001, age: 300)
        try writeLog(pid: 200, port: 5002, age: 10)
        try writeLog(pid: 300, port: 5003, age: 1)

        let server = AntigravityLanguageServer(profilesURL: root) { $0 != 300 }
        XCTAssertEqual(server.discoverPorts(), [5002, 5001])
    }
}
