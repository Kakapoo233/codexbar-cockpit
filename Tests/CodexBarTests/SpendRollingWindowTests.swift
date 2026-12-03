import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

struct SpendRollingWindowTests {
    @Test(arguments: [CostReportingPeriod.lastFiveHours, .last24Hours])
    func `exact rolling totals include both endpoints and exclude older and future events`(
        period: CostReportingPeriod) throws
    {
        let window = period.bounds(now: Self.now, calendar: Self.calendar)
        let slices = [
            Self.slice(window.lowerBound.addingTimeInterval(-1), cost: 100),
            Self.slice(window.lowerBound, cost: 2),
            Self.slice(Self.now.addingTimeInterval(-3600), cost: 3),
            Self.slice(Self.now, cost: 5),
            Self.slice(Self.now.addingTimeInterval(1), cost: 200),
        ]
        let model = Self.build(Self.snapshot(slices: slices), period: period)
        let group = try #require(model.groups.first)
        #expect(model.rollingWindow == window)
        #expect(group.rollingWindow == window)
        #expect(group.chartDomain == window)
        #expect(group.totalCost == 10)
        #expect(group.totalTokens == 100)
        #expect(group.hourlyPoints.reduce(0) { $0 + $1.cost } == 10)
        #expect(model.selectedDay == nil)
        #expect(model.tokenActivity.isEmpty)
    }

    @Test
    func `full hours count once while coarse residuals at rolling boundaries stay excluded`() throws {
        let start = Self.now.addingTimeInterval(-5 * 3600)
        let startHour = try #require(Self.calendar.dateInterval(of: .hour, for: start)?.start)
        let middleHour = startHour.addingTimeInterval(3600)
        let currentHour = try #require(Self.calendar.dateInterval(of: .hour, for: Self.now)?.start)
        let snapshot = Self.snapshot(
            slices: [
                Self.slice(start.addingTimeInterval(60), cost: 2),
                Self.slice(middleHour.addingTimeInterval(60), cost: 3),
                Self.slice(currentHour.addingTimeInterval(60), cost: 4),
            ],
            hourly: [
                Self.hour(startHour, cost: 12),
                Self.hour(middleHour, cost: 8),
                Self.hour(currentHour, cost: 4),
            ])
        let group = try #require(Self.build(snapshot).groups.first)
        #expect(group.totalCost == 14)
        #expect(group.totalTokens == 140)
        #expect(group.hourlyPoints.map(\.cost) == [2, 8, 4])
        #expect(group.hasPartialCost)
        #expect(group.hasPartialTokens)
    }

    @Test
    func `legacy hourly totals omit both cut hours without proportional estimates`() throws {
        let startHour = try #require(Self.calendar.dateInterval(
            of: .hour,
            for: Self.now.addingTimeInterval(-5 * 3600))?.start)
        let currentHour = try #require(Self.calendar.dateInterval(of: .hour, for: Self.now)?.start)
        let group = try #require(Self.build(Self.snapshot(hourly: [
            Self.hour(startHour, cost: 100), Self.hour(startHour.addingTimeInterval(3600), cost: 2),
            Self.hour(currentHour, cost: 80),
        ])).groups.first)
        #expect(group.totalCost == 2)
        #expect(group.totalTokens == 20)
        #expect(group.hasPartialCost)
        #expect(group.hasPartialTokens)
        #expect(group.hourlyPoints.count == 1)
    }

    @Test
    func `daily and lifetime dimensions cannot become rolling spend or breakdowns`() throws {
        let entry = CostUsageDailyReport.Entry(
            date: "2026-12-03",
            inputTokens: 800,
            outputTokens: 200,
            totalTokens: 1000,
            costUSD: 100,
            modelsUsed: ["demo-model"],
            modelBreakdowns: [.init(
                modelName: "demo-model",
                costUSD: 100,
                totalTokens: 1000)])
        let snapshot = CostUsageTokenSnapshot(
            sessionTokens: 1000,
            sessionCostUSD: 100,
            last30DaysTokens: 1000,
            last30DaysCostUSD: 100,
            daily: [entry],
            projects: [.init(
                name: "Demo",
                path: "/demo",
                totalTokens: 1000,
                totalCostUSD: 100,
                daily: [entry],
                modelBreakdowns: entry.modelBreakdowns)],
            sessions: [.init(
                sessionID: "demo-session",
                lastActivity: Self.now,
                inputTokens: 800,
                cachedInputTokens: 0,
                outputTokens: 200,
                totalTokens: 1000,
                requestCount: 1,
                costUSD: 100,
                modelBreakdowns: entry.modelBreakdowns ?? [])],
            updatedAt: Self.now)
        let model = Self.build(snapshot)
        let group = try #require(model.groups.first)
        #expect(group.providers.map(\.id) == ["native"])
        #expect(group.totalCost == nil)
        #expect(group.totalTokens == nil)
        #expect(group.hourlyPoints.isEmpty)
        #expect(group.dailyPoints.isEmpty)
        #expect(group.dailySummaries.isEmpty)
        #expect(group.models.isEmpty)
        #expect(group.projects.isEmpty)
        #expect(group.sessions.isEmpty)
        #expect(group.tokenMix == CostUsageTokenMix())
        #expect(group.modelHistoryCompleteness == .incomplete)
        let chart = SpendTrendChartModel(group: group, section: .daily, day: nil)
        #expect(chart.emptyStateTitle(group: group, sourceID: nil) == L("Spend unavailable"))
    }

    @Test
    func `daily evidence absent from timed history keeps the known subtotal partial`() throws {
        let snapshot = Self.snapshot(
            slices: [Self.slice(
                Self.now.addingTimeInterval(-3600),
                cost: 2)],
            daily: [.init(
                date: "2026-12-03",
                inputTokens: nil,
                outputTokens: nil,
                totalTokens: 1000,
                costUSD: 100,
                modelsUsed: nil,
                modelBreakdowns: nil)])
        let group = try #require(Self.build(snapshot).groups.first)
        #expect(group.totalCost == 2)
        #expect(group.totalTokens == 20)
        #expect(group.hasPartialCost)
        #expect(group.hasPartialTokens)
    }

    @Test
    func `missing prices retain known costs and malformed token arithmetic stays unknown`() throws {
        let snapshot = Self.snapshot(slices: [
            .init(timestamp: Self.now.addingTimeInterval(-3600), totalTokens: Int.max, costUSD: 2),
            .init(timestamp: Self.now, totalTokens: 1, costUSD: nil),
        ])
        let group = try #require(Self.build(snapshot).groups.first)
        #expect(group.totalCost == 2)
        #expect(group.hasPartialCost)
        #expect(group.totalTokens == nil)
        #expect(group.hasPartialTokens)
    }

    @Test
    func `snapshot age and interrupted scans never claim complete rolling coverage`() throws {
        for snapshot in [
            Self.snapshot(
                slices: [Self.slice(
                    Self.now.addingTimeInterval(-3600),
                    cost: 2)],
                updatedAt: Self.now.addingTimeInterval(-30)),
            Self.snapshot(slices: [Self.slice(Self.now.addingTimeInterval(-3600), cost: 2)], partial: true),
        ] {
            let group = try #require(Self.build(snapshot).groups.first)
            #expect(group.totalCost == 2)
            #expect(group.hasPartialCost)
            #expect(group.hasPartialTokens)
        }
    }

    @Test
    func `same name subscriptions keep separate identities in rolling stacks and filtering`() throws {
        let snapshot = Self.snapshot(slices: [Self.slice(Self.now, cost: 2)])
        let inputs = ["account-a", "account-b"].map {
            SpendDashboardModel.ProviderInput(id: $0, provider: .codex, displayName: "Codex", snapshot: snapshot)
        }
        let model = SpendDashboardModel.build(
            inputs: inputs,
            reportingPeriod: .lastFiveHours,
            now: Self.now,
            calendar: Self.calendar)
        let group = try #require(model.groups.first)
        #expect(group.providers.count == 2)
        #expect(Set(group.hourlyPoints.map(\.sourceID)) == ["account-a", "account-b"])
        #expect(group.totalCost == 4)
        let isolated = SpendTrendChartModel(group: group, section: .daily, day: nil, sourceID: "account-b")
        #expect(isolated.total == 2)
        #expect(isolated.segments.allSatisfy { $0.sourceID == "account-b" && $0.start == 0 })
    }

    @Test(arguments: [CostReportingPeriod.lastFiveHours, .last24Hours])
    func `rolling trend keeps a continuous exact hourly domain across midnight`(period: CostReportingPeriod) throws {
        let window = period.bounds(now: Self.now, calendar: Self.calendar)
        let group = try #require(Self.build(Self.snapshot(slices: [
            Self.slice(window.lowerBound, cost: 2), Self.slice(Self.now, cost: 3),
        ]), period: period).groups.first)
        let chart = SpendTrendChartModel(group: group, section: .daily, day: Self.now)
        #expect(chart.unit == .hour)
        #expect(chart.section == .hourly)
        #expect(chart.domain == window)
        #expect(chart.total == 5)
        #expect(chart.hourlyTicks.first == window.lowerBound)
        #expect(chart.hourlyTicks.last == window.upperBound)
        #expect(chart.hourlyTicks == chart.hourlyTicks.sorted())
        #expect(chart.hourlyAxisText(Self.now).hasSuffix("02:30"))
        #expect(chart.hourlyAxisText(Self.now) != "24:00")
        #expect(chart.interval(at: window.lowerBound)?.start == window.lowerBound)
        #expect(chart.inspectionDate(at: window.lowerBound.addingTimeInterval(-1)) == nil)
        #expect(!chart.needsScrolling)
    }

    @Test(arguments: [CostReportingPeriod.lastFiveHours, .last24Hours])
    func `rolling hourly domains retain elapsed duration through daylight saving fall back`(
        period: CostReportingPeriod) throws
    {
        var calendar = Self.calendar
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-01T07:30:00Z"))
        let window = period.bounds(now: now, calendar: calendar)
        let snapshot = Self.snapshot(
            slices: [Self.slice(window.lowerBound, cost: 2), Self.slice(now, cost: 3)], updatedAt: now)
        let group = try #require(SpendDashboardModel.build(
            inputs: [.init(provider: .codex, displayName: "Codex", snapshot: snapshot)],
            reportingPeriod: period,
            now: now,
            calendar: calendar).groups.first)
        let chart = SpendTrendChartModel(group: group, section: .daily, day: nil)
        #expect(chart.domain.upperBound.timeIntervalSince(chart.domain.lowerBound) == period.rollingDuration)
        #expect(chart.hourlyTimeZoneText == "UTC-04:00 → UTC-05:00")
        #expect(chart.hourlyTicks == chart.hourlyTicks.sorted())
        #expect(Set(chart.hourlyTicks).count == chart.hourlyTicks.count)
        #expect(chart.total == 5)
    }

    @Test
    func `an exact event at the hour aligned upper boundary remains inspectable`() throws {
        let now = try #require(Self.calendar.dateInterval(of: .hour, for: Self.now)?.start)
        let group = try #require(SpendDashboardModel.build(
            inputs: [.init(provider: .codex, displayName: "Codex", snapshot: Self.snapshot(
                slices: [Self.slice(now, cost: 3)], updatedAt: now))],
            reportingPeriod: .lastFiveHours,
            now: now,
            calendar: Self.calendar).groups.first)
        let chart = SpendTrendChartModel(group: group, section: .daily, day: nil)
        #expect(chart.total == 3)
        #expect(chart.inspectionDate(at: now) == now)
        #expect(chart.bucket(at: now)?.total == 3)
    }

    private static func build(
        _ snapshot: CostUsageTokenSnapshot,
        period: CostReportingPeriod = .lastFiveHours) -> SpendDashboardModel
    {
        SpendDashboardModel.build(
            inputs: [.init(
                id: "native",
                provider: .codex,
                displayName: "Codex",
                snapshot: snapshot)],
            reportingPeriod: period,
            now: self.now,
            calendar: self.calendar,
            selectedDay: self.now)
    }

    private static func snapshot(
        slices: [CostUsageTimedEntry] = [],
        hourly: [CostUsageHourlyEntry] = [],
        daily: [CostUsageDailyReport.Entry] = [],
        updatedAt: Date = Self.now,
        partial: Bool = false) -> CostUsageTokenSnapshot
    {
        CostUsageTokenSnapshot(
            sessionTokens: nil,
            sessionCostUSD: nil,
            last30DaysTokens: nil,
            last30DaysCostUSD: nil,
            historyScanIsPartial: partial,
            daily: daily,
            hourly: hourly,
            quotaSlices: slices,
            updatedAt: updatedAt)
    }

    private static func slice(_ timestamp: Date, cost: Double) -> CostUsageTimedEntry {
        .init(timestamp: timestamp, totalTokens: Int(cost * 10), costUSD: cost)
    }

    private static func hour(_ timestamp: Date, cost: Double) -> CostUsageHourlyEntry {
        .init(hour: timestamp, totalTokens: Int(cost * 10), costUSD: cost)
    }

    private static let now = Date(timeIntervalSince1970: 1_796_265_000) // 2026-12-03 02:30 UTC
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }
}
