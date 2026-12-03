import AppKit
import SwiftUI
import Testing
@testable import CodexBar
@testable import CodexBarCore

/// Verify the sidebar's production Binding and independent content scroll using isolated history.
@MainActor
struct SpendDashboardRangeInteractionTests {
    @Test(arguments: [true, false])
    func `sidebar binding updates days and cost while content scrolls within its separate frame`(
        showsTimeZoneControls: Bool) async throws
    {
        try await CodexBarLocalizationOverride.$appLanguage.withValue("en") {
            let settings = testSettingsStore(
                suiteName: "SpendDashboardRangeInteraction",
                userDefaults: InMemoryUserDefaults(),
                config: testConfigWithAllProvidersDisabled())
            settings.configFileWatcher?.stop()
            enableTestProviders([.cursor], settings: settings)
            settings.historicalTrackingEnabled = false
            settings.costUsageEnabled = true
            settings.preferredCurrencyCode = "USD"
            settings.costUsageBucketTimeZoneIdentifier = "UTC"
            let store = UsageStore(
                fetcher: UsageFetcher(environment: [:]),
                browserDetection: BrowserDetection(cacheTTL: 0),
                settings: settings,
                planUtilizationHistoryStore: PlanUtilizationHistoryStore(directoryURL: nil),
                startupBehavior: .testing,
                environmentBase: [:])
            store._test_providerRefreshOverride = { _ in
                Issue.record("Header range selection must not contact a provider")
            }
            store._test_widgetSnapshotSaveOverride = { _ in }
            let now = try #require(ISO8601DateFormatter().date(from: "2026-10-15T12:00:00Z"))
            let configuration = SpendDashboardSource.configuration(settings: settings, store: store)
            let input = try Self.input(now: now, calendar: configuration.bucketCalendar)
            let controller = SpendDashboardController(
                userDefaults: InMemoryUserDefaults(),
                requestBuilder: { mode in
                    SpendDashboardLoadRequest(
                        configuration: configuration,
                        capturedInputs: [input],
                        unavailableSourceIDs: [],
                        codexRequests: [],
                        now: now,
                        force: mode.forcesLoader)
                },
                loader: { request in
                    SpendDashboardLoadResult(inputs: request.capturedInputs, failedSourceIDs: [])
                },
                nowProvider: { now })
            store.sharedSpendDashboardControllerStorage = controller
            defer {
                store.stopSharedSpendDashboardPublication()
                settings.configFileWatcher?.stop()
            }
            controller.update(configuration: configuration)
            try await SpendDashboardStateWait.until {
                !controller.isRefreshing && !controller.model.groups.isEmpty
            }
            let pane = SpendDashboardPane(
                settings: settings, store: store, showsTimeZoneControls: showsTimeZoneControls)
            let sidebar = pane.rangeSidebar
            let host = NSHostingView(rootView: pane
                .environment(\.cockpitPageActive, false)
                .environment(\.locale, Locale(identifier: "en_US")))
            host.frame = CGRect(x: 0, y: 0, width: 900, height: 460)
            let window = NSWindow(
                contentRect: host.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer {
                window.contentView = nil
                window.close()
            }
            try await Self.settle(host)
            guard let scroll = Self.contentScroll(in: host) else {
                throw SidebarFixtureError.missingContentScroll
            }
            let frame = scroll.convert(scroll.bounds, to: host)
            #expect(abs(frame.minX - SpendDashboardPeriodSidebar.width) < 2)
            #expect(frame.maxX <= host.bounds.maxX + 1)
            let before = scroll.contentView.bounds.origin
            let maximum = try #require(scroll.documentView).bounds.maxY - scroll.contentView.bounds.height
            try #require(maximum > before.y + 1, "The synthetic content must actually be scrollable")
            scroll.contentView.scroll(to: CGPoint(x: before.x, y: min(maximum, before.y + 200)))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Self.settle(host)
            #expect(scroll.contentView.bounds.origin.y > before.y)
            #expect(scroll.convert(scroll.bounds, to: host) == frame)
            let examples: [(CostReportingPeriod, Int, Double?)] = [
                (.lastFiveHours, 1, nil),
                (.last24Hours, 2, nil),
                (.rolling(days: 7), 7, 1),
                (.rolling(days: 30), 30, 7),
                (.rolling(days: 90), 90, 15),
                (.monthToDate, 15, 3),
                (.allTime, 121, 31),
                (.lastFiveHours, 1, nil),
                (.rolling(days: 7), 7, 1),
            ]
            for (period, days, cost) in examples {
                sidebar.selection = period
                try await Self.settle(host)
                #expect(controller.selectedPeriod == period)
                #expect(controller.model.requestedDays == days)
                let group = try #require(controller.model.groups.first)
                #expect(controller.model.groups.count == 1)
                #expect(group.currencyCode == "USD")
                #expect(group.totalCost == cost)
                if period.rollingDuration != nil {
                    #expect(group.totalTokens == nil)
                    #expect(group.chartDomain == period.bounds(now: now, calendar: configuration.bucketCalendar))
                }
                #expect(sidebar.selection == period)
            }
        }
    }

    @Test(arguments: [true, false])
    func `sidebar binding filters quota samples and the selected timestamp domain`(
        showsTimeZoneControls: Bool) async throws
    {
        try await CodexBarLocalizationOverride.$appLanguage.withValue("en") {
            let settings = testSettingsStore(
                suiteName: "SpendDashboardWholePaneRangeInteraction",
                userDefaults: InMemoryUserDefaults(),
                config: testConfigWithAllProvidersDisabled())
            settings.configFileWatcher?.stop()
            enableTestProviders([.antigravity], settings: settings)
            settings.costUsageEnabled = true
            settings.preferredCurrencyCode = "USD"
            settings.costUsageBucketTimeZoneIdentifier = "UTC"
            let store = UsageStore(
                fetcher: UsageFetcher(environment: [:]),
                browserDetection: BrowserDetection(cacheTTL: 0),
                settings: settings,
                planUtilizationHistoryStore: PlanUtilizationHistoryStore(directoryURL: nil),
                startupBehavior: .testing,
                environmentBase: [:])
            store._test_providerRefreshOverride = { _ in
                Issue.record("Whole-pane range selection must not contact a provider")
            }
            store._test_widgetSnapshotSaveOverride = { _ in }
            let now = try #require(ISO8601DateFormatter().date(from: "2026-10-15T12:00:00Z"))
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
            let today = calendar.startOfDay(for: now)
            var entries = try [1, 10, 25, 60, 120].enumerated().map { index, offset in
                try PlanUtilizationHistoryEntry(
                    capturedAt: #require(calendar.date(byAdding: .day, value: -offset, to: today)),
                    usedPercent: Double((index + 1) * 10),
                    resetsAt: nil)
            }
            entries.append(contentsOf: [25.0, 24, 6, 5, 1, 0].enumerated().map { index, hours in
                PlanUtilizationHistoryEntry(
                    capturedAt: now.addingTimeInterval(-hours * 3600),
                    usedPercent: Double(60 + index),
                    resetsAt: nil)
            })
            entries.append(PlanUtilizationHistoryEntry(
                capturedAt: now.addingTimeInterval(0.001), usedPercent: 90, resetsAt: nil))
            // A zero-cadence pool preserves exactly these capture dates. No synthetic reset windows
            // or gap-fill samples can make the expected range counts ambiguous.
            store.planUtilizationHistory[.antigravity] = PlanUtilizationHistoryBuckets(unscoped: [
                PlanUtilizationSeriesHistory(name: .antigravityGemini, windowMinutes: 0, entries: entries),
            ])
            store.planUtilizationHistoryRevision &+= 1
            #expect(SpendPlanUsageSection(store: store).providers == [.antigravity])
            // Derive this from the same isolated settings as the actual pane's onAppear. No source
            // profile, provider transport, real history directory or Keychain is used by the loader.
            let configuration = SpendDashboardSource.configuration(settings: settings, store: store)
            let controller = SpendDashboardController(
                userDefaults: InMemoryUserDefaults(),
                requestBuilder: { mode in
                    SpendDashboardLoadRequest(
                        configuration: configuration,
                        capturedInputs: [],
                        unavailableSourceIDs: [],
                        codexRequests: [],
                        now: now,
                        force: mode.forcesLoader)
                },
                loader: { request in
                    SpendDashboardLoadResult(inputs: request.capturedInputs, failedSourceIDs: [])
                },
                nowProvider: { now })
            store.sharedSpendDashboardControllerStorage = controller
            defer {
                store.stopSharedSpendDashboardPublication()
                settings.configFileWatcher?.stop()
            }
            controller.selectPeriod(.rolling(days: 7))
            controller.update(configuration: configuration)
            controller.refreshDateWindow(now: now)
            let pane = SpendDashboardPane(
                settings: settings, store: store, showsTimeZoneControls: showsTimeZoneControls)
            let sidebar = pane.rangeSidebar
            let host = NSHostingView(rootView: pane
                .environment(\.cockpitPageActive, false)
                .environment(\.locale, Locale(identifier: "en_US")))
            host.frame = CGRect(x: 0, y: 0, width: 900, height: 1250)
            let window = NSWindow(
                contentRect: host.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer {
                window.contentView = nil
                window.close()
            }
            try await Self.settle(host)
            try await SpendDashboardStateWait.until { !controller.isRefreshing }
            let examples: [(CostReportingPeriod, Int)] = [
                (.lastFiveHours, 3),
                (.last24Hours, 5),
                (.rolling(days: 7), 7),
                (.rolling(days: 30), 9),
                (.rolling(days: 90), 10),
                (.monthToDate, 8),
                (.allTime, 11),
                (.lastFiveHours, 3),
                (.rolling(days: 7), 7),
            ]
            for (period, sampleCount) in examples {
                sidebar.selection = period
                try await Self.settle(host)
                #expect(controller.selectedPeriod == period)
                let section = SpendPlanUsageSection(store: store)
                let histories = section.displayedHistories(for: .antigravity)
                #expect(histories.flatMap(\.entries).count == sampleCount)
                let timeline = section.timeline(for: .antigravity).model
                #expect(timeline.points.count == sampleCount)
                let earliest = try #require(entries.map(\.capturedAt).min())
                let expectedBounds = period.bounds(now: now, calendar: calendar, earliest: earliest)
                let expectedEnd = try period.rollingDuration != nil
                    ? now : #require(calendar.date(byAdding: .day, value: 1, to: today))
                #expect(timeline.domain == expectedBounds.lowerBound...expectedEnd)
                if let duration = period.rollingDuration {
                    let expectedDates = duration == 5 * 3600 ? [5.0, 1, 0] : [24.0, 6, 5, 1, 0]
                    #expect(timeline.points.map(\.capturedAt)
                        == expectedDates.map { now.addingTimeInterval(-$0 * 3600) })
                }
            }
        }
    }

    private static func input(now: Date, calendar: Calendar) throws -> SpendDashboardModel.ProviderInput {
        let today = calendar.startOfDay(for: now)
        let distribution: [(Int, Double)] = [(1, 1), (10, 2), (25, 4), (60, 8), (120, 16)]
        let daily = try distribution.map { offset, cost in
            let day = try #require(calendar.date(byAdding: .day, value: -offset, to: today))
            return CostUsageDailyReport.Entry(
                date: CostUsageScanner.CostUsageDayRange.dayKey(from: day, calendar: calendar),
                inputTokens: 1000,
                outputTokens: 100,
                totalTokens: 1100,
                costUSD: cost,
                modelsUsed: ["synthetic-range-model"],
                modelBreakdowns: nil)
        }
        let snapshot = CostUsageTokenSnapshot(
            sessionTokens: 1100,
            sessionCostUSD: 1,
            last30DaysTokens: 5500,
            last30DaysCostUSD: 31,
            historyDays: 365,
            historyCoverageIsEstablished: true,
            costProvenance: .listPriceEstimate,
            daily: daily,
            updatedAt: now)
        return SpendDashboardModel.ProviderInput(
            provider: .cursor,
            displayName: "Synthetic range history",
            snapshot: snapshot)
    }

    private static func settle(_ host: NSView) async throws {
        for _ in 0..<3 {
            host.window?.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private enum SidebarFixtureError: Error {
        case missingContentScroll
    }

    private static func contentScroll(in host: NSView) -> NSScrollView? {
        func scrolls(in view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrolls(in: $0) }
        }
        return scrolls(in: host).filter { scroll in
            let frame = scroll.convert(scroll.bounds, to: host)
            return frame.minX >= SpendDashboardPeriodSidebar.width / 2 && scroll.documentView != nil
        }.max { $0.bounds.width < $1.bounds.width }
    }
}
