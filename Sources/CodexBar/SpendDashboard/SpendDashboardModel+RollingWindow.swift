import CodexBarCore
import Foundation

extension SpendDashboardModel {
    /// A missing metric preserves its known subtotal; malformed values and arithmetic overflow do not.
    private struct RollingTotals {
        var tokens = 0
        var cost = 0.0
        var sawTokens = false
        var sawCost = false
        var validTokens = true
        var validCost = true
        var completeTokens = true
        var completeCost = true

        var totalTokens: Int? {
            self.validTokens && self.sawTokens ? self.tokens : nil
        }

        var totalCost: Double? {
            self.validCost && self.sawCost ? self.cost : nil
        }

        mutating func add(
            tokens: Int?,
            cost: Double?,
            completeTokens: Bool = true,
            completeCost: Bool = true)
        {
            self.completeTokens = self.completeTokens && completeTokens && tokens != nil
            self.completeCost = self.completeCost && completeCost && cost != nil
            if let tokens {
                let addition = self.tokens.addingReportingOverflow(tokens)
                self.validTokens = self.validTokens && tokens >= 0 && !addition.overflow
                if self.validTokens { self.tokens = addition.partialValue }
                self.sawTokens = true
            }
            if let cost {
                let addition = self.cost + cost
                self.validCost = self.validCost && cost.isFinite && cost >= 0 && addition.isFinite
                if self.validCost { self.cost = addition }
                self.sawCost = true
            }
        }

        mutating func merge(_ other: Self) {
            self.add(
                tokens: other.validTokens ? other.totalTokens : -1,
                cost: other.validCost ? other.totalCost : -1,
                completeTokens: other.completeTokens,
                completeCost: other.completeCost)
        }
    }

    private struct RollingHour {
        var exact = RollingTotals()
        var selected = RollingTotals()
        var hourly: RollingTotals?
        var hasExact = false
        var hasSelectedExact = false

        /// Native scanners publish both views of the same events. A full hour uses the hourly
        /// aggregate once; an edge uses only its timestamped events, never a fraction of the hour.
        var represented: RollingTotals {
            guard let hourly else { return self.exact }
            var result = RollingTotals()
            let tokens = hourly.sawTokens ? hourly.totalTokens : self.exact.totalTokens
            let cost = hourly.sawCost ? hourly.totalCost : self.exact.totalCost
            let tokenConflict = !hourly.validTokens || !self.exact.validTokens
                || (hourly.totalTokens.map { self.exact.tokens > $0 } ?? false)
            let costConflict = !hourly.validCost || !self.exact.validCost
                || (hourly.totalCost.map {
                    self.exact.cost > $0 && !SpendDashboardModel.costsMatch(self.exact.cost, $0)
                } ?? false)
            result.add(
                tokens: tokenConflict ? -1 : tokens,
                cost: costConflict ? -1 : cost,
                completeTokens: hourly.sawTokens ? hourly.completeTokens : self.exact.completeTokens,
                completeCost: hourly.sawCost ? hourly.completeCost : self.exact.completeCost)
            return result
        }

        var exactCoversHour: (tokens: Bool, cost: Bool) {
            guard let hourly else {
                return (self.hasExact && self.exact.completeTokens, self.hasExact && self.exact.completeCost)
            }
            return (
                self.hasExact && self.exact.completeTokens && hourly.completeTokens
                    && hourly.totalTokens == self.exact.totalTokens,
                self.hasExact && self.exact.completeCost && hourly.completeCost
                    && hourly.totalCost.map { SpendDashboardModel.costsMatch($0, self.exact.cost) } == true)
        }
    }

    private struct RollingProjection {
        let input: ClassifiedInput
        let tokens: Int?
        let cost: Double?
        let tokensAreComplete: Bool
        let costIsComplete: Bool
        let coveredDayCount: Int
        let costsByHour: [Date: Double]
    }

    static func buildRollingCurrencyGroup(
        currencyCode: String,
        inputs: [ClassifiedInput],
        aggregateIDs: Set<String>,
        window: ClosedRange<Date>,
        calendar: Calendar) -> CurrencyGroup
    {
        let projections = inputs.filter { aggregateIDs.contains($0.input.id) }.map {
            Self.rollingProjection(input: $0, window: window, calendar: calendar)
        }
        let ordered = projections.sorted {
            switch ($0.cost, $1.cost) {
            case let (left?, right?) where left != right: left > right
            case (_?, nil): true
            case (nil, _?): false
            default: $0.input.input.id < $1.input.input.id
            }
        }
        let providers = ordered.enumerated().map { index, projection in
            ProviderRow(
                id: projection.input.input.id,
                rank: index + 1,
                provider: projection.input.input.provider,
                displayName: projection.input.input.displayName,
                totalTokens: projection.tokens,
                totalCost: projection.cost,
                coveredDayCount: projection.coveredDayCount,
                sourceKind: projection.input.input.sourceKind,
                costIsLowerBound: !projection.costIsComplete,
                tokensAreLowerBound: !projection.tokensAreComplete)
        }
        let provenances = Set(projections.filter { $0.cost != nil }.map {
            let source = $0.input.input.snapshot.costProvenance
            return source == .unknown ? CostProvenance.listPriceEstimate : source
        })
        let provenance = provenances.count == 1 ? provenances.first ?? .unknown
            : provenances.isEmpty ? .unknown : .mixed
        return CurrencyGroup(
            currencyCode: currencyCode,
            providers: providers,
            models: [],
            dailyPoints: [],
            totalTokens: CheckedSum.integers(providers.compactMap(\.totalTokens)).flatMap {
                providers.contains { $0.totalTokens != nil } ? $0 : nil
            },
            totalCost: Self.safeCostSum(providers.compactMap(\.totalCost)),
            coveredDayCount: providers.map(\.coveredDayCount).min() ?? 0,
            chartDomain: window,
            // Timed aggregates have no model, project, session, or token-mix attribution. Daily
            // breakdowns and session lifetime totals cannot supply those dimensions for this window.
            modelHistoryCompleteness: .incomplete,
            incompleteModelProviders: Set(providers.map(\.provider)),
            provenance: provenance,
            hourlyPoints: Self.rollingHourlyPoints(projections),
            timeZone: calendar.timeZone,
            rollingWindow: window)
    }

    private static func rollingProjection(
        input: ClassifiedInput,
        window: ClosedRange<Date>,
        calendar: Calendar) -> RollingProjection
    {
        let snapshot = input.input.snapshot
        let bucketCalendar = Self.bucketCalendar(for: input.input.provider, displayCalendar: calendar)
        let firstDay = bucketCalendar.startOfDay(for: window.lowerBound)
        let lastDayEnd = bucketCalendar.dateInterval(of: .day, for: window.upperBound)?.end ?? window.upperBound
        var hours: [Date: RollingHour] = [:]
        var validTimestamps = true
        for entry in snapshot.quotaSlices {
            guard entry.timestamp.timeIntervalSince1970.isFinite else {
                validTimestamps = false
                continue
            }
            guard entry.timestamp >= firstDay, entry.timestamp < lastDayEnd else { continue }
            let hour = bucketCalendar.dateInterval(of: .hour, for: entry.timestamp)?.start ?? entry.timestamp
            hours[hour, default: RollingHour()].hasExact = true
            hours[hour, default: RollingHour()].exact.add(
                tokens: entry.totalTokens,
                cost: entry.costUSD,
                completeTokens: entry.tokensAreComplete,
                completeCost: entry.costIsComplete)
            if window.contains(entry.timestamp) {
                hours[hour, default: RollingHour()].hasSelectedExact = true
                hours[hour, default: RollingHour()].selected.add(
                    tokens: entry.totalTokens,
                    cost: entry.costUSD,
                    completeTokens: entry.tokensAreComplete,
                    completeCost: entry.costIsComplete)
            }
        }
        for entry in snapshot.hourly {
            guard entry.hour.timeIntervalSince1970.isFinite else {
                validTimestamps = false
                continue
            }
            guard entry.hour >= firstDay, entry.hour < lastDayEnd else { continue }
            let hour = bucketCalendar.dateInterval(of: .hour, for: entry.hour)?.start ?? entry.hour
            var totals = hours[hour]?.hourly ?? RollingTotals()
            totals.add(
                tokens: entry.totalTokens,
                cost: entry.costUSD,
                completeTokens: entry.tokensAreComplete,
                completeCost: entry.costIsComplete)
            hours[hour, default: RollingHour()].hourly = totals
        }

        let coverage = Self.rollingCoverage(
            input: input.input,
            hours: hours,
            window: window,
            calendar: bucketCalendar,
            validTimestamps: validTimestamps)
        var totals = RollingTotals()
        var completeTokens = coverage.tokens
        var completeCost = coverage.cost
        var costsByHour: [Date: Double] = [:]
        for (hour, data) in hours {
            let end = bucketCalendar.dateInterval(of: .hour, for: hour)?.end ?? hour.addingTimeInterval(3600)
            guard end > window.lowerBound,
                  hour < window.upperBound || data.hasSelectedExact else { continue }
            let represented = data.represented
            let fullHour = hour >= window.lowerBound && end <= window.upperBound
            var selected = fullHour ? represented : data.selected
            if !fullHour {
                let exactCoverage = data.exactCoversHour
                completeTokens = completeTokens && exactCoverage.tokens
                completeCost = completeCost && exactCoverage.cost
                // Contradicting hourly evidence invalidates the metric instead of silently
                // allowing an exact subtotal that already exceeds the source's total.
                selected.validTokens = selected.validTokens && represented.validTokens
                selected.validCost = selected.validCost && represented.validCost
            }
            if fullHour || data.hasSelectedExact {
                totals.merge(selected)
                completeTokens = completeTokens && selected.completeTokens
                completeCost = completeCost && selected.completeCost
                if let cost = selected.totalCost {
                    let converted = cost * input.costMultiplier
                    if converted.isFinite {
                        let displayHour = calendar.dateInterval(of: .hour, for: hour)?.start ?? hour
                        costsByHour[displayHour, default: 0] += converted
                    }
                }
            }
        }
        completeTokens = completeTokens && totals.validTokens
        completeCost = completeCost && totals.validCost
        let tokens = totals.totalTokens ?? (completeTokens ? 0 : nil)
        let convertedCost = (totals.totalCost ?? (completeCost ? 0 : nil)).map { $0 * input.costMultiplier }
        let cost = Self.validCost(convertedCost)
        return RollingProjection(
            input: input,
            tokens: tokens,
            cost: cost,
            tokensAreComplete: completeTokens,
            costIsComplete: completeCost && cost != nil,
            coveredDayCount: coverage.days,
            costsByHour: costsByHour.filter(\.value.isFinite))
    }

    private static func rollingCoverage(
        input: ProviderInput,
        hours: [Date: RollingHour],
        window: ClosedRange<Date>,
        calendar: Calendar,
        validTimestamps: Bool) -> (
        tokens: Bool,
        cost: Bool,
        days: Int)
    {
        let snapshot = input.snapshot
        let scanEnd = calendar.startOfDay(for: snapshot.updatedAt)
        let scanStart = calendar.date(byAdding: .day, value: -(max(1, snapshot.historyDays) - 1), to: scanEnd)
            ?? scanEnd
        let hasTemporalHistory = !snapshot.quotaSlices.isEmpty || !snapshot.hourly.isEmpty
        let isCovered = snapshot.historyIsFullyScanned && validTimestamps && hasTemporalHistory
            && window.lowerBound >= scanStart && window.upperBound <= snapshot.updatedAt
        var tokens = isCovered
        var cost = isCovered
        var temporalByDay: [Date: RollingTotals] = [:]
        for (hour, data) in hours {
            temporalByDay[calendar.startOfDay(for: hour), default: RollingTotals()].merge(data.represented)
        }
        var dailyByDay: [Date: RollingTotals] = [:]
        for entry in snapshot.daily {
            guard let day = Self.day(entry.date, provider: input.provider, displayCalendar: calendar) else {
                tokens = false
                cost = false
                continue
            }
            let end = calendar.dateInterval(of: .day, for: day)?.end ?? day.addingTimeInterval(86400)
            guard day <= window.upperBound, end > window.lowerBound else { continue }
            dailyByDay[day, default: RollingTotals()].add(
                tokens: entry.totalTokens,
                cost: entry.costUSD,
                completeTokens: entry.incompleteRequestCount == 0 && (entry.unmeteredRequestCount ?? 0) == 0,
                completeCost: entry.incompleteRequestCount == 0 && (entry.unpricedRequestCount ?? 0) == 0)
        }
        for (day, daily) in dailyByDay {
            let temporal = temporalByDay[day] ?? RollingTotals()
            tokens = tokens && daily.completeTokens && daily.validTokens && temporal.validTokens
                && temporal.completeTokens && daily.totalTokens == temporal.tokens
            cost = cost && daily.completeCost && daily.validCost && temporal.validCost
                && temporal.completeCost && daily.totalCost.map { Self.costsMatch($0, temporal.cost) } == true
        }
        return (tokens, cost, isCovered ? Self.dayCount(in: window, calendar: calendar) : 0)
    }

    private static func rollingHourlyPoints(_ projections: [RollingProjection]) -> [HourlyPoint] {
        let hours = Set(projections.flatMap(\.costsByHour.keys)).sorted()
        return hours.flatMap { hour -> [HourlyPoint] in
            let sources = projections.filter { $0.costsByHour[hour] != nil }.sorted {
                $0.input.input.id < $1.input.input.id
            }
            guard Self.safeCostSum(sources.compactMap { $0.costsByHour[hour] }) != nil else { return [] }
            var cursor = 0.0
            return sources.compactMap { projection in
                guard let cost = projection.costsByHour[hour] else { return nil }
                let start = cursor
                cursor += cost
                return HourlyPoint(
                    sourceID: projection.input.input.id,
                    provider: projection.input.input.provider,
                    providerName: projection.input.input.displayName,
                    hour: hour,
                    cost: cost,
                    stackStart: start,
                    stackEnd: cursor)
            }
        }
    }
}
