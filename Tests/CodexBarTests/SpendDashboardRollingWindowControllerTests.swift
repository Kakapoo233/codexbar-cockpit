import Foundation
import Observation
import Testing
@testable import CodexBar
@testable import CodexBarCore

@MainActor
struct SpendDashboardRollingWindowControllerTests {
    @Test(arguments: [CostReportingPeriod.lastFiveHours, .last24Hours])
    func `short selections persist independently of day based collector preferences`(_ period: CostReportingPeriod) {
        let defaults = InMemoryUserDefaults(values: [
            "settingsSpendDashboardDays": 7,
            CostReportingPeriod.defaultsKey: CostReportingPeriod.allTime.rawValue,
        ])
        let clock = LockIsolated(Self.now)
        let controller = Self.controller(defaults: defaults, clock: clock)

        #expect(controller.selectedPeriod == .rolling(days: 7))
        controller.selectPeriod(period)
        let restored = Self.controller(defaults: defaults, clock: clock)

        #expect(defaults.string(forKey: "settingsSpendDashboardPeriod") == period.rawValue)
        #expect(restored.selectedPeriod == period)
        #expect(defaults.string(forKey: CostReportingPeriod.defaultsKey) == CostReportingPeriod.allTime.rawValue)
        #expect(defaults.integer(forKey: "settingsSpendDashboardDays") == 7)
    }

    @Test(arguments: [CostReportingPeriod.lastFiveHours, .last24Hours])
    func `selection and clock ticks project current bounds without loading or filtering shared history`(
        _ period: CostReportingPeriod) async throws
    {
        let clock = LockIsolated(Self.now)
        let requests = LockIsolated(0)
        let loads = LockIsolated(0)
        let input = try Self.input(period: period, now: Self.now)
        let controller = Self.controller(clock: clock, input: input, requests: requests, loads: loads)
        controller.update(configuration: Self.configuration)
        await Self.waitUntil { !controller.isRefreshing }
        let publication = controller.publication
        let generation = controller.generation
        let snapshotLoadedAt = controller.dashboardSnapshotLoadedAt

        let selectedAt = Self.now.addingTimeInterval(60)
        clock.setValue(selectedAt)
        controller.selectPeriod(period)
        let selectedGroup = try #require(controller.model.groups.first)
        #expect(selectedGroup.chartDomain == period.bounds(now: selectedAt, calendar: Self.calendar))
        #expect(selectedGroup.totalCost == 6)
        #expect(controller.reportingDate == selectedAt)

        let tickedAt = selectedAt.addingTimeInterval(60)
        clock.setValue(tickedAt)
        controller.refreshRollingWindow()
        let tickedGroup = try #require(controller.model.groups.first)
        #expect(tickedGroup.chartDomain == period.bounds(now: tickedAt, calendar: Self.calendar))
        #expect(tickedGroup.totalCost == 4)
        #expect(controller.reportingDate == tickedAt)
        #expect(requests.value == 1)
        #expect(loads.value == 1)
        #expect(controller.generation == generation)
        #expect(controller.dashboardSnapshotLoadedAt == snapshotLoadedAt)
        #expect(controller.publication.revision == publication.revision)
        #expect(controller.publication.loadedAt == publication.loadedAt)
        #expect(controller.publication.inputs.first?.snapshot == input.snapshot)

        let calendarProjection = CockpitUsageProjection(controller: controller, nowProvider: { clock.value })
        let calendarGroup = try #require(calendarProjection.calendarModel.groups.first)
        #expect(calendarGroup.totalCost == 15)
        #expect(calendarGroup.chartDomain.lowerBound < tickedGroup.chartDomain.lowerBound)
        #expect(controller.selectedPeriod == period)
    }

    @Test
    func `short clock crossing midnight keeps source refresh and publication unchanged`() async throws {
        let now = try #require(ISO8601DateFormatter().date(from: "2026-07-16T23:59:30Z"))
        let clock = LockIsolated(now)
        let requests = LockIsolated(0)
        let loads = LockIsolated(0)
        let controller = try Self.controller(
            clock: clock,
            input: Self.input(period: .lastFiveHours, now: now),
            requests: requests,
            loads: loads)
        controller.update(configuration: Self.configuration)
        await Self.waitUntil { !controller.isRefreshing }
        controller.selectPeriod(.lastFiveHours)
        let revision = controller.publication.revision
        let generation = controller.generation

        let afterMidnight = now.addingTimeInterval(60)
        clock.setValue(afterMidnight)
        controller.refreshRollingWindow()

        #expect(controller.model.groups.first?.chartDomain ==
            CostReportingPeriod.lastFiveHours.bounds(now: afterMidnight, calendar: Self.calendar))
        #expect(controller.reportingDate == afterMidnight)
        #expect(requests.value == 1)
        #expect(loads.value == 1)
        #expect(controller.generation == generation)
        #expect(controller.publication.revision == revision)
        #expect(controller.publication.loadedAt == now)
    }

    @Test
    func `short clock remains observable with cost collection disabled`() {
        let clock = LockIsolated(Self.now)
        let controller = Self.controller(clock: clock)
        controller.update(configuration: SpendDashboardConfiguration(
            costUsageEnabled: false,
            providerIDs: [],
            codexAccountIdentities: []))
        controller.selectPeriod(.last24Hours)
        let changed = LockIsolated(false)
        withObservationTracking {
            _ = controller.reportingDate
        } onChange: {
            changed.setValue(true)
        }

        let tickedAt = Self.now.addingTimeInterval(60)
        clock.setValue(tickedAt)
        controller.refreshRollingWindow()

        #expect(changed.value)
        #expect(controller.reportingDate == tickedAt)
        #expect(controller.model.groups.isEmpty)
        #expect(!controller.isRefreshing)
    }

    @Test
    func `short clock tick leaves day based selections unchanged`() async throws {
        let clock = LockIsolated(Self.now)
        let requests = LockIsolated(0)
        let loads = LockIsolated(0)
        let controller = try Self.controller(
            clock: clock,
            input: Self.input(period: .lastFiveHours, now: Self.now),
            requests: requests,
            loads: loads)
        controller.update(configuration: Self.configuration)
        await Self.waitUntil { !controller.isRefreshing }
        controller.selectPeriod(.rolling(days: 7))
        let model = controller.model
        let revision = controller.publication.revision

        clock.setValue(Self.now.addingTimeInterval(86400))
        controller.refreshRollingWindow()

        #expect(controller.model == model)
        #expect(controller.publication.revision == revision)
        #expect(requests.value == 1)
        #expect(loads.value == 1)
    }

    @Test
    func `finishing an older load preserves the latest short window clock`() async throws {
        let clock = LockIsolated(Self.now)
        let input = try Self.input(period: .lastFiveHours, now: Self.now)
        let gate = SpendRollingWindowLoadGate()
        let controller = SpendDashboardController(
            userDefaults: InMemoryUserDefaults(),
            requestBuilder: { _ in Self.request(now: clock.value) },
            loader: { _ in
                await gate.suspend()
                return SpendDashboardLoadResult(inputs: [input], failedSourceIDs: [])
            },
            nowProvider: { clock.value })
        controller.selectPeriod(.lastFiveHours)
        controller.update(configuration: Self.configuration)
        for _ in 0..<1000 {
            if await gate.isSuspended { break }
            await Task.yield()
        }
        try #require(await gate.isSuspended)

        let tickedAt = Self.now.addingTimeInterval(120)
        clock.setValue(tickedAt)
        controller.refreshRollingWindow()
        await gate.resume()
        await Self.waitUntil { !controller.isRefreshing }

        #expect(controller.model.groups.first?.chartDomain ==
            CostReportingPeriod.lastFiveHours.bounds(now: tickedAt, calendar: Self.calendar))
        #expect(controller.model.groups.first?.totalCost == 4)
        #expect(controller.reportingDate == tickedAt)
        #expect(controller.publication.loadedAt == Self.now)
    }

    private static func controller(
        defaults: UserDefaults = InMemoryUserDefaults(),
        clock: LockIsolated<Date>,
        input: SpendDashboardModel.ProviderInput? = nil,
        requests: LockIsolated<Int> = LockIsolated(0),
        loads: LockIsolated<Int> = LockIsolated(0)) -> SpendDashboardController
    {
        SpendDashboardController(
            userDefaults: defaults,
            requestBuilder: { _ in
                requests.setValue(requests.value + 1)
                return Self.request(now: clock.value)
            },
            loader: { _ in
                loads.setValue(loads.value + 1)
                return SpendDashboardLoadResult(inputs: input.map { [$0] } ?? [], failedSourceIDs: [])
            },
            nowProvider: { clock.value })
    }

    private static func request(now: Date) -> SpendDashboardLoadRequest {
        SpendDashboardLoadRequest(
            configuration: self.configuration,
            capturedInputs: [],
            unavailableSourceIDs: [],
            codexRequests: [],
            now: now,
            force: false)
    }

    private static func input(period: CostReportingPeriod, now: Date) throws -> SpendDashboardModel.ProviderInput {
        let duration = try #require(period.rollingDuration)
        let slices = [
            CostUsageTimedEntry(timestamp: now.addingTimeInterval(-duration + 30), totalTokens: 100, costUSD: 1),
            CostUsageTimedEntry(timestamp: now.addingTimeInterval(-duration + 90), totalTokens: 200, costUSD: 2),
            CostUsageTimedEntry(timestamp: now.addingTimeInterval(-3600), totalTokens: 400, costUSD: 4),
            CostUsageTimedEntry(timestamp: now.addingTimeInterval(-40 * 86400), totalTokens: 800, costUSD: 8),
        ]
        let daily = Dictionary(grouping: slices) {
            CostUsageLocalDay.key(from: $0.timestamp, calendar: Self.calendar)
        }.map { day, values in
            CostUsageDailyReport.Entry(
                date: day,
                inputTokens: nil,
                outputTokens: nil,
                totalTokens: values.reduce(0) { $0 + ($1.totalTokens ?? 0) },
                costUSD: values.reduce(0) { $0 + ($1.costUSD ?? 0) },
                modelsUsed: nil,
                modelBreakdowns: nil)
        }.sorted { $0.date < $1.date }
        return SpendDashboardModel.ProviderInput(
            provider: .codex,
            displayName: "Synthetic rolling history",
            snapshot: CostUsageTokenSnapshot(
                sessionTokens: nil,
                sessionCostUSD: nil,
                last30DaysTokens: 1500,
                last30DaysCostUSD: 15,
                historyDays: 90,
                daily: daily,
                quotaSlices: slices,
                updatedAt: now))
    }

    private static let now = Date(timeIntervalSince1970: 1_784_157_000)
    private static let configuration = SpendDashboardConfiguration(
        costUsageEnabled: true,
        providerIDs: [UsageProvider.codex.rawValue],
        codexAccountIdentities: [],
        bucketTimeZoneIdentifier: "UTC")
    private static var calendar: Calendar {
        CostUsageBucketTimeZone.calendar(identifier: "UTC")
    }

    private static func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<1000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("Timed out waiting for rolling window controller")
    }
}

private actor SpendRollingWindowLoadGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var isSuspended = false

    func suspend() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.isSuspended = true
        }
    }

    func resume() {
        self.continuation?.resume()
        self.continuation = nil
    }
}
