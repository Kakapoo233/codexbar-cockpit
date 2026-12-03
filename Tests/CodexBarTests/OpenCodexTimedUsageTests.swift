import Foundation
import Testing
@testable import CodexBar
@testable import CodexBarCore

struct OpenCodexTimedUsageTests {
    @Test(arguments: ["UTC", "America/Los_Angeles", "Asia/Kathmandu"])
    func `exact slices follow deduplicated window entries without rounding event times`(_ zone: String) throws {
        let calendar = CostUsageBucketTimeZone.calendar(identifier: zone)
        let now = try Self.now()
        let start = calendar.startOfDay(for: now)
        let replacementTime = now.addingTimeInterval(-900.125)
        let snapshot = Self.snapshot(
            entries: [
                Self.entry(id: "outside", timestamp: start.addingTimeInterval(-0.001), tokens: 100),
                Self.entry(id: "start", timestamp: start, tokens: 2),
                Self.entry(id: "replaced", timestamp: now.addingTimeInterval(-7200), tokens: 100),
                Self.entry(id: "replaced", timestamp: replacementTime, tokens: 3),
                Self.entry(id: "same-time", timestamp: replacementTime, tokens: 5),
                Self.entry(id: "now", timestamp: now, tokens: 7),
                Self.entry(id: "future", timestamp: now.addingTimeInterval(0.001), tokens: 100),
            ],
            now: now,
            historyDays: 1,
            calendar: calendar)

        #expect(snapshot.quotaSlices.map(\.timestamp) == [start, replacementTime, now])
        #expect(snapshot.quotaSlices.map(\.totalTokens) == [2, 8, 7])
        #expect(snapshot.quotaSlices.map(\.costUSD) == [2, 8, 7])
        #expect(snapshot.quotaSlices.allSatisfy { $0.tokensAreComplete && $0.costIsComplete })
        #expect(snapshot.last30DaysTokens == 17)
        #expect(snapshot.last30DaysCostUSD == 17)
        #expect(snapshot.last30DaysRequests == 4)
        #expect(snapshot.hourly.compactMap(\.totalTokens).reduce(0, +) == 17)
        #expect(snapshot.hourly.compactMap(\.costUSD).reduce(0, +) == 17)
        #expect(snapshot.daily.compactMap(\.totalTokens).reduce(0, +) == 17)
        #expect(snapshot.sessions.first?.requestCount == 4)
    }

    @Test(arguments: [CostReportingPeriod.lastFiveHours, .last24Hours])
    func `OpenCodex exact boundary events survive aggregation into rolling dashboard totals`(
        _ period: CostReportingPeriod) throws
    {
        let calendar = CostUsageBucketTimeZone.calendar(identifier: "America/Los_Angeles")
        // The second 01:30 during the fall-back transition distinguishes elapsed time from local clock arithmetic.
        let now = try Self.now()
        let bounds = period.bounds(now: now, calendar: calendar)
        let firstInside = bounds.lowerBound.addingTimeInterval(0.001)
        let snapshot = Self.snapshot(
            entries: [
                Self.entry(id: "before", timestamp: bounds.lowerBound.addingTimeInterval(-0.001), tokens: 1),
                Self.entry(id: "lower", timestamp: bounds.lowerBound, tokens: 2),
                Self.entry(id: "replaced", timestamp: bounds.lowerBound.addingTimeInterval(-3600), tokens: 128),
                Self.entry(id: "replaced", timestamp: firstInside, tokens: 4),
                Self.entry(id: "near-end", timestamp: now.addingTimeInterval(-0.001), tokens: 8),
                Self.entry(id: "upper", timestamp: now, tokens: 16),
                Self.entry(id: "future", timestamp: now.addingTimeInterval(0.001), tokens: 32),
            ],
            now: now,
            historyDays: 3,
            calendar: calendar)
        let group = try #require(SpendDashboardModel.build(
            inputs: [.init(
                id: SpendDashboardModel.openCodexSourceID,
                provider: .codex,
                displayName: "Synthetic OpenCodex",
                snapshot: snapshot,
                sourceKind: .openCodex)],
            reportingPeriod: period,
            now: now,
            calendar: calendar).groups.first)

        #expect(snapshot.quotaSlices.count == 5)
        #expect(snapshot.quotaSlices.map(\.timestamp).contains(firstInside))
        #expect(snapshot.last30DaysTokens == 31)
        #expect(snapshot.last30DaysCostUSD == 31)
        #expect(group.chartDomain == bounds)
        #expect(group.totalTokens == 30)
        #expect(group.totalCost == 30)
        #expect(group.providers.first?.tokensAreLowerBound == false)
        #expect(group.providers.first?.costIsLowerBound == false)
    }

    @Test
    func `coincident known and unreported events preserve exact partial subtotals`() throws {
        let now = try Self.now()
        let snapshot = Self.snapshot(
            entries: [
                Self.entry(id: "known", timestamp: now, tokens: 3),
                Self.entry(id: "pending", timestamp: now, tokens: nil),
            ],
            now: now,
            historyDays: 7,
            calendar: CostUsageBucketTimeZone.calendar(identifier: "UTC"))
        let slice = try #require(snapshot.quotaSlices.first)

        #expect(snapshot.quotaSlices.count == 1)
        #expect(slice.timestamp == now)
        #expect(slice.totalTokens == 3)
        #expect(slice.costUSD == 3)
        #expect(!slice.tokensAreComplete)
        #expect(!slice.costIsComplete)
        #expect(snapshot.hourly.first?.totalTokens == slice.totalTokens)
        #expect(snapshot.hourly.first?.costUSD == slice.costUSD)
        #expect(snapshot.hourly.first?.tokensAreComplete == slice.tokensAreComplete)
        #expect(snapshot.hourly.first?.costIsComplete == slice.costIsComplete)
    }

    private static func now() throws -> Date {
        try #require(ISO8601DateFormatter().date(from: "2026-11-01T09:30:00Z")).addingTimeInterval(0.375)
    }

    private static func entry(id: String, timestamp: Date, tokens: Int?) -> OpenCodexUsageEntry {
        OpenCodexUsageEntry(
            requestID: id,
            timestamp: timestamp,
            provider: "openai",
            model: "synthetic-timed-model",
            usageStatus: tokens == nil ? .unreported : .reported,
            conversationID: "synthetic-conversation",
            usage: tokens.map { OpenCodexTokenUsage(inputTokens: $0, outputTokens: 0, totalTokens: $0) },
            totalTokens: tokens)
    }

    private static func snapshot(
        entries: [OpenCodexUsageEntry],
        now: Date,
        historyDays: Int,
        calendar: Calendar) -> CostUsageTokenSnapshot
    {
        OpenCodexUsageAggregator.snapshot(
            entries: entries,
            now: now,
            historyDays: historyDays,
            calendar: calendar,
            customPricing: .init(
                entries: ["synthetic-timed-model": .init(input: 1_000_000, output: 1_000_000)],
                fingerprint: "synthetic-timed-pricing"),
            modelsDevCatalog: .init(providers: [:]),
            customPricingOverlay: .empty)
    }
}
