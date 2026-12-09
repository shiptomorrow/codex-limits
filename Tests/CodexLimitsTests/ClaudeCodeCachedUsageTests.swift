import XCTest
@testable import CodexLimits

final class ClaudeCodeCachedUsageTests: XCTestCase {
    private func config(cacheAccount: String, signedInAccount: String) -> Data {
        Data("""
        {
          "oauthAccount": { "accountUuid": "\(signedInAccount)" },
          "cachedUsageUtilization": {
            "fetchedAtMs": 1792005751302,
            "accountUuid": "\(cacheAccount)",
            "utilization": {
              "five_hour": { "utilization": 58, "resets_at": "2026-10-14T20:10:00.137069+00:00" },
              "seven_day": { "utilization": 10, "resets_at": "2026-10-21T04:00:00.137094+00:00" }
            }
          }
        }
        """.utf8)
    }

    func testReadsCacheForSignedInAccount() throws {
        let cached = try XCTUnwrap(ClaudeClient.cachedUsage(
            fromClaudeCodeConfig: config(cacheAccount: "a", signedInAccount: "a"),
            planType: "claude_max_20x"
        ))

        XCTAssertEqual(cached.fetchedAt, Date(timeIntervalSince1970: 1_792_005_751.302))
        XCTAssertEqual(cached.snapshot.mainLimit.window.remainingPercent, 42)
        XCTAssertEqual(cached.snapshot.planType, "claude_max_20x")
    }

    func testIgnoresCacheFromAnotherAccount() {
        XCTAssertNil(ClaudeClient.cachedUsage(
            fromClaudeCodeConfig: config(cacheAccount: "a", signedInAccount: "b"),
            planType: nil
        ))
    }

    func testKeepsWholeAndPreciseReadingsSeparately() throws {
        let data = Data("""
        {
          "oauthAccount": { "accountUuid": "a" },
          "cachedUsageUtilization": {
            "fetchedAtMs": 1792005751302,
            "accountUuid": "a",
            "utilization": {
              "seven_day": {
                "utilization": 93,
                "utilization_precise": 92.1,
                "resets_at": "2026-12-09T04:00:00.425267+00:00"
              },
              "limits": [{
                "kind": "weekly_scoped",
                "group": "weekly",
                "percent": 40,
                "percent_precise": 39.6,
                "resets_at": "2026-12-09T04:00:00.239645+00:00",
                "scope": { "model": { "id": null, "display_name": "Fable" } }
              }]
            }
          }
        }
        """.utf8)
        let snapshot = try XCTUnwrap(ClaudeClient.cachedUsage(
            fromClaudeCodeConfig: data,
            planType: nil
        )).snapshot

        let main = snapshot.mainLimit.window
        XCTAssertEqual(main.remainingPercent, 7)
        XCTAssertEqual(try XCTUnwrap(main.preciseRemainingPercent), 7.9, accuracy: 0.001)
        let fable = try XCTUnwrap(snapshot.otherLimits.first).window
        XCTAssertEqual(fable.remainingPercent, 60)
        XCTAssertEqual(try XCTUnwrap(fable.preciseRemainingPercent), 60.4, accuracy: 0.001)
    }

    func testWholeNumberOnlyReadingHasNoPreciseValue() throws {
        let cached = try XCTUnwrap(ClaudeClient.cachedUsage(
            fromClaudeCodeConfig: config(cacheAccount: "a", signedInAccount: "a"),
            planType: nil
        ))
        XCTAssertNil(cached.snapshot.mainLimit.window.preciseRemainingPercent)
    }

    func testUsageResponseReadsPreciseFiveHourAndLegacyModelReadings() throws {
        let data = Data("""
        {
          "five_hour": {
            "utilization": 13,
            "utilization_precise": 12.4,
            "resets_at": "2026-12-09T08:00:00.1+00:00"
          },
          "seven_day": {
            "utilization": 41,
            "utilization_precise": 40.2,
            "resets_at": "2026-12-14T04:00:00.1+00:00"
          },
          "seven_day_opus": {
            "utilization": 5,
            "utilization_precise": 4.5,
            "resets_at": "2026-12-14T04:00:00.1+00:00"
          }
        }
        """.utf8)
        let snapshot = try ClaudeClient.decode(data, planType: nil, fetchedAt: Date())

        // The weekly window has less left, so it is the main limit.
        XCTAssertEqual(snapshot.mainLimit.window.remainingPercent, 59)
        XCTAssertEqual(try XCTUnwrap(snapshot.mainLimit.window.preciseRemainingPercent), 59.8, accuracy: 0.001)
        let fiveHour = try XCTUnwrap(snapshot.otherLimits.first { $0.name == "5-hour window" }).window
        XCTAssertEqual(fiveHour.remainingPercent, 87)
        XCTAssertEqual(try XCTUnwrap(fiveHour.preciseRemainingPercent), 87.6, accuracy: 0.001)
        let opus = try XCTUnwrap(snapshot.otherLimits.first { $0.name == "Opus weekly" }).window
        XCTAssertEqual(try XCTUnwrap(opus.preciseRemainingPercent), 95.5, accuracy: 0.001)
    }

    func testIgnoresPreciseReadingFarFromWholeNumber() throws {
        let data = Data("""
        {
          "seven_day": {
            "utilization": 93,
            "utilization_precise": 0.921,
            "resets_at": "2026-12-14T04:00:00.1+00:00"
          }
        }
        """.utf8)
        let window = try ClaudeClient.decode(data, planType: nil, fetchedAt: Date()).mainLimit.window

        XCTAssertEqual(window.remainingPercent, 7)
        XCTAssertNil(window.preciseRemainingPercent)
    }
}
