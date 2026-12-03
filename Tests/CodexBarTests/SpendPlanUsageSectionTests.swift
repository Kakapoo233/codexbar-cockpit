import CodexBarCore
import Foundation
import Observation
import Testing
@testable import CodexBar

@MainActor
struct SpendPlanUsageSectionTests {
    @Test(arguments: [CostReportingPeriod.rolling(days: 7), .lastFiveHours, .last24Hours])
    func `new quota samples follow the current clock while cost tracking is disabled`(
        period: CostReportingPeriod) throws
    {
        let settings = testSettingsStore(
            suiteName: "SpendPlanUsageCurrentClock",
            userDefaults: InMemoryUserDefaults(),
            config: testConfigWithAllProvidersDisabled())
        defer { settings.configFileWatcher?.stop() }
        settings.costUsageEnabled = false
        enableTestProviders([.antigravity], settings: settings)
        let store = UsageStore(
            fetcher: UsageFetcher(environment: [:]),
            browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings,
            planUtilizationHistoryStore: PlanUtilizationHistoryStore(directoryURL: nil),
            startupBehavior: .testing,
            environmentBase: [:])
        let initial = try #require(ISO8601DateFormatter().date(from: "2026-10-15T12:00:00Z"))
        let clock = LockIsolated(initial)
        let controller = SpendDashboardController(
            userDefaults: InMemoryUserDefaults(),
            requestBuilder: { _ in fatalError("Disabled cost tracking must not load a provider") },
            nowProvider: { clock.value })
        store.sharedSpendDashboardControllerStorage = controller
        defer { store.stopSharedSpendDashboardPublication() }
        controller.update(configuration: SpendDashboardConfiguration(
            costUsageEnabled: false,
            providerIDs: ["antigravity"],
            codexAccountIdentities: [],
            bucketTimeZoneIdentifier: "UTC"))
        controller.refreshDateWindow(now: initial)
        controller.selectPeriod(period)
        let entries = [0.0, 1.0, 3.0].map { seconds in
            PlanUtilizationHistoryEntry(
                capturedAt: initial.addingTimeInterval(seconds), usedPercent: seconds, resetsAt: nil)
        }
        store.planUtilizationHistory[.antigravity] = PlanUtilizationHistoryBuckets(unscoped: [
            PlanUtilizationSeriesHistory(name: .antigravityGemini, windowMinutes: 0, entries: [entries[0]]),
        ])
        let section = SpendPlanUsageSection(store: store)
        let published = LockIsolated(false)
        withObservationTracking {
            _ = section.displayedHistories(for: .antigravity)
            _ = section.timeline(for: .antigravity).model
        } onChange: {
            published.setValue(true)
        }
        let costModel = controller.model
        let publicationRevision = controller.publication.revision
        let generation = controller.generation
        let updatedAt = initial.addingTimeInterval(2)
        clock.setValue(updatedAt)
        store.planUtilizationHistory[.antigravity] = PlanUtilizationHistoryBuckets(unscoped: [
            PlanUtilizationSeriesHistory(name: .antigravityGemini, windowMinutes: 0, entries: entries),
        ])
        store.planUtilizationHistoryRevision &+= 1
        let displayed = section.displayedHistories(for: .antigravity)
        let timeline = section.timeline(for: .antigravity).model

        #expect(published.value)
        #expect(displayed.first?.entries == Array(entries.prefix(2)))
        #expect(timeline.points.map(\.capturedAt) == entries.prefix(2).map(\.capturedAt))
        #expect(controller.reportingDate == updatedAt)
        #expect(controller.model == costModel)
        #expect(controller.publication.revision == publicationRevision)
        #expect(controller.generation == generation)
        #expect(!controller.isRefreshing)

        if period.rollingDuration != nil {
            let calendar = CostUsageBucketTimeZone.calendar(identifier: "UTC")
            #expect(timeline.domain == period.bounds(now: updatedAt, calendar: calendar))
            let ticked = LockIsolated(false)
            withObservationTracking {
                _ = section.timeline(for: .antigravity).model.domain
            } onChange: {
                ticked.setValue(true)
            }
            let historyRevision = store.planUtilizationHistoryRevision
            let tickedAt = initial.addingTimeInterval(62)
            clock.setValue(tickedAt)
            controller.refreshRollingWindow()
            let advancedTimeline = section.timeline(for: .antigravity).model

            #expect(ticked.value)
            #expect(advancedTimeline.domain == period.bounds(now: tickedAt, calendar: calendar))
            #expect(advancedTimeline.points.map(\.capturedAt) == entries.map(\.capturedAt))
            #expect(store.planUtilizationHistoryRevision == historyRevision)
            #expect(controller.publication.revision == publicationRevision)
            #expect(controller.generation == generation)
        }
    }

    @Test
    func `quota history remains available without cost tracking and follows enabled providers`() {
        let settings = testSettingsStore(
            suiteName: "SpendPlanUsageSectionTests",
            userDefaults: InMemoryUserDefaults(),
            config: testConfigWithAllProvidersDisabled())
        defer { settings.configFileWatcher?.stop() }
        settings.costUsageEnabled = false
        settings.historicalTrackingEnabled = false
        enableTestProviders([.codex], settings: settings)
        let store = UsageStore(
            fetcher: UsageFetcher(environment: [:]),
            browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings,
            planUtilizationHistoryStore: PlanUtilizationHistoryStore(directoryURL: nil),
            startupBehavior: .testing,
            environmentBase: [:])
        let section = SpendPlanUsageSection(store: store)
        #expect(section.providers.contains(.codex))
        #expect(!section.providers.contains(.claude))
        #expect(!settings.costUsageEnabled)
        settings.setProviderEnabled(
            provider: .codex, metadata: ProviderDescriptorRegistry.descriptor(for: .codex).metadata, enabled: false)
        #expect(!section.providers.contains(.codex))
    }

    @Test
    func `history publication invalidates an already displayed quota section`() {
        let settings = testSettingsStore(
            suiteName: "SpendPlanUsageSectionObservation",
            userDefaults: InMemoryUserDefaults(),
            config: testConfigWithAllProvidersDisabled())
        defer { settings.configFileWatcher?.stop() }
        enableTestProviders([.codex], settings: settings)
        let store = UsageStore(
            fetcher: UsageFetcher(environment: [:]),
            browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings,
            planUtilizationHistoryStore: PlanUtilizationHistoryStore(directoryURL: nil),
            startupBehavior: .testing,
            environmentBase: [:])
        let section = SpendPlanUsageSection(store: store)
        let changed = LockIsolated(false)
        withObservationTracking {
            _ = section.providers
        } onChange: {
            changed.setValue(true)
        }

        #expect(!changed.value)
        store.planUtilizationHistoryRevision &+= 1
        #expect(changed.value)
        #expect(section.providers.contains(.codex))
    }
}
