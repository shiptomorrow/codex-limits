import AppKit
import Charts
import ServiceManagement
import SwiftUI

// The macOS 27 SDK turns `@State` into a macro whose plugin ships only with Xcode.
// Referring to the property wrapper through a typealias keeps Command Line Tools builds working.
typealias ViewState<Value> = SwiftUI.State<Value>

struct MenuContentView: View {
    @ObservedObject var monitor: UsageMonitor
    var openSettingsAction: (() -> Void)?
    @AppStorage(UsageMonitor.safetyBufferKey) private var safetyBuffer = 3.0
    @AppStorage(UsageMonitor.factorInPausesKey) private var factorInPauses = false
    @AppStorage(UsageMonitor.showPreviousWeeklyWindowKey) private var showPreviousWeeklyWindow = true
    @AppStorage(UsagePercentageDisplay.showsUsedKey) private var showsUsedPercentage = false
    @AppStorage(EstimatedRuntimeChartPreferences.reversesYAxisKey) private var reversesEstimatedRuntimeChart = true
    @AppStorage(OtherLimitPreferences.hideCodex53SparkKey) private var hideCodex53Spark = true
    @Environment(\.openSettings) private var openSettings
    @ViewState private var chartMode: ChartMode = .usage
    @ViewState private var usageWindowOffset = 0
    @ObservedObject private var claudeAccounts = ClaudeAccountStore.shared
    @ObservedObject private var sources = UsageSourcesStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Outside the dashboard so an account or service that can't be read can still be switched away from.
            if sources.enabledOptions.count > 1 {
                UsageSourceSegmentedControl(
                    selection: UsageSourceSelection(monitor: monitor),
                    options: sources.enabledOptions
                )
                .accessibilityLabel("Usage source")
            }
            Group {
                if let snapshot = monitor.snapshot, let forecast = monitor.forecast {
                    dashboard(snapshot: snapshot, forecast: forecast)
                } else {
                    emptyState
                }
            }
        }
        .frame(width: 420)
        .padding(16)
        // The app delegate swaps the monitor in place when switching, so the popover keeps its layout.
        .task(id: ObjectIdentifier(monitor)) {
            usageWindowOffset = 0
            await claudeAccounts.reload()
            await monitor.refresh()
        }
        .environment(\.locale, Locale(identifier: "en_US"))
    }

    private func dashboard(snapshot: UsageSnapshot, forecast: Forecast) -> some View {
        let visibleOtherLimits = OtherLimitPreferences.visibleLimits(
            from: snapshot.otherLimits,
            hideCodex53Spark: hideCodex53Spark
        )
        let historicalWindows = monitor.historicalUsageWindows
        let selectedHistoricalWindow = usageWindowOffset > 0
            && historicalWindows.indices.contains(usageWindowOffset - 1)
            ? historicalWindows[usageWindowOffset - 1]
            : nil

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 2.5) {
                    Text(percentText(snapshot.mainLimit.window))
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    Text(showsUsedPercentage ? "% used" : "% remaining")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        Text(weeklyPaceValueText)
                            .font(.system(size: 34, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                        Text("h")
                            .font(.system(size: 20))
                            .foregroundStyle(.primary)
                    }
                    Text("/ week pace")
                        .foregroundStyle(.secondary)
                }
                .overlay(alignment: .topTrailing) {
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        Text(usingPaceValueText)
                            .font(.system(size: 20))
                            .foregroundStyle(.primary)
                            .monospacedDigit()
                        Text("h")
                            .font(.system(size: 15))
                            .foregroundStyle(.primary)
                        Text(" used / day")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                        .offset(y: 44)
                }
                .help(
                    "Weekly pace estimates the active hours supported by the allowance. "
                        + "Used per day ignores days under five minutes and averages the last two "
                        + "completed 7 AM–7 AM days until today exceeds the most recent usable day, "
                        + "then it uses today alone."
                )
                Button {
                    Task { await monitor.refresh() }
                } label: {
                    if monitor.isProcessing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(monitor.isProcessing)
                .help(monitor.isAnalyzingActivity ? "Recalculating pace…" : "Refresh usage")
                .accessibilityLabel(monitor.isAnalyzingActivity ? "Recalculating pace" : "Refresh usage")
            }

            HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(statusTitle(forecast.status))
                        .font(.headline)
                        .foregroundStyle(statusColor(forecast.status))
                    statusMessage(snapshot: snapshot, forecast: forecast)
                        .fixedSize(horizontal: false, vertical: true)
                    projectedUsageText
                }
                Spacer(minLength: 0)
                if !monitor.availableLimitWindows.isEmpty {
                    // Both windows stay listed; one without data is greyed out
                    // and the shown limit falls back to the other.
                    LimitWindowSegmentedControl(
                        selection: monitor.displayedLimitWindow,
                        enabledWindows: Set(monitor.availableLimitWindows)
                    ) { window in
                        usageWindowOffset = 0
                        monitor.selectLimitWindow(window)
                    }
                    .fixedSize()
                    // Hang into the stack spacing so the chart controls below stay close.
                    .padding(.bottom, -6)
                    .help("Choose which usage limit to show")
                    .accessibilityLabel("Usage limit")
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Spacer()
                    if chartMode == .usage {
                        Button {
                            usageWindowOffset = min(
                                usageWindowOffset + 1,
                                historicalWindows.count
                            )
                        } label: {
                            Image(systemName: "arrow.left")
                        }
                        .controlSize(.small)
                        .disabled(usageWindowOffset >= historicalWindows.count)
                        .help("Show older usage window")
                        .accessibilityLabel("Show older usage window")
                    }
                    if chartMode == .usage, usageWindowOffset > 0 {
                        Button {
                            usageWindowOffset = max(usageWindowOffset - 1, 0)
                        } label: {
                            HStack(spacing: 3) {
                                Text("Back")
                                Image(systemName: "arrow.right")
                            }
                        }
                        .controlSize(.small)
                        .help("Show newer usage window")
                        .accessibilityLabel("Show newer usage window")
                    } else {
                        Button {
                            chartMode = chartMode == .usage ? .weeklyPace : .usage
                        } label: {
                            HStack(spacing: 3) {
                                Image(
                                    systemName: chartMode == .usage
                                        ? "clock.arrow.trianglehead.counterclockwise.rotate.90"
                                        : "percent"
                                )
                                Text(chartMode == .usage ? "Hours / week" : "Usage")
                            }
                        }
                        .controlSize(.small)
                        .help(
                            chartMode == .usage
                                ? "Show estimated hours per week pace"
                                : "Show usage forecast"
                        )
                        .accessibilityLabel(
                            chartMode == .usage
                                ? "Show hours per week pace graph"
                                : "Show usage forecast graph"
                        )
                    }
                }

                if chartMode == .usage {
                    if let previous = selectedHistoricalWindow {
                        BurnDownChart(
                            window: previous.window,
                            samples: previous.samples,
                            tokenHistory: snapshot.tokenHistory,
                            fetchedAt: previous.fetchedAt,
                            forecast: nil,
                            safetyBuffer: safetyBuffer,
                            showsUsedPercentage: showsUsedPercentage,
                            activity: monitor.activityIntervals
                        )
                    } else {
                        BurnDownChart(
                            window: snapshot.mainLimit.window,
                            samples: monitor.currentWindowSamples,
                            tokenHistory: snapshot.tokenHistory,
                            fetchedAt: snapshot.fetchedAt,
                            forecast: forecast,
                            safetyBuffer: safetyBuffer,
                            showsUsedPercentage: showsUsedPercentage,
                            activity: monitor.activityIntervals
                        )
                    }
                } else if let weeklyWindow = weeklyWindow(in: snapshot) {
                    WeeklyPaceChart(
                        window: weeklyWindow,
                        points: monitor.weeklyPacePoints,
                        fetchedAt: snapshot.fetchedAt,
                        factorInPauses: factorInPauses,
                        showsPreviousWindow: showPreviousWeeklyWindow,
                        reversesYAxis: reversesEstimatedRuntimeChart,
                        providerName: monitor.provider.displayName
                    )
                }
            }

            TimelineView(.periodic(from: .now, by: 60)) { context in
                HStack(alignment: .top, spacing: 24) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Text("Usage remaining")
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            if let usageRemaining = estimatedUsageRemainingText(
                                window: weeklyWindow(in: snapshot)
                            ) {
                                HStack(spacing: 1.5) {
                                    Text("~")
                                    Text(usageRemaining)
                                }
                                .monospacedDigit()
                            } else {
                                Text("—")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .help("Estimated active \(monitor.provider.displayName) hours supported by the remaining allowance at the current weekly pace")
                        HStack(spacing: 6) {
                            Text("Suggested pace")
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Text(paceText(window: weeklyWindow(in: snapshot), now: context.date))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Text("Oldest reset expires in")
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            if let expiration = snapshot.nextEmergencyResetExpiration {
                                Text(countdownText(until: expiration, now: context.date))
                                    .lineLimit(1)
                            } else {
                                Text("—")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        HStack(spacing: 6) {
                            Text("Reset in")
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                            if snapshot.mainLimit.window.hasResetTime {
                                Text(countdownText(
                                    until: snapshot.mainLimit.window.resetsAt,
                                    now: context.date
                                ))
                                .lineLimit(1)
                            } else {
                                Text("—")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.callout)
            }

            if !visibleOtherLimits.isEmpty {
                Divider()
                Text("Other limits")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(visibleOtherLimits) { limit in
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        HStack {
                            Text(limit.name)
                                .lineLimit(1)
                            Spacer()
                            Text("\(percentText(limit.window))%")
                                .monospacedDigit()
                            if limit.window.hasResetTime {
                                Text(countdownText(until: limit.window.resetsAt, now: context.date))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(.caption)
                    }
                }
            }

            ForEach(
                [
                    monitor.errorMessage,
                    monitor.activityErrorMessage,
                    monitor.remoteActivityErrorMessage
                ].compactMap { $0 },
                id: \.self
            ) { error in
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            HStack {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(updatedText(
                        monitor.lastUsageChangeAt ?? snapshot.fetchedAt,
                        now: context.date
                    ))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                if let subscriptionName = snapshot.subscriptionName {
                    Text(subscriptionName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 3)
                        .padding(.vertical, 0.5)
                        .background(
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .stroke(.secondary.opacity(0.4), lineWidth: 1)
                        }
                        .fixedSize()
                        .help(planHelpText())
                        .padding(.trailing, 1.5)
                }
                Button {
                    if let openSettingsAction {
                        openSettingsAction()
                    } else {
                        openSettings()
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        NSApp.windows.first {
                            $0.isVisible && $0.styleMask.contains(.titled)
                        }?.orderFrontRegardless()
                    }
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help("Settings")
                .accessibilityLabel("Settings")
                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private var weeklyPaceValueText: String {
        guard let hours = monitor.weeklyPaceHours else {
            return "—"
        }
        let digits = hours < 10 ? 1 : 0
        return hours.formatted(.number.precision(.fractionLength(digits)))
    }

    private var usingPaceValueText: String {
        guard let hoursPerDay = monitor.dailyRuntimeHours else {
            return "—"
        }
        return oneDecimal(hoursPerDay)
    }

    private func estimatedUsageRemainingText(window: UsageWindow?) -> String? {
        guard let window,
              let hours = DailyRuntimeCalculator.estimatedUsageHoursRemaining(
            weeklyPaceHours: monitor.weeklyPaceHours,
            remainingPercent: window.remainingPercent
        ) else {
            return nil
        }
        return "\(oneDecimal(hours))h"
    }

    private func weeklyWindow(in snapshot: UsageSnapshot) -> UsageWindow? {
        ([snapshot.mainLimit] + snapshot.otherLimits)
            .first {
                $0.limitId == snapshot.mainLimit.limitId && $0.window.durationMinutes == 10_080
            }?
            .window
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            if monitor.isProcessing {
                ProgressView()
                Text(monitor.isAnalyzingActivity ? "Recalculating pace…" : "Reading \(monitor.provider.displayName) usage…")
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "exclamationmark.triangle")
                    .font(.title2)
                Text(monitor.errorMessage ?? "\(monitor.provider.displayName) usage is not available.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Button("Try Again") {
                    Task { await monitor.refresh() }
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 150)
    }

    private func statusTitle(_ status: PaceStatus) -> String {
        switch status {
        case .slowDown: "Slow down"
        case .onTrack: "On track"
        case .roomToUseMore: "Room to use more"
        }
    }

    private func statusColor(_ status: PaceStatus) -> Color {
        switch status {
        case .slowDown: .red
        case .onTrack: .green
        case .roomToUseMore: .blue
        }
    }

    private func statusMessage(snapshot: UsageSnapshot, forecast: Forecast) -> Text {
        switch forecast.status {
        case .slowDown:
            let window = snapshot.mainLimit.window
            let timeLeft = window.resetsAt.timeIntervalSince(snapshot.fetchedAt)
            let timeToEmpty = window.remainingPercent / max(forecast.currentPercentPerDay, 0.01) * 86_400
            let early = max(timeLeft - timeToEmpty, 0)
            return early > 0
                ? Text("At this pace, your limit may run out ").foregroundColor(.secondary)
                    + Text("\(durationText(early)) early").fontWeight(.semibold).foregroundColor(.secondary)
                    + Text(".").foregroundColor(.secondary)
                : Text("Your current pace is too close to the limit.").foregroundColor(.secondary)
        case .onTrack:
            if showsUsedPercentage {
                let expectedUsed = displayedPercent(forecast.expectedRemainingAtReset)
                return Text("You’re on track to use ").foregroundColor(.secondary)
                    + Text("\(Int(expectedUsed.rounded()))%").fontWeight(.semibold).foregroundColor(.secondary)
                    + Text(" by reset.").foregroundColor(.secondary)
            }
            return Text("You’re on track to have ").foregroundColor(.secondary)
                + Text("\(Int(forecast.expectedRemainingAtReset.rounded()))% left").fontWeight(.semibold).foregroundColor(.secondary)
                + Text(" at reset.").foregroundColor(.secondary)
        case .roomToUseMore:
            let room = max(forecast.expectedRemainingAtReset - safetyBuffer, 0)
            return Text("You can use about ").foregroundColor(.secondary)
                + Text("\(Int(room.rounded()))% more").fontWeight(.semibold).foregroundColor(.secondary)
                + Text(" before the reset.").foregroundColor(.secondary)
        }
    }

    private var projectedUsageText: Text {
        guard let weeklyPaceHours = monitor.weeklyPaceHours,
              weeklyPaceHours > 0,
              let dailyRuntimeHours = monitor.dailyRuntimeHours else {
            return Text("")
        }
        let multiple = dailyRuntimeHours * 7 / weeklyPaceHours
        guard multiple.isFinite else { return Text("") }
        let value = if multiple < 1 {
            multiple.formatted(
                .number
                    .precision(.fractionLength(0...2))
                    .locale(Locale(identifier: "en_US"))
            )
        } else {
            multiple.formatted(
                .number
                    .precision(.fractionLength(1))
                    .locale(Locale(identifier: "en_US"))
            )
        }
        return Text("Projected weekly usage is ").foregroundColor(.secondary)
            + Text("\(value)x").fontWeight(.semibold).foregroundColor(.secondary)
            + Text(" your limit.").foregroundColor(.secondary)
    }

    /// Hours per day are budgeted from the weekly allowance, whichever limit is shown.
    private func paceText(window: UsageWindow?, now: Date) -> String {
        guard let window,
              let recommendedHoursPerDay = DailyRuntimeCalculator.suggestedDailyUsageHours(
            weeklyPaceHours: monitor.weeklyPaceHours,
            remainingPercent: window.remainingPercent,
            safetyBuffer: safetyBuffer,
            resetsAt: window.resetsAt,
            now: now
        ) else {
            return "— hr / day"
        }
        if recommendedHoursPerDay < 1 {
            let recommendedMinutesPerDay = Int((recommendedHoursPerDay * 60).rounded())
            return "\(recommendedMinutesPerDay) min / day"
        }
        return "\(oneDecimal(recommendedHoursPerDay)) hr / day"
    }

    private func countdownText(until date: Date, now: Date) -> String {
        let totalMinutes = Int(date.timeIntervalSince(now) / 60)
        guard totalMinutes > 0 else { return "Now" }

        let days = totalMinutes / (24 * 60)
        let hours = totalMinutes / 60 % 24
        if days > 0 { return "\(days)d \(hours)h" }

        let minutes = totalMinutes % 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    private func oneDecimal(_ value: Double) -> String {
        value.formatted(
            .number
                .precision(.fractionLength(1))
                .locale(Locale(identifier: "en_US"))
        )
    }

    private func displayedPercent(_ remainingPercent: Double) -> Double {
        UsagePercentageDisplay.value(
            remainingPercent: remainingPercent,
            showsUsed: showsUsedPercentage
        )
    }

    private func percentText(_ window: UsageWindow) -> String {
        UsagePercentageDisplay.text(for: window, showsUsed: showsUsedPercentage)
    }

    private func durationText(_ seconds: TimeInterval) -> String {
        if seconds >= 86_400 {
            let days = max(Int((seconds / 86_400).rounded()), 1)
            return "\(days) \(days == 1 ? "day" : "days")"
        }
        let hours = max(Int((seconds / 3_600).rounded()), 1)
        return "\(hours) \(hours == 1 ? "hour" : "hours")"
    }

    /// Names the service and, from the plan log, since when this plan applies.
    private func planHelpText() -> String {
        let base = "\(monitor.provider.displayName) subscription"
        guard let change = monitor.latestPlanChange,
              let plan = monitor.snapshot?.planIdentity,
              change.matches(plan) else { return base }
        let date = change.date.formatted(date: .abbreviated, time: .shortened)
        return change.kind == .firstSeen
            ? "\(base) · first seen \(date)"
            : "\(base) · since \(date)"
    }

    private func updatedText(_ date: Date, now: Date) -> String {
        let seconds = max(now.timeIntervalSince(date), 0)
        if seconds < 60 { return "Updated just now" }
        if seconds < 3_600 { return "Updated \(Int(seconds / 60)) min ago" }
        if seconds < 86_400 {
            let hours = Int(seconds / 3_600)
            if seconds < 5 * 3_600 {
                let minutes = Int(seconds / 60) % 60
                return "Updated \(hours) \(hours == 1 ? "hr" : "hrs") \(minutes) min ago"
            }
            return "Updated \(hours) \(hours == 1 ? "hr" : "hrs") ago"
        }
        let days = Int(seconds / 86_400)
        return "Updated \(days) \(days == 1 ? "day" : "days") ago"
    }
}

private enum ChartMode {
    case usage
    case weeklyPace
}

/// A native segmented control, since SwiftUI's segmented picker can't disable single segments.
private struct LimitWindowSegmentedControl: NSViewRepresentable {
    var selection: UsageLimitWindow?
    var enabledWindows: Set<UsageLimitWindow>
    var onSelect: (UsageLimitWindow) -> Void

    private let windows = UsageLimitWindow.allCases

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: windows.map(\.label),
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.selectionChanged(_:))
        )
        control.controlSize = .small
        control.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        for (index, window) in windows.enumerated() {
            control.setEnabled(enabledWindows.contains(window), forSegment: index)
        }
        control.selectedSegment = selection.flatMap(windows.firstIndex(of:)) ?? -1
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator: NSObject {
        var parent: LimitWindowSegmentedControl

        init(parent: LimitWindowSegmentedControl) {
            self.parent = parent
        }

        @objc func selectionChanged(_ control: NSSegmentedControl) {
            guard parent.windows.indices.contains(control.selectedSegment) else { return }
            parent.onSelect(parent.windows[control.selectedSegment])
        }
    }
}

private struct WeeklyPaceChart: View {
    let window: UsageWindow
    let points: [WeeklyPacePoint]
    let fetchedAt: Date
    let factorInPauses: Bool
    let showsPreviousWindow: Bool
    let reversesYAxis: Bool
    let providerName: String

    private var displayedPoints: [WeeklyPacePoint] {
        points
            .filter {
                showsPreviousWindow
                    || abs($0.windowResetsAt.timeIntervalSince(window.resetsAt)) <= 5 * 60
            }
            .sorted { $0.date < $1.date }
    }

    private var hasPreviousPoints: Bool {
        displayedPoints.contains {
            abs($0.windowResetsAt.timeIntervalSince(window.resetsAt)) > 5 * 60
        }
    }

    private var resetTransition: WeeklyPaceResetTransition? {
        guard
            let lastPrevious = displayedPoints.last(where: {
                abs($0.windowResetsAt.timeIntervalSince(window.resetsAt)) > 5 * 60
            }),
            let firstCurrent = displayedPoints.first(where: {
                abs($0.windowResetsAt.timeIntervalSince(window.resetsAt)) <= 5 * 60
            })
        else { return nil }

        return WeeklyPaceResetTransition(
            previousDate: lastPrevious.date,
            currentDate: firstCurrent.date
        )
    }

    private var timeline: WeeklyPaceCompressedTimeline {
        WeeklyPaceCompressedTimeline(
            dates: displayedPoints.map(\.date) + [fetchedAt],
            resetTransition: resetTransition
        )
    }

    private var resetPosition: Double? {
        guard let resetTransition else { return nil }
        let previous = timeline.position(for: resetTransition.previousDate)
        let current = timeline.position(for: resetTransition.currentDate)
        return (previous + current) / 2
    }

    private var maximumHours: Double {
        let maximum = displayedPoints.map(\.hoursPerWeek).max() ?? 0
        return max(ceil(maximum / 5) * 5, 10)
    }

    private var segments: [WeeklyPaceSegment] {
        zip(displayedPoints, displayedPoints.dropFirst())
            .filter {
                abs($0.0.windowResetsAt.timeIntervalSince($0.1.windowResetsAt)) <= 5 * 60
            }
            .enumerated()
            .map { index, pair in
                WeeklyPaceSegment(
                    id: index,
                    start: pair.0,
                    end: pair.1,
                    isFastMode: pair.1.isFastMode,
                    fastModeProportion: pair.1.isUsageChange
                        ? pair.1.fastModeProportion
                        : (pair.1.isFastMode ? 1 : 0)
                )
            }
    }

    private var xDomain: ClosedRange<Double> {
        let nowPosition = timeline.position(for: fetchedAt)
        let end = max(nowPosition / 0.75, 60 * 60)
        return 0 ... end
    }

    private var xAxisValues: [Double] {
        let duration = xDomain.upperBound - xDomain.lowerBound
        return (0 ... 4).map {
            xDomain.lowerBound + Double($0) * duration / 4
        }
    }

    private var hoverSpans: [WeeklyPaceHoverSpan] {
        segments.map { segment in
            WeeklyPaceHoverSpan(
                startPosition: timeline.position(for: segment.start.date),
                endPosition: timeline.position(for: segment.end.date),
                date: segment.start.date,
                endDate: segment.end.date,
                hoursPerWeek: segment.start.hoursPerWeek,
                isFastMode: segment.isFastMode
            )
        }
    }

    private var latestOverlayValue: LatestWeeklyPaceValue? {
        displayedPoints.last.map {
            LatestWeeklyPaceValue(
                position: timeline.position(for: $0.date),
                hoursPerWeek: $0.hoursPerWeek
            )
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                ChartLegendItem(
                    label: factorInPauses
                        ? "Estimated usage hours / week"
                        : "Estimated runtime / week",
                    color: .purple
                )
                if displayedPoints.contains(where: { $0.fastModeProportion > 0 }) {
                    ChartLegendItem(label: "Fast mode (2×)", color: .orange)
                }
            }

            if displayedPoints.isEmpty {
                ContentUnavailableView(
                    "Not enough pace data",
                    systemImage: "chart.xyaxis.line",
                    description: Text("Use \(providerName) while this app records weekly usage history.")
                )
                .frame(height: 190)
            } else {
                Chart {
                    RuleMark(x: .value("Now", timeline.position(for: fetchedAt)))
                        .foregroundStyle(Color.secondary.opacity(0.35))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))

                    if showsPreviousWindow, let resetPosition {
                        RuleMark(x: .value("Weekly reset label", resetPosition))
                            .foregroundStyle(.clear)
                            .annotation(position: .top, spacing: 4) {
                                Text("Reset")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .offset(y: 10)
                            }
                    }

                    if let latest = displayedPoints.last {
                        PointMark(
                            x: .value("Latest", timeline.position(for: latest.date)),
                            y: .value("Latest pace", latest.hoursPerWeek)
                        )
                        .foregroundStyle(latest.isFastMode ? Color.orange : Color.purple)
                        .symbolSize(28)
                    }
                }
                .chartXScale(domain: xDomain)
                .chartYScale(domain: reversesYAxis ? [maximumHours, 0] : [0, maximumHours])
                .chartXAxis {
                    AxisMarks(values: xAxisValues) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                            .foregroundStyle(Color.secondary.opacity(0.2))
                        AxisTick(length: 3).foregroundStyle(Color.secondary)
                        AxisValueLabel {
                            if let position = value.as(Double.self) {
                                let date = timeline.date(at: position)
                                if timeline.realDuration <= 24 * 60 * 60 {
                                    Text(date, format: .dateTime.hour().minute())
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .offset(x: position == xDomain.lowerBound ? 8 : position == xDomain.upperBound ? -8 : 0)
                                } else {
                                    Text(date, format: .dateTime.weekday(.abbreviated))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .offset(x: position == xDomain.lowerBound ? 8 : position == xDomain.upperBound ? -8 : 0)
                                }
                            }
                        }
                        .foregroundStyle(Color.secondary)
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                            .foregroundStyle(Color.secondary.opacity(0.2))
                        AxisTick(length: 3).foregroundStyle(Color.secondary)
                        AxisValueLabel {
                            if let hours = value.as(Double.self) {
                                Text("\(Int(hours.rounded()))h")
                            }
                        }
                        .foregroundStyle(Color.secondary)
                    }
                }
                .chartLegend(.hidden)
                .chartOverlay { proxy in
                    ZStack {
                        WeeklyPaceLineOverlay(
                            proxy: proxy,
                            segments: segments,
                            timeline: timeline
                        )
                        WeeklyPaceHoverOverlay(
                            proxy: proxy,
                            spans: hoverSpans,
                            maximumHours: maximumHours,
                            resetPosition: showsPreviousWindow ? resetPosition : nil,
                            latestValue: latestOverlayValue
                        )
                    }
                }
                .frame(height: 190)
                .padding(.horizontal, 8)
                .accessibilityLabel("Estimated hours per week pace")
                .accessibilityValue(latestAccessibilityValue)
            }
        }
    }

    private var latestAccessibilityValue: String {
        guard let latest = displayedPoints.last else { return "Not enough data" }
        return "Latest estimate is \(latest.hoursPerWeek.formatted(.number.precision(.fractionLength(1)))) hours per week."
    }

}

private struct WeeklyPaceHoverOverlay: View {
    let proxy: ChartProxy
    let spans: [WeeklyPaceHoverSpan]
    let maximumHours: Double
    let resetPosition: Double?
    let latestValue: LatestWeeklyPaceValue?
    @ViewState private var hoveredPace: HoveredWeeklyPace?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if
                    let resetPosition,
                    let plotFrame = proxy.plotFrame,
                    let plotX = proxy.position(forX: resetPosition)
                {
                    let plotRect = geometry[plotFrame]
                    let x = plotRect.minX + plotX

                    Path { path in
                        path.move(to: CGPoint(x: x, y: plotRect.minY + 8))
                        path.addLine(to: CGPoint(x: x, y: plotRect.maxY))
                    }
                    .stroke(
                        Color.secondary.opacity(0.75),
                        style: StrokeStyle(lineWidth: 1.5, dash: [5, 3])
                    )
                }

                if
                    let hoveredPace,
                    let plotFrame = proxy.plotFrame,
                    let plotX = proxy.position(forX: hoveredPace.position),
                    let plotY = proxy.position(forY: hoveredPace.hoursPerWeek)
                {
                    let plotRect = geometry[plotFrame]
                    let point = CGPoint(
                        x: plotRect.minX + plotX,
                        y: plotRect.minY + plotY
                    )
                    let guideStyle = StrokeStyle(lineWidth: 1, dash: [3, 3])

                    Path { path in
                        path.move(to: CGPoint(x: point.x, y: plotRect.minY))
                        path.addLine(to: CGPoint(x: point.x, y: plotRect.maxY))
                    }
                    .stroke(hoveredPace.color.opacity(0.55), style: guideStyle)

                    Path { path in
                        path.move(to: CGPoint(x: plotRect.minX, y: point.y))
                        path.addLine(to: CGPoint(x: plotRect.maxX, y: point.y))
                    }
                    .stroke(hoveredPace.color.opacity(0.55), style: guideStyle)

                    Circle()
                        .fill(hoveredPace.color)
                        .frame(width: 6, height: 6)
                        .position(point)

                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(hoveredPace.formattedHourValue)
                        Text("h")
                    }
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .weeklyPacePill()
                        .fixedSize()
                        .position(
                            x: min(max(point.x, plotRect.minX + 28), plotRect.maxX - 28),
                            y: point.y + (hoveredPace.placesLabelBelow ? 25 : -25)
                        )

                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(hoveredPace.formattedDateAndTime)
                        Text(hoveredPace.formattedDayPeriod)
                    }
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .weeklyPacePill()
                        .fixedSize()
                        .position(
                            x: min(max(point.x, plotRect.minX + 38), plotRect.maxX - 38),
                            y: min(plotRect.maxY + 11, geometry.size.height - 10)
                        )
                }

                if
                    let latestValue,
                    let plotFrame = proxy.plotFrame,
                    let plotX = proxy.position(forX: latestValue.position),
                    let plotY = proxy.position(forY: latestValue.hoursPerWeek)
                {
                    let plotRect = geometry[plotFrame]
                    let point = CGPoint(
                        x: plotRect.minX + plotX,
                        y: plotRect.minY + plotY
                    )

                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(latestValue.formattedHourValue)
                        Text("h")
                    }
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .weeklyPacePill()
                        .fixedSize()
                        .position(
                            x: min(point.x + 28, geometry.size.width - 24),
                            y: point.y
                        )
                }

                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        updateHover(phase, geometry: geometry)
                    }
            }
            .transaction { transaction in
                transaction.animation = nil
            }
        }
    }

    private func updateHover(_ phase: HoverPhase, geometry: GeometryProxy) {
        guard case let .active(location) = phase else {
            clearHover()
            return
        }
        guard let plotFrame = proxy.plotFrame else {
            clearHover()
            return
        }
        let plotRect = geometry[plotFrame]
        guard plotRect.contains(location) else {
            clearHover()
            return
        }
        let plotX = location.x - plotRect.minX
        guard let position: Double = proxy.value(atX: plotX) else {
            clearHover()
            return
        }
        guard let exactPaceIndex = spans.lastIndex(where: { $0.contains(position) }) else {
            clearHover()
            return
        }
        let exactPace = spans[exactPaceIndex]
        let sampleDate = position == exactPace.endPosition
            ? exactPace.endDate
            : exactPace.date

        guard let placesLabelBelow = stableLabelPlacement(
            for: exactPaceIndex,
            plotX: plotX,
            plotWidth: plotRect.width
        ) else {
            clearHover()
            return
        }
        hoveredPace = HoveredWeeklyPace(
            position: position,
            date: sampleDate,
            hoursPerWeek: exactPace.hoursPerWeek,
            isFastMode: exactPace.isFastMode,
            placesLabelBelow: placesLabelBelow
        )
    }

    private func clearHover() {
        hoveredPace = nil
    }

    private func labelBelowCoverage(in sampleRange: ClosedRange<Double>) -> Double? {
        var belowOverlap = 0.0
        var aboveOverlap = 0.0
        let topEdgeThreshold = maximumHours * 0.2

        for span in spans {
            let overlap = max(
                min(span.endPosition, sampleRange.upperBound)
                    - max(span.startPosition, sampleRange.lowerBound),
                0
            )
            guard overlap > 0 else { continue }

            if span.hoursPerWeek < topEdgeThreshold {
                belowOverlap += overlap
            } else {
                aboveOverlap += overlap
            }
        }

        let totalOverlap = belowOverlap + aboveOverlap
        guard totalOverlap > 0 else { return nil }
        return belowOverlap / totalOverlap
    }

    private func stableLabelPlacement(
        for spanIndex: Int,
        plotX: CGFloat,
        plotWidth: CGFloat
    ) -> Bool? {
        let minimumRunWidth: CGFloat = 16
        let naturalPlacement = placesLabelBelow(spans[spanIndex])
        var lowerIndex = spanIndex
        var upperIndex = spanIndex

        while lowerIndex > 0 {
            let previous = spans[lowerIndex - 1]
            let current = spans[lowerIndex]
            guard
                abs(previous.endPosition - current.startPosition) < 0.001,
                placesLabelBelow(previous) == naturalPlacement
            else { break }
            lowerIndex -= 1
        }

        while upperIndex + 1 < spans.count {
            let current = spans[upperIndex]
            let next = spans[upperIndex + 1]
            guard
                abs(current.endPosition - next.startPosition) < 0.001,
                placesLabelBelow(next) == naturalPlacement
            else { break }
            upperIndex += 1
        }

        guard
            let lowerX = proxy.position(forX: spans[lowerIndex].startPosition),
            let upperX = proxy.position(forX: spans[upperIndex].endPosition)
        else { return nil }

        if abs(upperX - lowerX) >= minimumRunWidth {
            return naturalPlacement
        }

        guard
            let lowerPosition: Double = proxy.value(
                atX: max(plotX - minimumRunWidth, 0)
            ),
            let upperPosition: Double = proxy.value(
                atX: min(plotX + minimumRunWidth, plotWidth)
            )
        else { return nil }

        return labelBelowCoverage(
            in: min(lowerPosition, upperPosition) ... max(lowerPosition, upperPosition)
        ).map { $0 >= 0.5 }
    }

    private func placesLabelBelow(_ span: WeeklyPaceHoverSpan) -> Bool {
        span.hoursPerWeek < maximumHours * 0.2
    }
}

private struct WeeklyPaceHoverSpan {
    let startPosition: Double
    let endPosition: Double
    let date: Date
    let endDate: Date
    let hoursPerWeek: Double
    let isFastMode: Bool

    func contains(_ position: Double) -> Bool {
        position >= startPosition && position <= endPosition
    }
}

private struct LatestWeeklyPaceValue {
    let position: Double
    let hoursPerWeek: Double

    var formattedHourValue: String {
        hoursPerWeek.formatted(
            .number.precision(.fractionLength(hoursPerWeek < 10 ? 1 : 0))
        )
    }
}

private struct HoveredWeeklyPace {
    let position: Double
    let date: Date
    let hoursPerWeek: Double
    let isFastMode: Bool
    let placesLabelBelow: Bool

    var color: Color { isFastMode ? .orange : .purple }

    var formattedHourValue: String {
        let fractionLength = hoursPerWeek < 10 ? 1 : 0
        return hoursPerWeek.formatted(
            .number.precision(.fractionLength(fractionLength))
        )
    }

    var formattedDateAndTime: String {
        formattedDate(using: "EEE h:mm")
    }

    var formattedDayPeriod: String {
        formattedDate(using: "a").lowercased()
    }

    private func formattedDate(using format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
}

private extension View {
    func weeklyPacePill() -> some View {
        padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(.regularMaterial)
                    .opacity(0.9)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.secondary.opacity(0.25), lineWidth: 0.5)
            }
    }
}

private struct WeeklyPaceSegment: Identifiable {
    let id: Int
    let start: WeeklyPacePoint
    let end: WeeklyPacePoint
    let isFastMode: Bool
    let fastModeProportion: Double
}

private struct WeeklyPaceLineOverlay: View {
    let proxy: ChartProxy
    let segments: [WeeklyPaceSegment]
    let timeline: WeeklyPaceCompressedTimeline

    var body: some View {
        GeometryReader { geometry in
            if let plotFrame = proxy.plotFrame {
                let plotRect = geometry[plotFrame]
                Canvas { context, _ in
                    context.clip(to: Path(plotRect))
                    for segment in segments {
                        guard
                            let startX = proxy.position(forX: timeline.position(for: segment.start.date)),
                            let endX = proxy.position(forX: timeline.position(for: segment.end.date)),
                            let startY = proxy.position(forY: segment.start.hoursPerWeek),
                            let endY = proxy.position(forY: segment.end.hoursPerWeek)
                        else { continue }

                        let strokes = WeeklyPaceStepStrokeCalculator.strokes(
                            start: CGPoint(x: plotRect.minX + startX, y: plotRect.minY + startY),
                            end: CGPoint(x: plotRect.minX + endX, y: plotRect.minY + endY),
                            startIsFastMode: segment.start.isFastMode,
                            endIsFastMode: segment.end.isFastMode,
                            fastModeProportion: segment.fastModeProportion
                        )
                        for stroke in strokes {
                            var path = Path()
                            guard let first = stroke.points.first else { continue }
                            path.move(to: first)
                            for point in stroke.points.dropFirst() {
                                path.addLine(to: point)
                            }
                            context.stroke(
                                path,
                                with: .color(stroke.isFastMode ? .orange : .purple),
                                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
                            )
                        }
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }
}

struct WeeklyPaceStepStroke: Equatable {
    let points: [CGPoint]
    let isFastMode: Bool
}

enum WeeklyPaceStepStrokeCalculator {
    static func strokes(
        start: CGPoint,
        end: CGPoint,
        startIsFastMode: Bool,
        endIsFastMode: Bool,
        fastModeProportion rawFastModeProportion: Double
    ) -> [WeeklyPaceStepStroke] {
        let corner = CGPoint(x: end.x, y: start.y)
        let horizontalLength = abs(corner.x - start.x)
        let verticalLength = abs(end.y - corner.y)
        let totalLength = horizontalLength + verticalLength
        guard totalLength > 0 else { return [] }
        let fastModeProportion = min(max(rawFastModeProportion, 0), 1)

        if startIsFastMode == endIsFastMode {
            let base = slice(
                from: 0,
                to: totalLength,
                isFastMode: startIsFastMode,
                start: start,
                corner: corner,
                end: end,
                horizontalLength: horizontalLength,
                totalLength: totalLength
            )
            guard !startIsFastMode, fastModeProportion > 0, horizontalLength > 0 else {
                return base.map { [$0] } ?? []
            }
            let fastLength = horizontalLength * fastModeProportion
            let fastStart = (horizontalLength - fastLength) / 2
            let fastStroke = slice(
                from: fastStart,
                to: fastStart + fastLength,
                isFastMode: true,
                start: start,
                corner: corner,
                end: end,
                horizontalLength: horizontalLength,
                totalLength: totalLength
            )
            return [base, fastStroke].compactMap { $0 }
        }

        let transitionDistance: CGFloat
        let firstIsFastMode: Bool
        if startIsFastMode {
            transitionDistance = totalLength * fastModeProportion
            firstIsFastMode = true
        } else {
            transitionDistance = totalLength * (1 - fastModeProportion)
            firstIsFastMode = false
        }
        return [
            slice(
                from: 0,
                to: transitionDistance,
                isFastMode: firstIsFastMode,
                start: start,
                corner: corner,
                end: end,
                horizontalLength: horizontalLength,
                totalLength: totalLength
            ),
            slice(
                from: transitionDistance,
                to: totalLength,
                isFastMode: !firstIsFastMode,
                start: start,
                corner: corner,
                end: end,
                horizontalLength: horizontalLength,
                totalLength: totalLength
            )
        ].compactMap { $0 }
    }

    private static func slice(
        from rawStartDistance: CGFloat,
        to rawEndDistance: CGFloat,
        isFastMode: Bool,
        start: CGPoint,
        corner: CGPoint,
        end: CGPoint,
        horizontalLength: CGFloat,
        totalLength: CGFloat
    ) -> WeeklyPaceStepStroke? {
        let startDistance = min(max(rawStartDistance, 0), totalLength)
        let endDistance = min(max(rawEndDistance, 0), totalLength)
        guard endDistance - startDistance > 0.001 else { return nil }

        var points = [point(
            at: startDistance,
            start: start,
            corner: corner,
            end: end,
            horizontalLength: horizontalLength
        )]
        if startDistance < horizontalLength, endDistance > horizontalLength {
            points.append(corner)
        }
        points.append(point(
            at: endDistance,
            start: start,
            corner: corner,
            end: end,
            horizontalLength: horizontalLength
        ))
        return WeeklyPaceStepStroke(points: points, isFastMode: isFastMode)
    }

    private static func point(
        at distance: CGFloat,
        start: CGPoint,
        corner: CGPoint,
        end: CGPoint,
        horizontalLength: CGFloat
    ) -> CGPoint {
        if distance <= horizontalLength, horizontalLength > 0 {
            let progress = distance / horizontalLength
            return CGPoint(
                x: start.x + (corner.x - start.x) * progress,
                y: start.y
            )
        }
        let verticalLength = abs(end.y - corner.y)
        guard verticalLength > 0 else { return corner }
        let progress = (distance - horizontalLength) / verticalLength
        return CGPoint(
            x: corner.x,
            y: corner.y + (end.y - corner.y) * progress
        )
    }
}

struct WeeklyPaceCompressedTimeline {
    private struct Anchor {
        let date: Date
        let position: Double
    }

    private static let maximumGap: TimeInterval = 60 * 60
    private let anchors: [Anchor]

    init(dates: [Date], resetTransition: WeeklyPaceResetTransition? = nil) {
        let dates = Array(Set(dates)).sorted()
        guard let first = dates.first else {
            anchors = []
            return
        }

        var result = [Anchor(date: first, position: 0)]
        for date in dates.dropFirst() {
            let previous = result[result.count - 1]
            let isResetTransition = resetTransition.map {
                previous.date == $0.previousDate && date == $0.currentDate
            } ?? false
            let maximumGap = isResetTransition ? 5 * 60 : Self.maximumGap
            let gap = min(max(date.timeIntervalSince(previous.date), 0), maximumGap)
            result.append(Anchor(date: date, position: previous.position + gap))
        }
        anchors = result
    }

    var realDuration: TimeInterval {
        guard let first = anchors.first, let last = anchors.last else { return 0 }
        return last.date.timeIntervalSince(first.date)
    }

    func position(for date: Date) -> Double {
        guard let first = anchors.first, let last = anchors.last else { return 0 }
        if date <= first.date {
            return first.position - min(first.date.timeIntervalSince(date), Self.maximumGap)
        }

        for index in 1 ..< anchors.count {
            let lower = anchors[index - 1]
            let upper = anchors[index]
            guard date <= upper.date else { continue }
            let realGap = upper.date.timeIntervalSince(lower.date)
            guard realGap > 0 else { return upper.position }
            let fraction = date.timeIntervalSince(lower.date) / realGap
            return lower.position + fraction * (upper.position - lower.position)
        }

        return last.position + min(date.timeIntervalSince(last.date), Self.maximumGap)
    }

    func date(at position: Double) -> Date {
        guard let first = anchors.first, let last = anchors.last else { return Date() }
        if position <= first.position {
            return first.date.addingTimeInterval(position - first.position)
        }

        for index in 1 ..< anchors.count {
            let lower = anchors[index - 1]
            let upper = anchors[index]
            guard position <= upper.position else { continue }
            let displayedGap = upper.position - lower.position
            guard displayedGap > 0 else { return upper.date }
            let fraction = (position - lower.position) / displayedGap
            return lower.date.addingTimeInterval(
                fraction * upper.date.timeIntervalSince(lower.date)
            )
        }

        return last.date.addingTimeInterval(position - last.position)
    }
}

struct WeeklyPaceResetTransition {
    let previousDate: Date
    let currentDate: Date
}

private struct BurnDownChart: View {
    let window: UsageWindow
    let samples: [UsageSample]
    let tokenHistory: [TokenDay]
    let fetchedAt: Date
    let forecast: Forecast?
    let safetyBuffer: Double
    let showsUsedPercentage: Bool
    let activity: [ActivityInterval]
    /// Computed once per chart: every computed property below and the chart reuse it.
    private var observedSegments: [BurnSegment] = []

    init(
        window: UsageWindow,
        samples: [UsageSample],
        tokenHistory: [TokenDay],
        fetchedAt: Date,
        forecast: Forecast?,
        safetyBuffer: Double,
        showsUsedPercentage: Bool,
        activity: [ActivityInterval]
    ) {
        self.window = window
        self.samples = samples
        self.tokenHistory = tokenHistory
        self.fetchedAt = fetchedAt
        self.forecast = forecast
        self.safetyBuffer = safetyBuffer
        self.showsUsedPercentage = showsUsedPercentage
        self.activity = activity
        let index = BurnActivityIndex(activity)
        observedSegments = zip(observed, observed.dropFirst())
            .flatMap { start, end in Self.splitSegment(from: start, to: end, activity: index) }
            .enumerated()
            .map { index, segment in
                BurnSegment(
                    id: index,
                    start: segment.start,
                    end: segment.end,
                    lastValueChangeDate: segment.lastValueChangeDate,
                    isFastMode: segment.isFastMode
                )
            }
    }

    private var observed: [BurnPoint] {
        let current = BurnPoint(date: fetchedAt, remaining: window.remainingPercent)
        let local = samples
            .filter { $0.observedAt > window.startsAt && $0.observedAt < fetchedAt }
            .map { BurnPoint(date: $0.observedAt, remaining: $0.remainingPercent) }
            .sorted { $0.date < $1.date }
        let firstKnown = local.first ?? current
        let buckets = tokenHistory
            .filter {
                $0.date.addingTimeInterval(86_400) > window.startsAt && $0.date < firstKnown.date
            }
            .sorted { $0.date < $1.date }
        let totalTokens = buckets.reduce(Int64(0)) { $0 + $1.tokens }
        var bootstrapped: [BurnPoint] = []

        if totalTokens > 0 {
            var cumulativeTokens: Int64 = 0
            for bucket in buckets {
                cumulativeTokens += bucket.tokens
                let date = min(
                    max(bucket.date.addingTimeInterval(86_400), window.startsAt),
                    firstKnown.date
                )
                let used = (100 - firstKnown.remaining) * Double(cumulativeTokens) / Double(totalTokens)
                bootstrapped.append(BurnPoint(date: date, remaining: 100 - used))
            }
        }

        // Daily token buckets seed the curve until percentage samples cover the window.
        return deduplicated(
            [BurnPoint(date: window.startsAt, remaining: 100)] + bootstrapped + local + [current]
        )
    }

    private var currentColor: Color {
        guard let forecast else { return .blue }
        return forecast.currentPercentPerDay > forecast.historicalPercentPerDay ? .red : .blue
    }

    private var observedEndpointColor: Color {
        let latestUsageSegment = observedSegments.last {
            $0.start.remaining != $0.end.remaining
        }
        return latestUsageSegment?.isFastMode == true ? .orange : currentColor
    }

    private var currentProjection: [BurnPoint] {
        guard let forecast else { return [] }
        return projection(
            rate: forecast.currentPercentPerDay,
            remainingAtReset: forecast.expectedRemainingAtReset
        )
    }

    private var historicalProjection: [BurnPoint] {
        guard let forecast else { return [] }
        return projection(
            rate: forecast.historicalPercentPerDay,
            remainingAtReset: forecast.historicalRemainingAtReset
        )
    }

    private var xAxisDates: [Date] {
        let step: TimeInterval = window.durationMinutes <= 24 * 60 ? 3_600 : 86_400
        var dates: [Date] = []
        var date = window.startsAt
        while date < window.resetsAt {
            dates.append(date)
            date = date.addingTimeInterval(step)
        }
        dates.append(window.resetsAt)
        return dates
    }

    private var targetRemainingAtEnd: Double {
        forecast == nil ? 0 : safetyBuffer
    }

    private var hoverSegments: [BurnDownHoverSegment] {
        let actual = observedSegments.map { segment in
            BurnDownHoverSegment(
                startDate: segment.start.date,
                endDate: segment.end.date,
                startPercent: displayedPercent(segment.start.remaining),
                endPercent: displayedPercent(segment.end.remaining),
                color: segment.isFastMode ? .orange : .blue,
                lastValueChangeDate: segment.lastValueChangeDate,
                isStep: false
            )
        }
        let projected = zip(currentProjection, currentProjection.dropFirst()).map { start, end in
            BurnDownHoverSegment(
                startDate: start.date,
                endDate: end.date,
                startPercent: displayedPercent(start.remaining),
                endPercent: displayedPercent(end.remaining),
                color: currentColor,
                lastValueChangeDate: start.date,
                isStep: false
            )
        }
        return actual + projected
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                ChartLegendItem(label: "Target", color: .green, dash: [3, 3])
                ChartLegendItem(label: "Actual", color: .blue)
                if observedSegments.contains(where: \.isFastMode) {
                    ChartLegendItem(label: "Fast (2×)", color: .orange)
                }
                if forecast != nil {
                    ChartLegendItem(label: "Current", color: currentColor, dash: [7, 3])
                    ChartLegendItem(label: "Historical", color: .secondary, dash: [2, 3])
                }
            }

            Chart {
                ForEach([
                    BurnPoint(date: window.startsAt, remaining: 100),
                    BurnPoint(date: window.resetsAt, remaining: targetRemainingAtEnd)
                ]) { point in
                    LineMark(
                        x: .value("Time", point.date),
                        y: .value("Target", displayedPercent(point.remaining)),
                        series: .value("Series", "Target")
                    )
                    .foregroundStyle(Color.green.opacity(0.75))
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                }

                ForEach(observedSegments) { segment in
                    ForEach(segment.points) { point in
                        LineMark(
                            x: .value("Time", point.date),
                            y: .value("Actual", displayedPercent(point.remaining)),
                            series: .value("Actual segment", segment.id)
                        )
                        .foregroundStyle(segment.isFastMode ? Color.orange : Color.blue)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.linear)
                    }
                }

                ForEach(historicalProjection) { point in
                    LineMark(
                        x: .value("Time", point.date),
                        y: .value("Historical", displayedPercent(point.remaining)),
                        series: .value("Series", "Historical")
                    )
                    .foregroundStyle(Color.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [2, 3]))
                }

                ForEach(currentProjection) { point in
                    LineMark(
                        x: .value("Time", point.date),
                        y: .value("Current", displayedPercent(point.remaining)),
                        series: .value("Series", "Current")
                    )
                    .foregroundStyle(currentColor)
                    .lineStyle(StrokeStyle(lineWidth: 2.5, dash: [7, 3]))
                }

                if forecast != nil {
                    RuleMark(x: .value("Now", fetchedAt))
                        .foregroundStyle(Color.secondary.opacity(0.35))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))

                    PointMark(
                        x: .value("Now", fetchedAt),
                        y: .value("Usage now", displayedPercent(window.remainingPercent))
                    )
                    .foregroundStyle(observedEndpointColor)
                    .symbolSize(18)
                    .annotation(position: .trailing, spacing: 5) {
                        Text("Now")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background {
                                Capsule()
                                    .fill(.regularMaterial)
                                    .opacity(0.7)
                            }
                        }
                    }

                PointMark(
                    x: .value("Reset", window.resetsAt),
                    y: .value("Target", displayedPercent(targetRemainingAtEnd))
                )
                .foregroundStyle(Color.green)
                .symbolSize(38)

                if let endpoint = currentProjection.last {
                    PointMark(
                        x: .value("Current endpoint", endpoint.date),
                        y: .value("Current endpoint", displayedPercent(endpoint.remaining))
                    )
                    .foregroundStyle(currentColor)
                    .symbolSize(12)
                }
            }
            .chartXScale(domain: window.startsAt ... window.resetsAt)
            .chartYScale(domain: 0 ... 100)
            .chartXAxis {
                AxisMarks(values: xAxisDates) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                        .foregroundStyle(Color.secondary.opacity(0.2))
                    AxisTick(length: 3)
                        .foregroundStyle(Color.secondary)
                    AxisValueLabel {
                        if let date = value.as(Date.self) {
                            if window.durationMinutes <= 24 * 60 {
                                Text(date, format: .dateTime.hour())
                                    .offset(x: date == window.startsAt ? 8 : date == window.resetsAt ? -8 : 0)
                            } else {
                                Text(date, format: .dateTime.weekday(.abbreviated))
                                    .offset(x: date == window.startsAt ? 8 : date == window.resetsAt ? -8 : 0)
                            }
                        }
                    }
                    .foregroundStyle(Color.secondary)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: [0.0, 25.0, 50.0, 75.0, 100.0]) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                        .foregroundStyle(Color.secondary.opacity(0.2))
                    AxisTick(length: 3)
                        .foregroundStyle(Color.secondary)
                    AxisValueLabel {
                        if let percent = value.as(Double.self) {
                            Text("\(Int(percent))%")
                        }
                    }
                    .foregroundStyle(Color.secondary)
                }
            }
            .chartLegend(.hidden)
            .chartOverlay { proxy in
                BurnDownHoverOverlay(
                    proxy: proxy,
                    segments: hoverSegments,
                    target: BurnDownHoverSegment(
                        startDate: window.startsAt,
                        endDate: window.resetsAt,
                        startPercent: displayedPercent(100),
                        endPercent: displayedPercent(targetRemainingAtEnd),
                        color: .green,
                        lastValueChangeDate: window.startsAt,
                        isStep: false
                    )
                )
            }
            .frame(height: 190)
            .padding(.horizontal, 8)
            .accessibilityLabel(forecast == nil ? "Previous usage window" : "Usage forecast")
            .accessibilityValue(accessibilityValue)
        }
    }

    private var accessibilityValue: String {
        guard let forecast else {
            return "The window ended with \(UsagePercentageDisplay.text(for: window, showsUsed: showsUsedPercentage)) percent \(showsUsedPercentage ? "used" : "remaining")."
        }
        if showsUsedPercentage {
            return "Now has \(UsagePercentageDisplay.text(for: window, showsUsed: true)) percent used. At reset, the current pace reaches \(Int(displayedPercent(forecast.expectedRemainingAtReset).rounded())) percent used and the historical pace reaches \(Int(displayedPercent(forecast.historicalRemainingAtReset).rounded())) percent used."
        }
        return "Now has \(UsagePercentageDisplay.text(for: window, showsUsed: false)) percent remaining. At reset, the current pace leaves \(Int(forecast.expectedRemainingAtReset.rounded())) percent and the historical pace leaves \(Int(forecast.historicalRemainingAtReset.rounded())) percent."
    }

    private func displayedPercent(_ remainingPercent: Double) -> Double {
        UsagePercentageDisplay.value(
            remainingPercent: remainingPercent,
            showsUsed: showsUsedPercentage
        )
    }

    private func projection(rate: Double, remainingAtReset: Double) -> [BurnPoint] {
        let current = BurnPoint(date: fetchedAt, remaining: window.remainingPercent)
        guard rate > 0 else {
            return [current, BurnPoint(date: window.resetsAt, remaining: window.remainingPercent)]
        }
        let exhaustion = fetchedAt.addingTimeInterval(window.remainingPercent / rate * 86_400)
        let endpoint = exhaustion < window.resetsAt
            ? BurnPoint(date: exhaustion, remaining: 0)
            : BurnPoint(date: window.resetsAt, remaining: remainingAtReset)
        return [current, endpoint]
    }

    private func deduplicated(_ points: [BurnPoint]) -> [BurnPoint] {
        points.sorted { $0.date < $1.date }.reduce(into: []) { result, point in
            if result.last?.date == point.date {
                result[result.count - 1] = point
            } else {
                result.append(point)
            }
        }
    }

    /// The value holds flat until the last activity boundary before `end`, then drops to it.
    /// The flat part only splits where fast mode starts or stops, so a long history of
    /// sessions doesn't become thousands of identical chart segments.
    private static func splitSegment(
        from start: BurnPoint,
        to end: BurnPoint,
        activity: BurnActivityIndex
    ) -> [BurnSegment] {
        let lastBoundary = activity.lastBoundary(after: start.date, before: end.date)
        let dates = [start.date]
            + activity.fastModeBoundaries(after: start.date, before: lastBoundary ?? start.date)
            + (lastBoundary.map { [$0] } ?? [])
            + [end.date]
        let usageIntervalContainsFastMode = activity.hasFastMode(from: start.date, to: end.date)

        return dates.indices.dropLast().map { index in
            let segmentStart = dates[index]
            let segmentEnd = dates[index + 1]
            let midpoint = segmentStart.addingTimeInterval(
                segmentEnd.timeIntervalSince(segmentStart) / 2
            )
            let midpointIsFastMode = activity.isFastMode(at: midpoint)
            let isFinalSegment = segmentEnd == end.date
            return BurnSegment(
                id: index,
                start: BurnPoint(date: segmentStart, remaining: start.remaining),
                end: BurnPoint(
                    date: segmentEnd,
                    remaining: segmentEnd == end.date ? end.remaining : start.remaining
                ),
                lastValueChangeDate: start.date,
                // The final step contains the observed usage drop. Attribute it to
                // any fast work since the prior sample, including concurrent tasks.
                isFastMode: isFinalSegment ? usageIntervalContainsFastMode : midpointIsFastMode
            )
        }
    }
}

private struct BurnDownHoverOverlay: View {
    let proxy: ChartProxy
    let segments: [BurnDownHoverSegment]
    let target: BurnDownHoverSegment
    @AppStorage(UsageChartPreferences.showsTargetHoverLabelKey) private var showsTargetHoverLabel = false
    @ViewState private var hoveredValue: HoveredBurnDownValue?

    private var hoveredTargetPercent: Double? {
        guard showsTargetHoverLabel, let hoveredValue else { return nil }
        let percent = target.percent(at: hoveredValue.date)
        return abs(percent - hoveredValue.percent) > 10 ? percent : nil
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if
                    let hoveredValue,
                    let plotFrame = proxy.plotFrame,
                    let plotX = proxy.position(forX: hoveredValue.date),
                    let plotY = proxy.position(forY: hoveredValue.percent)
                {
                    let plotRect = geometry[plotFrame]
                    let point = CGPoint(
                        x: plotRect.minX + plotX,
                        y: plotRect.minY + plotY
                    )
                    let guideStyle = StrokeStyle(lineWidth: 1, dash: [3, 3])
                    let targetPercent = hoveredTargetPercent
                    let placesUsageLabelBelow = targetPercent.map { $0 > hoveredValue.percent }
                        ?? hoveredValue.placesLabelBelow

                    Path { path in
                        path.move(to: CGPoint(x: point.x, y: plotRect.minY))
                        path.addLine(to: CGPoint(x: point.x, y: plotRect.maxY))
                    }
                    .stroke(hoveredValue.color.opacity(0.55), style: guideStyle)

                    Path { path in
                        path.move(to: CGPoint(x: plotRect.minX, y: point.y))
                        path.addLine(to: CGPoint(x: plotRect.maxX, y: point.y))
                    }
                    .stroke(hoveredValue.color.opacity(0.55), style: guideStyle)

                    Circle()
                        .fill(hoveredValue.color)
                        .frame(width: 6, height: 6)
                        .position(point)

                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text(hoveredValue.formattedPercentValue)
                        Text("%")
                    }
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .weeklyPacePill()
                        .fixedSize()
                        .position(
                            x: min(max(point.x, plotRect.minX + 28), plotRect.maxX - 28),
                            y: min(max(
                                point.y + (placesUsageLabelBelow ? 25 : -25),
                                plotRect.minY + 12
                            ), plotRect.maxY - 12)
                        )

                    if let targetPercent, let targetY = proxy.position(forY: targetPercent) {
                        let targetPoint = CGPoint(x: point.x, y: plotRect.minY + targetY)

                        Circle()
                            .fill(Color.green)
                            .frame(width: 6, height: 6)
                            .position(targetPoint)

                        Text("\(targetPercent.formatted(.number.precision(.fractionLength(targetPercent < 10 ? 1 : 0))))%")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(Color.green)
                            .weeklyPacePill()
                            .fixedSize()
                            .position(
                                x: min(max(point.x, plotRect.minX + 48), plotRect.maxX - 48),
                                y: min(max(
                                    targetPoint.y + (placesUsageLabelBelow ? -25 : 25),
                                    plotRect.minY + 12
                                ), plotRect.maxY - 12)
                            )
                    }

                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(hoveredValue.formattedDateAndTime)
                        Text(hoveredValue.formattedDayPeriod)
                    }
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .weeklyPacePill()
                        .fixedSize()
                        .position(
                            x: min(max(point.x, plotRect.minX + 38), plotRect.maxX - 38),
                            y: min(plotRect.maxY + 11, geometry.size.height - 10)
                        )
                }

                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        updateHover(phase, geometry: geometry)
                    }
            }
            .transaction { transaction in
                transaction.animation = nil
            }
        }
    }

    private func updateHover(_ phase: HoverPhase, geometry: GeometryProxy) {
        guard case let .active(location) = phase else {
            hoveredValue = nil
            return
        }
        guard let plotFrame = proxy.plotFrame else {
            hoveredValue = nil
            return
        }
        let plotRect = geometry[plotFrame]
        guard plotRect.contains(location) else {
            hoveredValue = nil
            return
        }
        let plotX = location.x - plotRect.minX
        guard let date: Date = proxy.value(atX: plotX) else {
            hoveredValue = nil
            return
        }
        guard let segment = segments.last(where: { $0.contains(date) }) else {
            hoveredValue = nil
            return
        }

        let value = segment.hoverValue(at: date)
        hoveredValue = HoveredBurnDownValue(
            date: value.date,
            labelDate: value.labelDate,
            percent: value.percent,
            color: segment.color,
            placesLabelBelow: value.percent > 80
        )
    }
}

struct BurnDownHoverSegment {
    let startDate: Date
    let endDate: Date
    let startPercent: Double
    let endPercent: Double
    let color: Color
    let lastValueChangeDate: Date
    let isStep: Bool

    func contains(_ date: Date) -> Bool {
        date >= startDate && date <= endDate
    }

    func hoverValue(at date: Date) -> BurnDownHoverValue {
        guard isStep else {
            return BurnDownHoverValue(
                date: date,
                labelDate: date,
                percent: percent(at: date)
            )
        }

        // Keep the crosshair tracking the pointer, but label actual usage with
        // the last sampled time rather than implying a sample at the pointer.
        if date >= endDate {
            return BurnDownHoverValue(
                date: date,
                labelDate: endDate,
                percent: endPercent
            )
        }
        return BurnDownHoverValue(
            date: date,
                labelDate: lastValueChangeDate,
                percent: startPercent
        )
    }

    func percent(at date: Date) -> Double {
        guard !isStep else { return date == endDate ? endPercent : startPercent }
        let duration = endDate.timeIntervalSince(startDate)
        guard duration > 0 else { return endPercent }
        let progress = date.timeIntervalSince(startDate) / duration
        return startPercent + progress * (endPercent - startPercent)
    }
}

struct BurnDownHoverValue {
    let date: Date
    let labelDate: Date
    let percent: Double
}

private struct HoveredBurnDownValue {
    let date: Date
    let labelDate: Date
    let percent: Double
    let color: Color
    let placesLabelBelow: Bool

    var formattedPercentValue: String {
        percent.formatted(
            .number.precision(.fractionLength(percent < 10 ? 1 : 0))
        )
    }

    var formattedDateAndTime: String {
        formattedDate(using: "EEE h:mm")
    }

    var formattedDayPeriod: String {
        formattedDate(using: "a").lowercased()
    }

    private func formattedDate(using format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = format
        return formatter.string(from: labelDate)
    }
}

private struct BurnPoint: Identifiable {
    let date: Date
    let remaining: Double

    var id: Date { date }
}

/// Activity sorted for binary search, so splitting the usage line doesn't scan every
/// session for every sample.
private struct BurnActivityIndex {
    /// Every interval start and end, sorted.
    private let boundaries: [Date]
    /// Fast-mode intervals merged where they touch or overlap, sorted; their ends are sorted too.
    private let fastModeSpans: [(start: Date, end: Date)]

    init(_ activity: [ActivityInterval]) {
        boundaries = activity.flatMap { [$0.start, $0.end] }.sorted()
        var spans: [(start: Date, end: Date)] = []
        for interval in activity.filter(\.isFastMode).sorted(by: { $0.start < $1.start }) {
            if let last = spans.last, interval.start <= last.end {
                spans[spans.count - 1].end = max(last.end, interval.end)
            } else {
                spans.append((interval.start, interval.end))
            }
        }
        fastModeSpans = spans
    }

    /// The latest boundary strictly between the dates.
    func lastBoundary(after start: Date, before end: Date) -> Date? {
        let index = Self.partition(boundaries.count) { boundaries[$0] >= end }
        guard index > 0, boundaries[index - 1] > start else { return nil }
        return boundaries[index - 1]
    }

    /// Where fast mode starts or stops strictly between the dates.
    func fastModeBoundaries(after start: Date, before end: Date) -> [Date] {
        var result: [Date] = []
        var index = Self.partition(fastModeSpans.count) { fastModeSpans[$0].end > start }
        while index < fastModeSpans.count, fastModeSpans[index].start < end {
            let span = fastModeSpans[index]
            // An instant of fast mode can't color any of the flat line.
            if span.end > span.start {
                result += [span.start, span.end].filter { $0 > start && $0 < end }
            }
            index += 1
        }
        return result
    }

    func isFastMode(at date: Date) -> Bool {
        let index = Self.partition(fastModeSpans.count) { fastModeSpans[$0].start > date }
        return index > 0 && fastModeSpans[index - 1].end >= date
    }

    /// Whether any fast-mode interval overlaps the open range between the dates.
    func hasFastMode(from start: Date, to end: Date) -> Bool {
        let index = Self.partition(fastModeSpans.count) { fastModeSpans[$0].end > start }
        return index < fastModeSpans.count && fastModeSpans[index].start < end
    }

    /// The first index in `0..<count` where `isAfter` holds, given it holds for a suffix.
    private static func partition(_ count: Int, _ isAfter: (Int) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let middle = (low + high) / 2
            if isAfter(middle) {
                high = middle
            } else {
                low = middle + 1
            }
        }
        return low
    }
}

private struct BurnSegment: Identifiable {
    let id: Int
    let start: BurnPoint
    let end: BurnPoint
    let lastValueChangeDate: Date
    let isFastMode: Bool

    var points: [BurnPoint] { [start, end] }
}

private struct ChartLegendItem: View {
    let label: String
    let color: Color
    var dash: [CGFloat] = []

    var body: some View {
        HStack(spacing: 4) {
            Canvas { context, size in
                var path = Path()
                path.move(to: CGPoint(x: 0, y: size.height / 2))
                path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 2, dash: dash))
            }
            .frame(width: 18, height: 8)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var monitor: UsageMonitor
    @AppStorage(UsageChartPreferences.showsTargetHoverLabelKey) private var showsTargetHoverLabel = false
    @AppStorage(UsageMonitor.safetyBufferKey) private var safetyBuffer = 3.0
    @AppStorage(UsageMonitor.refreshIntervalSecondsKey) private var refreshIntervalSeconds = UsageRefreshSchedule.defaultSeconds
    @AppStorage(UsageMonitor.includeSubagentRuntimeKey) private var includeSubagentRuntime = false
    @AppStorage(UsageMonitor.factorInPausesKey) private var factorInPauses = false
    @AppStorage(UsageMonitor.showPreviousWeeklyWindowKey) private var showPreviousWeeklyWindow = true
    @AppStorage(UsagePercentageDisplay.showsUsedKey) private var showsUsedPercentage = false
    @AppStorage(EstimatedRuntimeChartPreferences.reversesYAxisKey) private var reversesEstimatedRuntimeChart = true
    @AppStorage(EstimatedRuntimeChartPreferences.proratesShortWindowsKey) private var proratesShortWindows = true
    @AppStorage(EstimatedRuntimeChartPreferences.proratingThresholdMinutesKey) private var proratingThresholdMinutes = EstimatedRuntimeChartPreferences.defaultProratingThresholdMinutes
    @AppStorage(EstimatedRuntimeChartPreferences.proratingDistanceMinutesKey) private var proratingDistanceMinutes = EstimatedRuntimeChartPreferences.defaultProratingDistanceMinutes
    @AppStorage(EstimatedRuntimeChartPreferences.percentagePointLookbackKey) private var percentagePointLookback = EstimatedRuntimeChartPreferences.defaultPercentagePointLookback
    @AppStorage(OtherLimitPreferences.hideCodex53SparkKey) private var hideCodex53Spark = true
    @AppStorage(StatusItemPreferences.spacingKey) private var menuBarSpacing = 4.0
    @AppStorage(StatusItemPreferences.showsIconKey) private var showsMenuBarIcon = true
    @AppStorage(UsageSourcePreferences.showsAllInMenuBarKey) private var showsAllInMenuBar = UsageSourcePreferences.showsAllInMenuBar
    @AppStorage(LoginItem.preferenceKey) private var launchAtLogin = true
    @AppStorage(UsageMonitor.remoteSessionsEnabledKey) private var remoteSessionsEnabled = false
    @ViewState private var loginItemError: String?
    @ViewState private var isResetHistoryConfirmationPresented = false
    @ViewState private var availableSSHProfiles: [String] = []
    @ViewState private var selectedSSHProfiles: Set<String> = []
    @ViewState private var selectedUsageLogProfiles: Set<String> = []
    @ObservedObject private var claudeAccounts = ClaudeAccountStore.shared
    @ObservedObject private var sources = UsageSourcesStore.shared

    private var activeSelection: UsageSourceSelection {
        UsageSourceSelection(monitor: monitor)
    }

    private var activeSourceLabel: String {
        sources.orderedOptions.first { $0.selection == activeSelection }?.label
            ?? monitor.provider.displayName
    }

    var body: some View {
        Form {
            Section {
                ForEach(Array(sources.orderedOptions.enumerated()), id: \.element.id) { index, option in
                    let isEnabled = sources.enabledIDs.contains(option.id)
                    let isLastEnabled = isEnabled && sources.enabledOptions.count <= 1
                    HStack(spacing: 8) {
                        Toggle(isOn: Binding(
                            get: { isEnabled },
                            set: { sources.setEnabled($0, for: option.selection) }
                        )) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(option.label)
                                Text(option.help)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .disabled(isLastEnabled)
                        Spacer(minLength: 8)
                        HStack(spacing: 4) {
                            Button {
                                sources.move(option.selection, by: -1)
                            } label: {
                                Image(systemName: "chevron.up")
                            }
                            .buttonStyle(.borderless)
                            .disabled(index == 0)
                            .help("Move left in the menu bar and popover")
                            .accessibilityLabel("Move \(option.label) up")

                            Button {
                                sources.move(option.selection, by: 1)
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .buttonStyle(.borderless)
                            .disabled(index == sources.orderedOptions.count - 1)
                            .help("Move right in the menu bar and popover")
                            .accessibilityLabel("Move \(option.label) down")
                        }
                        .controlSize(.small)
                        .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Sources")
            } footer: {
                Text("Enabled sources appear in the popover switch and, when side-by-side is on, in the menu bar in this left-to-right order. Each source keeps its own history.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle("Launch at login", isOn: Binding(
                get: { launchAtLogin },
                set: updateLaunchAtLogin
            ))

            if let loginItemError {
                Text(loginItemError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Menu bar") {
                Stepper(value: $menuBarSpacing, in: 0 ... 12, step: 1) {
                    Text("Icon spacing: \(Int(menuBarSpacing)) pt")
                }

                Toggle("Show icon", isOn: $showsMenuBarIcon)
                Toggle("Show used percentage", isOn: $showsUsedPercentage)
                    .help("Show percentage used instead of percentage remaining")
                if sources.enabledOptions.count > 1 {
                    Toggle("Show all enabled sources", isOn: $showsAllInMenuBar)
                        .help("Show every enabled source’s percentage side by side, left to right in the order above")
                }
            }

            Section("Misc") {
                Stepper {
                    Text("Check usage every \(refreshIntervalLabel)")
                } onIncrement: {
                    setRefreshInterval(nextRefreshInterval)
                } onDecrement: {
                    setRefreshInterval(previousRefreshInterval)
                }
                if TimeInterval(refreshIntervalSeconds) < monitor.minimumRefreshInterval {
                    Text("\(monitor.provider.displayName) usage is checked at most \(ServerUsageLog.describe(monitor.minimumRefreshInterval)) to stay under its rate limit.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if sources.enabledOptions.contains(where: { $0.selection.provider == .antigravity }) {
                    Text("Antigravity reads usage locally from T3 Code’s cache without making network requests.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Stepper(value: $safetyBuffer, in: 1 ... 10, step: 1) {
                    Text("Suggested pace buffer: \(Int(safetyBuffer))%")
                }
                .onChange(of: safetyBuffer) { _, value in
                    monitor.updateSafetyBuffer(value)
                }

                Toggle("Include subagent runtime", isOn: $includeSubagentRuntime)
                    .onChange(of: includeSubagentRuntime) { _, value in
                        monitor.updateIncludeSubagentRuntime(value)
                    }
                    .help("Include local and remote subagent activity in pace and runtime estimates. Each subagent adds its runtime, including time spent running alongside its parent.")

                if monitor.isAnalyzingActivity {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Recalculating pace…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle("Factor in pauses", isOn: $factorInPauses)
                    .onChange(of: factorInPauses) { _, value in
                        monitor.updateFactorInPauses(value)
                    }
                    .help("Include pauses of up to 15 minutes in the weekly pace calculation")

                Toggle("Show previous weekly window", isOn: $showPreviousWeeklyWindow)
                    .onChange(of: showPreviousWeeklyWindow) { _, value in
                        monitor.updateShowPreviousWeeklyWindow(value)
                    }
                    .help("Include the previous usage window in the hours-per-week chart")

                Stepper(
                    value: Binding(
                        get: { percentagePointLookback },
                        set: setPercentagePointLookback
                    ),
                    in: 1 ... 10
                ) {
                    Text("Runtime lookback: \(percentagePointLookback) percentage \(percentagePointLookback == 1 ? "point" : "points")")
                }
                .help("Calculate estimated runtime from enough recent usage changes to cover this many percentage points")

                Toggle("Prorate short usage windows", isOn: $proratesShortWindows)
                    .onChange(of: proratesShortWindows) { _, value in
                        monitor.updateProratesShortWindows(value)
                    }
                    .help("Use earlier percentage windows when the latest window has too little active runtime")

                Stepper(
                    value: Binding(
                        get: { proratingThresholdMinutes },
                        set: setProratingThreshold
                    ),
                    in: 5 ... 60,
                    step: 5
                ) {
                    Text("Prorating threshold: \(proratingThresholdMinutes) min")
                }
                .disabled(!proratesShortWindows)
                .help("Prorate when the latest percentage change contains less active runtime than this")

                Stepper(
                    value: Binding(
                        get: { proratingDistanceMinutes },
                        set: setProratingDistance
                    ),
                    in: max(proratingThresholdMinutes, 5) ... 180,
                    step: 5
                ) {
                    Text("Prorating distance: \(proratingDistanceMinutes) min")
                }
                .disabled(!proratesShortWindows)
                .help("Walk backward until this much active runtime is represented, prorating the oldest partial window")

                Toggle("Reverse estimated runtime chart", isOn: $reversesEstimatedRuntimeChart)

                Toggle("Show green target label on hover", isOn: $showsTargetHoverLabel)
                    .help("Show the target percentage at the cursor when the usage and target lines differ by more than 10 percentage points")

                if sources.enabledOptions.contains(where: { $0.selection.provider == .codex }) {
                    Toggle("Hide 5.3-Spark limit", isOn: $hideCodex53Spark)
                }
            }

            if sources.enabledOptions.count > 1 {
                Section("Per-source settings") {
                    Picker("Source", selection: Binding(
                        get: { activeSelection },
                        set: { UsageSourceSelection.select($0) }
                    )) {
                        ForEach(sources.enabledOptions) { option in
                            Text(option.label).tag(option.selection)
                        }
                    }
                    .help("Choose which enabled source’s server and history settings to configure below")
                }
            }

            if monitor.provider == .antigravity {
                EmptyView()
            } else if !monitor.usesServers {
                Section("Servers") {
                    Text("Remote sessions and server usage logging are only available for the default Claude account (~/.claude).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("Remote \(monitor.provider.displayName) sessions") {
                    Toggle("Include sessions over SSH", isOn: $remoteSessionsEnabled)
                        .onChange(of: remoteSessionsEnabled) { _, enabled in
                            monitor.updateRemoteSessionsEnabled(enabled)
                        }

                    Text("Uses SSH hosts from ~/.ssh/config and adds their \(monitor.provider.displayName) session activity to runtime and weekly pace estimates.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if remoteSessionsEnabled {
                        if availableSSHProfiles.isEmpty {
                            Text("No named SSH hosts were found.")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(availableSSHProfiles, id: \.self) { profile in
                                Toggle(profile, isOn: Binding(
                                    get: { selectedSSHProfiles.contains(profile) },
                                    set: { selectProfile(profile, enabled: $0) }
                                ))
                            }
                        }

                        Button("Reload SSH Profiles", action: loadSSHProfiles)

                        if let remoteError = monitor.remoteActivityErrorMessage {
                            Label(remoteError, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Log \(monitor.provider.displayName) usage on servers") {
                    Text("Each selected host checks \(monitor.provider.displayName) usage \(ServerUsageLog.describe(ServerUsageLog.checkInterval(for: monitor.provider))) with cron, so history continues while this Mac is off. While this Mac is reading usage itself, it pings hosts before each check and they pause, so they don’t share its rate limit. This Mac imports the readings when it’s back. Hosts must be signed in to the same \(monitor.provider.displayName) account.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if availableSSHProfiles.isEmpty {
                        Text("No named SSH hosts were found.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(availableSSHProfiles, id: \.self) { profile in
                            VStack(alignment: .leading, spacing: 2) {
                                Toggle(profile, isOn: Binding(
                                    get: { selectedUsageLogProfiles.contains(profile) },
                                    set: { selectUsageLogProfile(profile, enabled: $0) }
                                ))
                                if let status = monitor.serverUsageLogStatuses[profile] {
                                    Label(
                                        status.text,
                                        systemImage: status.isError ? "exclamationmark.triangle" : "checkmark.circle"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }

                    Button("Import Server Usage Now") {
                        Task { await monitor.importServerUsageLogs() }
                    }
                    .disabled(selectedUsageLogProfiles.isEmpty)
                }
            }

            Section(sources.enabledOptions.count > 1 ? "History sync · \(activeSourceLabel)" : "History sync") {
                Text("Keep usage history in a folder available on your other Macs.")
                    .foregroundStyle(.secondary)

                if let folderName = monitor.syncFolderName {
                    LabeledContent("Folder", value: folderName)
                    Button("Stop Syncing") {
                        Task { await monitor.stopHistorySync() }
                    }
                } else {
                    Button("Choose Folder…", action: chooseHistoryFolder)
                }

                if let syncErrorMessage = monitor.syncErrorMessage {
                    Label(syncErrorMessage, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button("Delete History", role: .destructive) {
                    isResetHistoryConfirmationPresented = true
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .frame(width: 400, height: 700)
        .onAppear(perform: loadSSHProfiles)
        .onChange(of: activeSelection) { _, _ in
            loadSSHProfiles()
        }
        .task {
            await claudeAccounts.reload()
            sources.refresh()
        }
        .alert(
            "Delete usage history?",
            isPresented: $isResetHistoryConfirmationPresented
        ) {
            Button("Delete History", role: .destructive) {
                Task { await monitor.resetHistory() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(resetHistoryMessage)
        }
    }

    private var refreshIntervals: [Int] {
        UsageRefreshSchedule.choices
    }

    private var resetHistoryMessage: String {
        let location = monitor.syncFolderName == nil
            ? "on this Mac"
            : "on this Mac and in the connected sync folder"
        return "This permanently deletes saved usage samples \(location). New history will begin with the next usage check."
    }

    private var nextRefreshInterval: Int {
        refreshIntervals.first(where: { $0 > refreshIntervalSeconds }) ?? 3_600
    }

    private var previousRefreshInterval: Int {
        refreshIntervals.last(where: { $0 < refreshIntervalSeconds })
            ?? UsageRefreshSchedule.minimumSeconds
    }

    private var refreshIntervalLabel: String {
        if refreshIntervalSeconds < 60 {
            return "\(refreshIntervalSeconds) sec"
        }
        return "\(refreshIntervalSeconds / 60) min"
    }

    private func setProratingThreshold(_ minutes: Int) {
        let minutes = EstimatedRuntimeChartPreferences.clampedProratingThreshold(minutes)
        proratingThresholdMinutes = minutes
        monitor.updateProratingThreshold(minutes: minutes)
        if proratingDistanceMinutes < minutes {
            setProratingDistance(minutes)
        }
    }

    private func setProratingDistance(_ minutes: Int) {
        let minutes = max(
            EstimatedRuntimeChartPreferences.clampedProratingDistance(minutes),
            proratingThresholdMinutes
        )
        proratingDistanceMinutes = minutes
        monitor.updateProratingDistance(minutes: minutes)
    }

    private func setPercentagePointLookback(_ points: Int) {
        let points = EstimatedRuntimeChartPreferences.clampedPercentagePointLookback(points)
        percentagePointLookback = points
        monitor.updatePercentagePointLookback(points)
    }

    private func setRefreshInterval(_ seconds: Int) {
        refreshIntervalSeconds = seconds
        monitor.updateRefreshInterval(seconds: seconds)
    }

    private func loadSSHProfiles() {
        selectedSSHProfiles = Set(monitor.remoteSSHProfiles)
        selectedUsageLogProfiles = Set(monitor.serverUsageLogSSHProfiles)
        availableSSHProfiles = Array(
            Set(SystemSSHProfiles.load())
                .union(selectedSSHProfiles)
                .union(selectedUsageLogProfiles)
        ).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func selectUsageLogProfile(_ profile: String, enabled: Bool) {
        if enabled {
            selectedUsageLogProfiles.insert(profile)
        } else {
            selectedUsageLogProfiles.remove(profile)
        }
        Task { await monitor.setServerUsageLogging(enabled, on: profile) }
    }

    private func selectProfile(_ profile: String, enabled: Bool) {
        if enabled {
            selectedSSHProfiles.insert(profile)
        } else {
            selectedSSHProfiles.remove(profile)
        }
        monitor.updateRemoteSSHProfiles(selectedSSHProfiles)
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled, SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            } else if !enabled, SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = enabled
            loginItemError = nil
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            loginItemError = "Couldn’t update the login setting."
        }
    }

    private func chooseHistoryFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        Task { await monitor.connectHistoryFolder(directory) }
    }
}

enum LoginItem {
    static let preferenceKey = "launchAtLogin"

    static func enableByDefault() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: preferenceKey) == nil else { return }
        do {
            if SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            }
            defaults.set(true, forKey: preferenceKey)
        } catch {
            defaults.set(false, forKey: preferenceKey)
        }
    }
}

/// Switches between Claude Code sign-ins; the app delegate swaps in a monitor for the chosen one.
struct ClaudeAccountPicker: View {
    let selection: ClaudeAccount
    let options: [ClaudeAccountOption]

    var body: some View {
        Picker("Account", selection: Binding(
            get: { selection },
            set: { ClaudeAccount.select($0) }
        )) {
            ForEach(options) { option in
                Text(option.label)
                    .help(option.help)
                    .tag(option.account)
            }
        }
        .help(options.first { $0.account == selection }?.help ?? "")
        .accessibilityLabel("Claude account")
    }
}

/// The popover's source switch. It switches on mouse-down rather than on release.
private struct UsageSourceSegmentedControl: NSViewRepresentable {
    var selection: UsageSourceSelection
    var options: [UsageSourceOption]

    func makeNSView(context: Context) -> PressSegmentedControl {
        let control = PressSegmentedControl()
        control.trackingMode = .selectOne
        control.segmentDistribution = .fillEqually
        control.target = context.coordinator
        control.action = #selector(Coordinator.selectionChanged(_:))
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return control
    }

    func updateNSView(_ control: PressSegmentedControl, context: Context) {
        context.coordinator.parent = self
        control.segmentCount = options.count
        for (index, option) in options.enumerated() {
            control.setLabel(option.label, forSegment: index)
            control.setToolTip(option.help, forSegment: index)
        }
        control.selectedSegment = options.firstIndex { $0.selection == selection } ?? -1
    }

    /// Takes exactly the offered width, so long labels shrink and truncate instead of widening the popover.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView control: PressSegmentedControl, context: Context) -> CGSize? {
        let width = proposal.width ?? control.intrinsicContentSize.width
        control.controlSize = .regular
        if control.intrinsicContentSize.width > width {
            control.controlSize = .small
        }
        return CGSize(width: width, height: control.intrinsicContentSize.height)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator: NSObject {
        var parent: UsageSourceSegmentedControl

        init(parent: UsageSourceSegmentedControl) {
            self.parent = parent
        }

        @objc func selectionChanged(_ control: NSSegmentedControl) {
            guard parent.options.indices.contains(control.selectedSegment) else { return }
            UsageSourceSelection.select(parent.options[control.selectedSegment].selection)
        }
    }
}

/// Selects the pressed segment immediately instead of tracking the mouse until release.
/// Segments are equally wide, so the pressed one follows from the click position.
private final class PressSegmentedControl: NSSegmentedControl {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, segmentCount > 0, bounds.width > 0 else { return }
        let x = convert(event.locationInWindow, from: nil).x
        let index = min(max(Int(x / (bounds.width / CGFloat(segmentCount))), 0), segmentCount - 1)
        guard index != selectedSegment else { return }
        selectedSegment = index
        sendAction(action, to: target)
    }
}
