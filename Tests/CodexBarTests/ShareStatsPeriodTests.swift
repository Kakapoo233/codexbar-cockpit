import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

struct ShareStatsPeriodTests {
    @MainActor
    @Test(arguments: [5, 24])
    func `rolling share period uses elapsed hours and retains its exact endpoint`(hours: Int) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        // A 24-hour window crosses the DST change and touches three civil dates.
        let end = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 3, day: 9, hour: 0, minute: 30)))
        let window = end.addingTimeInterval(-Double(hours) * 3600)...end
        let snapshot = CostUsageTokenSnapshot(
            sessionTokens: nil,
            sessionCostUSD: nil,
            last30DaysTokens: 10,
            last30DaysCostUSD: 2,
            daily: [.init(
                date: "2026-03-09",
                inputTokens: 5,
                outputTokens: 5,
                totalTokens: 10,
                costUSD: 2,
                modelsUsed: nil,
                modelBreakdowns: nil)],
            updatedAt: end)
        let dayModel = SpendDashboardModel.build(
            inputs: [.init(provider: .codex, displayName: "Codex", snapshot: snapshot)],
            requestedDays: 1,
            now: end,
            calendar: calendar)
        let payload = try #require(ShareStatsBuilder.make(model: SpendDashboardModel(
            requestedDays: 1,
            groups: dayModel.groups,
            rollingWindow: window)))

        #expect(payload.rollingWindow == window)
        #expect(payload.periodEnd == end)
        #expect(payload.periodEndTimeZone == calendar.timeZone)
        #expect(payload.totalTokens == 10)
        #expect(payload.providers.first?.totalTokens == 10)
        #expect(payload.currencies.first?.estimatedCost == 2)
        #expect(!ShareStatsFormatting.isAllTime(payload))
        let duration = try #require(ShareStatsFormatting.rollingDuration(payload))
        #expect(duration.contains(String(hours)))
        let text = ShareStatsFormatting.text(payload)
        #expect(text.hasPrefix(L("mcp_window", duration)))
        #expect(text.contains("10 tracked tokens"))
        #expect(!text.contains("last 1 days"))
        #expect(!text.contains("coverage"))
        #expect(!text.contains("/1 days"))
        let endpoint = ShareStatsFormatting.dataThrough(payload)
        #expect(endpoint != ShareStatsFormatting.dataThrough(end, calendar: calendar))
        #expect(text.contains("Data through \(endpoint)"))
        #expect(ShareStatsExporter.defaultFilename(payload) == "codexbar-subscriptions-last-\(hours)-hours.png")
    }

    @Test
    func `rolling share partial costs remain qualified without civil day coverage ratios`() {
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        let payload = ShareStatsPayload(
            days: 1,
            periodEnd: end,
            providers: [.init(
                provider: .codex,
                providerName: "Codex",
                subscriptionName: nil,
                currencyCode: "USD",
                totalTokens: 10,
                estimatedCost: 2,
                coveredDayCount: 3)],
            topModels: [],
            currencies: [.init(currencyCode: "USD", estimatedCost: 2, coveredDayCount: 3, isPartial: true)],
            totalTokens: 10,
            hasPartialTokens: true,
            rollingWindow: end.addingTimeInterval(-24 * 3600)...end)
        let text = ShareStatsFormatting.text(payload)
        #expect(text.contains("~10 tracked tokens (partial)"))
        #expect(text.contains("USD: $2.00 estimated (partial)"))
        #expect(!text.contains("3/1"))
        #expect(!text.contains("coverage"))
    }

    @MainActor
    @Test(arguments: [
        ("UTC", 9, 16),
        ("Pacific/Kiritimati", 9, 16),
        ("America/Los_Angeles", 9, 16),
        ("America/Los_Angeles", 3, 8),
        ("America/Los_Angeles", 11, 1),
        ("America/Santiago", 9, 6),
        ("UTC", 12, 31),
    ])
    func `share date names the last included reporting day`(dateCase: (String, Int, Int)) throws {
        let (zone, month, day) = dateCase
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: zone))
        let now = try #require(calendar.date(from: DateComponents(
            year: 2026,
            month: month,
            day: day,
            hour: 12)))
        let today = calendar.startOfDay(for: now)
        let dayInterval = try #require(calendar.dateInterval(of: .day, for: now))
        let dayKey = String(format: "2026-%02d-%02d", month, day)
        let snapshot = CostUsageTokenSnapshot(
            sessionTokens: nil,
            sessionCostUSD: nil,
            last30DaysTokens: 10,
            last30DaysCostUSD: 2,
            daily: [.init(
                date: dayKey,
                inputTokens: 5,
                outputTokens: 5,
                totalTokens: 10,
                costUSD: 2,
                modelsUsed: nil,
                modelBreakdowns: nil)],
            updatedAt: now)
        let model = SpendDashboardModel.build(
            inputs: [.init(provider: .codex, displayName: "Codex", snapshot: snapshot)],
            requestedDays: 30,
            now: now,
            calendar: calendar)
        let group = try #require(model.groups.first)
        let payload = try #require(ShareStatsBuilder.make(model: model))

        // Chart width includes the next midnight; the human-facing date must not.
        #expect(group.chartDomain.upperBound == dayInterval.end)
        #expect(payload.periodEnd == today)
        #expect(payload.periodEnd < group.chartDomain.upperBound)
        #expect(payload.periodEndTimeZone == calendar.timeZone)
        #expect(payload.totalTokens == 10)
        #expect(payload.currencies.first?.estimatedCost == 2)
        let label = ShareStatsFormatting.dataThrough(payload)
        // Check the rendered civil date independently of the formatter under test.
        let dateReader = DateFormatter()
        // Test processes select English app resources, independent of the host's regional preferences.
        dateReader.locale = Locale(identifier: "en")
        dateReader.calendar = calendar
        dateReader.timeZone = calendar.timeZone
        dateReader.setLocalizedDateFormatFromTemplate("MMM d, yyyy")
        let renderedDate = try #require(dateReader.date(from: label))
        let renderedDay = calendar.dateComponents([.year, .month, .day], from: renderedDate)
        #expect(renderedDay == DateComponents(year: 2026, month: month, day: day))
        #expect(ShareStatsFormatting.text(payload).contains("Data through \(label)"))

        if zone == "America/Los_Angeles", month == 9, day == 16,
           let directory = ProcessInfo.processInfo.environment["CODEXBAR_SHARE_STATS_SCREENSHOT_DIR"]
        {
            let output = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            // Reproduce the old builder and formatter inputs through the same production renderer.
            let before = ShareStatsPayload(
                days: payload.days,
                periodEnd: group.chartDomain.upperBound,
                providers: payload.providers,
                topModels: payload.topModels,
                currencies: payload.currencies,
                totalTokens: payload.totalTokens,
                hasPartialTokens: payload.hasPartialTokens)
            #expect(ShareStatsFormatting.dataThrough(before)
                == ShareStatsFormatting.dataThrough(group.chartDomain.upperBound))
            #expect(ShareStatsFormatting.dataThrough(before) != ShareStatsFormatting.dataThrough(payload))
            for (name, snapshot) in [("before", before), ("after", payload)] {
                let png = try #require(ShareStatsRenderer.pngData(for: snapshot))
                try png.write(to: output.appendingPathComponent("share-period-date-\(name).png"), options: .atomic)
            }
        }
    }
}
