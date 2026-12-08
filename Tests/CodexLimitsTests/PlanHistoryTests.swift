import XCTest
@testable import CodexLimits

final class PlanHistoryTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlanHistoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    @MainActor
    func testRecordsFirstSeenThenOnlyChanges() throws {
        let url = directory.appendingPathComponent("PlanHistory.json")
        let history = PlanHistory(fileURL: url)
        let ultra = PlanIdentity(id: "g1-ultra-tier", name: "Google AI Ultra")

        XCTAssertTrue(history.record(ultra, at: Date(timeIntervalSince1970: 100)))
        XCTAssertFalse(history.record(ultra, at: Date(timeIntervalSince1970: 200)))
        XCTAssertFalse(history.record(
            PlanIdentity(id: "g1-ultra-tier", name: "Renamed Ultra"),
            at: Date(timeIntervalSince1970: 250)
        ))
        XCTAssertTrue(history.record(
            PlanIdentity(id: "g1-pro-tier", name: "Google AI Pro"),
            at: Date(timeIntervalSince1970: 300)
        ))

        let reloaded = PlanHistory(fileURL: url)
        XCTAssertEqual(reloaded.changes.map(\.kind), [.firstSeen, .changed])
        XCTAssertEqual(reloaded.changes.map(\.planID), ["g1-ultra-tier", "g1-pro-tier"])
    }

    @MainActor
    func testKeepsManualEntriesAndMatchesTheirPlanID() throws {
        let url = directory.appendingPathComponent("PlanHistory.json")
        try Data(#"""
        {
          "version": 1,
          "changes": [
            { "date": "2026-11-30T00:31:00Z", "planID": "g1-ultra-tier", "planName": "$200 plan", "kind": "manual" },
            { "date": "2026-11-24T18:31:00Z", "planName": "$20 plan", "kind": "manual", "note": "Purchase time" }
          ]
        }
        """#.utf8).write(to: url)

        let history = PlanHistory(fileURL: url)
        XCTAssertEqual(history.changes.map(\.planName), ["$20 plan", "$200 plan"])
        XCTAssertFalse(history.record(
            PlanIdentity(id: "g1-ultra-tier", name: "Google AI Ultra"),
            at: Date()
        ))
        XCTAssertEqual(PlanHistory(fileURL: url).changes.count, 2)
    }

    @MainActor
    func testIgnoresReadingsOlderThanTheLatestEntry() throws {
        let url = directory.appendingPathComponent("PlanHistory.json")
        let history = PlanHistory(fileURL: url)
        XCTAssertTrue(history.record(
            PlanIdentity(id: "claude_max_20x", name: "Claude Max 20×"),
            at: Date(timeIntervalSince1970: 500)
        ))
        let older = PlanIdentity(id: "claude_max_5x", name: "Claude Max 5×")
        XCTAssertFalse(history.record(older, at: Date(timeIntervalSince1970: 400)))
        XCTAssertFalse(history.record(older, at: Date(timeIntervalSince1970: 450)))
        XCTAssertEqual(PlanHistory(fileURL: url).changes.count, 1)
    }

    func testClaudePlanPrefersSpecificMaxSize() {
        XCTAssertEqual(
            ClaudeAccountOption.planType(rateLimitTier: "default_claude_max_20x", organizationType: "claude_max"),
            "claude_max_20x"
        )
        XCTAssertEqual(
            ClaudeAccountOption.planType(rateLimitTier: "claude_max_20x_v2", organizationType: "claude_max"),
            "claude_max_20x"
        )
        XCTAssertEqual(
            ClaudeAccountOption.preferredPlanType(config: "claude_max", credentials: "claude_max_20x"),
            "claude_max_20x"
        )
        XCTAssertEqual(
            ClaudeAccountOption.preferredPlanType(config: "claude_max_20x", credentials: "claude_max_5x"),
            "claude_max_20x"
        )
        XCTAssertEqual(
            ClaudeAccountOption.preferredPlanType(config: nil, credentials: "claude_max_5x"),
            "claude_max_5x"
        )
    }

    @MainActor
    func testLeavesUnreadableFileAlone() throws {
        let url = directory.appendingPathComponent("PlanHistory.json")
        try Data("not json".utf8).write(to: url)

        let history = PlanHistory(fileURL: url)
        XCTAssertFalse(history.record(PlanIdentity(id: "claude_max_20x", name: "Claude Max 20×"), at: Date()))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "not json")
    }

    @MainActor
    func testDecodesAntigravityUserTier() throws {
        let data = Data(#"""
        {
          "userStatus": {
            "planStatus": { "planInfo": { "teamsTier": "TEAMS_TIER_PRO", "planName": "Pro" } },
            "userTier": {
              "id": "g1-ultra-tier",
              "name": "Google AI Ultra",
              "description": "Google AI Ultra"
            }
          }
        }
        """#.utf8)
        XCTAssertEqual(
            try AntigravityLanguageServer.decodeUserTier(data),
            PlanIdentity(id: "g1-ultra-tier", name: "Google AI Ultra")
        )
        XCTAssertNil(try AntigravityLanguageServer.decodeUserTier(Data(#"{"userStatus":{}}"#.utf8)))
    }

    @MainActor
    func testSnapshotPlanNameWinsOverMappedPlanType() {
        let window = UsageWindow(
            remainingPercent: 50,
            resetsAt: Date(timeIntervalSince1970: 1_000),
            durationMinutes: 300,
            hasResetTime: true
        )
        let snapshot = UsageSnapshot(
            mainLimit: LimitReading(limitId: "antigravity", name: "Antigravity", window: window),
            otherLimits: [],
            tokenHistory: [],
            emergencyResetCount: 0,
            nextEmergencyResetExpiration: nil,
            fetchedAt: Date(timeIntervalSince1970: 0),
            planType: nil
        ).withPlan(PlanIdentity(id: "g1-ultra-tier", name: "Google AI Ultra"))

        XCTAssertEqual(snapshot.subscriptionName, "Google AI Ultra")
        XCTAssertEqual(snapshot.planIdentity, PlanIdentity(id: "g1-ultra-tier", name: "Google AI Ultra"))
        XCTAssertEqual(snapshot.refetched(at: Date()).planName, "Google AI Ultra")
    }
}
