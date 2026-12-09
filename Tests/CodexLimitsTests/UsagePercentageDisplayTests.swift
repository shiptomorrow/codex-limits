import XCTest
@testable import CodexLimits

final class UsagePercentageDisplayTests: XCTestCase {
    func testDisplaysRemainingPercentageByDefault() {
        XCTAssertEqual(
            UsagePercentageDisplay.value(remainingPercent: 73, showsUsed: false),
            73
        )
    }

    func testCanDisplayUsedPercentage() {
        XCTAssertEqual(
            UsagePercentageDisplay.value(remainingPercent: 73, showsUsed: true),
            27
        )
    }

    func testClampsPercentageBeforeConverting() {
        XCTAssertEqual(
            UsagePercentageDisplay.value(remainingPercent: 105, showsUsed: true),
            0
        )
        XCTAssertEqual(
            UsagePercentageDisplay.value(remainingPercent: -5, showsUsed: false),
            0
        )
    }

    func testMenuBarShowsDecimalOnlyBelowTenPercent() {
        func text(_ remaining: Double, precise: Double?, showsUsed: Bool = false) -> String {
            UsagePercentageDisplay.menuBarText(
                for: UsageWindow(
                    remainingPercent: remaining,
                    preciseRemainingPercent: precise,
                    resetsAt: Date(timeIntervalSince1970: 0),
                    durationMinutes: 10_080
                ),
                showsUsed: showsUsed
            )
        }

        XCTAssertEqual(text(7, precise: 7.9), "7.9%")
        XCTAssertEqual(text(60, precise: 60.4), "60%")
        XCTAssertEqual(text(7, precise: nil), "7%")
        XCTAssertEqual(text(95, precise: 95.6, showsUsed: true), "4.4%")
        XCTAssertEqual(text(0, precise: 0), "0%")
        XCTAssertEqual(text(100, precise: 100, showsUsed: true), "0%")
        // Decided on the printed value, so this never reads "10.0%".
        XCTAssertEqual(text(10, precise: 9.95), "10%")
    }

    func testPopoverShowsDecimalExceptAtZeroAndHundred() {
        func text(_ precise: Double?, whole: Double = 50, showsUsed: Bool = false) -> String {
            UsagePercentageDisplay.text(
                for: UsageWindow(
                    remainingPercent: whole,
                    preciseRemainingPercent: precise,
                    resetsAt: Date(timeIntervalSince1970: 0),
                    durationMinutes: 10_080
                ),
                showsUsed: showsUsed
            )
        }

        XCTAssertEqual(text(60.4), "60.4")
        XCTAssertEqual(text(92), "92.0")
        XCTAssertEqual(text(7.9), "7.9")
        XCTAssertEqual(text(0), "0")
        XCTAssertEqual(text(100), "100")
        XCTAssertEqual(text(100, showsUsed: true), "0")
        XCTAssertEqual(text(0, showsUsed: true), "100")
        XCTAssertEqual(text(99.96), "100")
        XCTAssertEqual(text(nil, whole: 42), "42")
    }

    func testPreciseReadingSurvivesSaving() throws {
        let window = UsageWindow(
            remainingPercent: 7,
            preciseRemainingPercent: 7.9,
            resetsAt: Date(timeIntervalSince1970: 1_000),
            durationMinutes: 10_080
        )
        let decoded = try JSONDecoder().decode(
            UsageWindow.self,
            from: JSONEncoder().encode(window)
        )
        XCTAssertEqual(decoded, window)
    }

    func testWindowSavedBeforePreciseReadingsStillLoads() throws {
        let data = Data("""
        { "remainingPercent": 7, "resetsAt": 0, "durationMinutes": 10080 }
        """.utf8)
        let decoded = try JSONDecoder().decode(UsageWindow.self, from: data)
        XCTAssertEqual(decoded.remainingPercent, 7)
        XCTAssertNil(decoded.preciseRemainingPercent)
        XCTAssertEqual(decoded.displayRemainingPercent, 7)
    }
}

final class BurnDownHoverSegmentTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)
    private let end = Date(timeIntervalSince1970: 2_000)

    func testActualUsageSnapsToLastSample() {
        let hoveredDate = Date(timeIntervalSince1970: 1_750)
        let value = makeSegment(isStep: true)
            .hoverValue(at: hoveredDate)

        XCTAssertEqual(value.date, hoveredDate)
        XCTAssertEqual(value.labelDate, start)
        XCTAssertEqual(value.percent, 20)
    }

    func testActualUsageUsesNewSampleAtEndpoint() {
        let value = makeSegment(isStep: true).hoverValue(at: end)

        XCTAssertEqual(value.date, end)
        XCTAssertEqual(value.labelDate, end)
        XCTAssertEqual(value.percent, 40)
    }

    func testProjectionKeepsEstimatedPointerTime() {
        let hoveredDate = Date(timeIntervalSince1970: 1_750)
        let value = makeSegment(isStep: false).hoverValue(at: hoveredDate)

        XCTAssertEqual(value.date, hoveredDate)
        XCTAssertEqual(value.labelDate, hoveredDate)
        XCTAssertEqual(value.percent, 35, accuracy: 0.001)
    }

    private func makeSegment(isStep: Bool) -> BurnDownHoverSegment {
        BurnDownHoverSegment(
            startDate: start,
            endDate: end,
            startPercent: 20,
            endPercent: 40,
            color: .blue,
            lastValueChangeDate: start,
            isStep: isStep
        )
    }
}
