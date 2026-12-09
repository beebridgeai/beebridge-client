import Foundation

struct UsageAPI: Sendable {
    let base: URL
    let transport: UsageTransport

    func fetch(accountID: Int64, pat: String, period: UsagePeriod, range: UsageRange,
               calendarSpan: UsageCalendarSpan?, recentOnly: Bool = false, monthHistory: UsageMonthHistory? = nil,
               manual: Bool = false, overview: Bool = false) async throws -> UsageFetch {
        let http = UsageHTTPBudget(base: base, pat: pat, transport: transport)
        let profileResponse = try await http.get("/api/user/self", limit: 64 * 1_024)
        guard let profile = try usageDecode(Profile.self, response: profileResponse) else { throw DesktopUsageError.invalidResponse }
        guard profile.id == accountID else { throw DesktopUsageError.accountMismatch }
        http.allowsUsernameStat = profile.allowsUsernameStat

        if let days = range.summaryDays {
            if recentOnly && days == 30 {
                let week = try await fetchLong(http, accountID: accountID, period: period, days: 7, calendarSpan: nil)
                return UsageFetch(summary: UsageMonthHistory.update(week, using: monthHistory, for: period), calendar: week)
            }
            let snapshot = try await fetchLong(http, accountID: accountID, period: period, days: days,
                                               calendarSpan: calendarSpan, overview: overview)
            return UsageFetch(summary: snapshot, calendar: snapshot)
        }

        // The calendar probe also checks the management scope. Its aligned days
        // feed the heatmap independently of the selected short window.
        let count = period.calendar.count
        let recentDates = period.window((count - 2)..<count)
        let calendarWindow = calendarSpan.map { self.calendarWindow(period, span: $0) } ?? recentDates
        let calendar = try await aggregate(http, period: period, accountID: accountID, window: calendarWindow)
        let aggregate = calendar.snapshot
        let window = period.window(for: range)
        let isRecentCalendar = recentOnly && calendarSpan == nil
        let reserve = if aggregate != nil { 0 } else if isRecentCalendar { range == .today ? 1 : 3 } else { calendarSpan == nil ? 0 : 2 }
        let exact: UsageSnapshot? = if aggregate?.supportsExactWindow == true || calendar.hitAggregateLimit {
            try await exactSnapshot(http, window: window, period: period, accountID: accountID)
        } else {
            nil
        }
        let detail: ShortUsage
        if let exact {
            let day = wholeDate(in: window, period: period).flatMap { day in
                exact.daily[day.id].map { ShortUsage.Day(id: day.id, totals: $0) }
            }
            detail = ShortUsage(summary: exact, fullDay: day)
        } else {
            detail = try await fetchShort(http, accountID: accountID, period: period, window: window, evidence: aggregate,
                                          reserveRequests: reserve)
        }
        var recent = aggregate
        if let day = detail.fullDay, range != .last24Hours, recent?.daily[day.id] == nil {
            if recent == nil {
                recent = emptySnapshot(accountID: accountID, period: period)
                recent?.dailySpan = 2
            }
            recent?.daily[day.id] = day.totals
        }
        let summary = detail.summary
        if isRecentCalendar, aggregate == nil {
            var native = recent ?? emptySnapshot(accountID: accountID, period: period)
            native.dailySpan = recentDates.days.count
            try await refreshNativeCalendar(&native, http: http, period: period, range: range, window: recentDates,
                                            shortDashboard: detail.dashboard)
            recent = native
        }
        if calendarSpan == nil { return UsageFetch(summary: summary, calendar: recent) }
        let nativeEnd = count - (aggregate?.dailySpan ?? 0)
        let olderYearHasGaps = calendarSpan == .year && period.calendar.dropLast(30).contains { recent?.daily[$0.id] == nil }
        guard nativeEnd > calendarWindow.days.startIndex || olderYearHasGaps else {
            return UsageFetch(summary: summary, calendar: recent)
        }

        let status = try await readStatus(http)
        var history = recent ?? emptySnapshot(accountID: accountID, period: period)
        let monthStart = count - 30
        let readHistoryLogs = manual || (!recentOnly && range != .last24Hours)
        if nativeEnd > monthStart {
            try await historicalDays(&history, http: http, period: period, startAt: monthStart, end: nativeEnd,
                                     maxSpan: nativeSpan(period, status: status), status: status, readLogs: readHistoryLogs)
        }
        if olderYearHasGaps {
            try await historicalDays(&history, http: http, period: period, startAt: 0, end: monthStart,
                                     maxSpan: nativeSpan(period, status: status), status: status, readLogs: readHistoryLogs)
        }
        history.dailySpan = calendarWindow.days.count
        return UsageFetch(summary: summary, calendar: history)
    }

    private func refreshNativeCalendar(_ snapshot: inout UsageSnapshot, http: UsageHTTPBudget, period: UsagePeriod,
                                       range: UsageRange, window: UsageWindow, shortDashboard: UsageHourlyScan?) async throws {
        let dashboard: UsageHourlyScan?
        if range == .yesterday, let shortDashboard {
            dashboard = shortDashboard
        } else if let hours = window.completeHours, http.remainingRequests > 0 {
            dashboard = try await readHourly(http, hours, snapshot.accountID, limit: 786_432)
        } else {
            dashboard = nil
        }
        if let yesterday = window.days.first, snapshot.daily[yesterday.id] == nil {
            snapshot.calendarYesterdayObservedOnly = true
            snapshot.daily[yesterday.id] = dashboard?.daily[yesterday.id]
        }
        // Only a whole-day observation can update today's calendar total.
        guard range != .today, snapshot.daily[period.today.id] == nil, http.remainingRequests > 1 else { return }
        let today = period.window(for: .today)
        guard let quota = try await readStat(http, today),
              let logs = try await checkedLogs(http, window: today, accountID: snapshot.accountID, weekStart: today.start,
                                               status: nil, hourly: nil, quota: quota, reserveRequests: 0),
              logs.totals.calls > 0, logs.totals.quota == quota,
              logs.totals.covers(dashboard?.daily[period.today.id] ?? UsageTotals()) else { return }
        snapshot.daily[period.today.id] = logs.totals
    }

    private func fetchLong(_ http: UsageHTTPBudget, accountID: Int64, period: UsagePeriod, days: Int,
                           calendarSpan: UsageCalendarSpan?, overview: Bool = false) async throws -> UsageSnapshot {
        let count = period.calendar.count
        let week = period.window(for: .last7Days)
        let requested = period.window((count - days)..<count)
        let broad = calendarSpan.map { calendarWindow(period, span: $0) } ?? requested
        let aggregate = try await aggregate(http, period: period, accountID: accountID, window: broad).snapshot
        var snapshot = aggregate ?? emptySnapshot(accountID: accountID, period: period, queriedDays: min(30, broad.days.count))
        if overview {
            if snapshot.completeWeeklyQuota(for: period) != nil { return snapshot }
            var hasAuthorizedObservations = aggregate != nil
            if aggregate == nil {
                let status = try await readStatus(http)
                let span = min(7, nativeSpan(period, status: status))
                let window = period.window((count - span)..<count)
                if status?.hourlyEnabled != false, let hourly = try await readHourly(http, window, accountID, limit: 1_572_864) {
                    snapshot.daily = hourly.daily
                    snapshot.dailySpan = span
                    hasAuthorizedObservations = true
                }
            }
            do {
                snapshot.weeklyLogQuota = try await readStat(http, week)
                snapshot.weeklyLogQuota = snapshot.completeWeeklyQuota(for: period)
            } catch DesktopUsageError.forbidden where hasAuthorizedObservations {
                // The optional sum can be denied independently. Retain the already verified self-read.
                snapshot.weeklyLogQuota = nil
            }
            return snapshot
        }
        let historyEnd = count - 30
        let needsHistory = calendarSpan == .year && period.calendar[..<historyEnd].contains { snapshot.daily[$0.id] == nil }
        let needsNativeWindow = (aggregate?.dailySpan ?? 0) < min(30, broad.days.count)
        if let aggregate, !needsHistory, !needsNativeWindow, aggregate.summaries[days]?.summaryIsPartial != true { return aggregate }

        let status = try await readStatus(http)
        let maxSpan = nativeSpan(period, status: status)
        let reserve = needsHistory ? 1 : 0
        if let aggregate, needsNativeWindow {
            if days > (aggregate.dailySpan ?? 0) {
                let recent = period.window((count - min(days, maxSpan))..<count)
                var native = emptySnapshot(accountID: accountID, period: period, queriedDays: days)
                try await nativeMetrics(&native, http: http, window: recent, week: week, requestedDays: days,
                                        spans: days == 30 ? [7, 30] : [days], status: status, reserveRequests: reserve)
                let agrees = requested.days.allSatisfy { day in
                    guard let known = aggregate.daily[day.id] else { return true }
                    return native.daily[day.id] == known || (known.calls == 0 && native.daily[day.id] == nil)
                }
                for (day, totals) in native.daily where snapshot.daily[day] == nil { snapshot.daily[day] = totals }
                if recent.days.count == days, agrees, var summary = native.summaries[days] {
                    summary.summaryIsPartial = requested.days.contains { snapshot.daily[$0.id] == nil }
                    snapshot.summaries[days] = summary
                } else {
                    snapshot.queriedDays = aggregate.queriedDays
                    snapshot.observedModels = native.observedModels ?? [:]
                    for (span, summary) in native.summaries { snapshot.observedModels?[span] = summary.models }
                }
            } else {
                let end = count - (aggregate.dailySpan ?? 7)
                try await historicalDays(&snapshot, http: http, period: period, startAt: historyEnd, end: end,
                                         maxSpan: maxSpan, status: status, reserveRequests: reserve)
            }
        } else if let aggregate {
            if aggregate.summaries[days]?.summaryIsPartial == true, days <= maxSpan {
                try await completeIfEvidenced(&snapshot, http: http, window: requested, weekStart: week.start,
                                              status: status, reserveRequests: reserve)
            }
        } else {
            let nativeDays = calendarSpan == nil ? days : 30
            let recent = period.window((count - min(nativeDays, maxSpan))..<count)
            snapshot.dailySpan = recent.days.count
            try await nativeMetrics(&snapshot, http: http, window: recent, week: week, requestedDays: days,
                                    spans: nativeDays == 30 ? [7, 30] : [7], status: status, reserveRequests: reserve)
        }
        if needsHistory {
            try await historicalDays(&snapshot, http: http, period: period, startAt: 0, end: historyEnd,
                                     maxSpan: maxSpan, status: status)
        }
        if needsNativeWindow, calendarSpan != nil { snapshot.dailySpan = broad.days.count }
        return snapshot
    }

    private func fetchShort(_ http: UsageHTTPBudget, accountID: Int64, period: UsagePeriod, window: UsageWindow,
                            evidence: UsageSnapshot?, reserveRequests: Int) async throws -> ShortUsage {
        var snapshot = emptySnapshot(accountID: accountID, period: period)
        snapshot.shortStart = window.start
        snapshot.shortEnd = window.end
        let quota = try await readStat(http, window)
        let logs = try await readShortLogs(http, window: window, accountID: accountID, reserveRequests: reserveRequests + 1)
        let hourly: UsageHourlyScan?
        if let hours = window.completeHours, http.remainingRequests > reserveRequests {
            hourly = try await readHourly(http, hours, accountID, limit: 786_432, countsHours: true)
        } else {
            hourly = nil
        }
        let scan = logs.scan.flatMap { scan in hourly.map { covers($0, with: scan) } == false ? nil : scan }
        snapshot.daily = scan?.daily ?? hourly?.daily ?? [:]
        for day in window.days where snapshot.daily[day.id] == nil && evidence?.daily[day.id]?.calls == 0 &&
            (quota == nil || quota == scan?.totals.quota || quota == 0) {
            snapshot.daily[day.id] = UsageTotals()
        }
        let observed = try UsageTotals.sum(snapshot.daily.values)
        let models = try scan?.models ?? hourly?.models(in: window.days) ?? [:]
        let fullDay = wholeDate(in: window, period: period)
        let aggregateDay = fullDay.flatMap { evidence?.daily[$0.id] }
        let exactDay = aggregateDay.flatMap { day -> UsageTotals? in
            guard day.covers(observed), day.calls > 0 || ((quota ?? 0) == 0 && (logs.total?.value ?? 0) == 0) else { return nil }
            return day
        }
        if let exactDay, let fullDay { snapshot.daily[fullDay.id] = exactDay }

        let reconciled = logs.complete && (scan?.totals.calls ?? 0) > 0 &&
            (aggregateDay == nil || aggregateDay == scan?.totals) && (quota == nil || quota == scan?.totals.quota)
        let fullScan = reconciled && snapshot.daily.count == window.days.count
        let detailScope: UsageMeasurementScope = fullScan ? .window : (scan == nil ? .completeHours : .observed)
        var details = UsageShortDetails()
        if let exactDay {
            details.calls = UsageMeasurement(exactDay.calls, .window)
            details.tokens = UsageMeasurement(exactDay.tokens, .window)
            details.quota = UsageMeasurement(exactDay.quota, .window)
        } else if observed.calls > 0 {
            details.calls = UsageMeasurement(observed.calls, detailScope)
            details.tokens = UsageMeasurement(observed.tokens, detailScope)
            details.quota = UsageMeasurement(observed.quota, detailScope)
        } else if snapshot.daily.count == window.days.count, quota == nil || quota == 0 {
            details.calls = UsageMeasurement(0, .window)
            details.tokens = UsageMeasurement(0, .window)
            details.quota = UsageMeasurement(0, .window)
        }
        if let count = logs.total, count.value > 0 {
            let known = details.calls?.value ?? 0
            if count.value > known || (count.value == known && !count.scope.isSubtotal && details.calls?.scope.isSubtotal == true) {
                details.calls = count
            }
        }
        let hasLogEvidence = (logs.scan?.totals.calls ?? 0) > 0 || (logs.total?.value ?? 0) > 0
        if let quota, quota > 0 || hasLogEvidence,
           details.quota?.scope != .window || details.quota?.value != quota {
            details.quota = UsageMeasurement(quota, .consumptionLogs)
        }
        details.models = models
        if !models.isEmpty { details.modelScope = detailScope }
        details.cacheCounts = logs.scan?.summary(recent: false).cacheCounts
        details.cacheIsSampled = !fullScan
        details.hours = shortHours(window: window, scan: scan, hourly: hourly, evidence: evidence,
                                   reconciled: reconciled, quota: quota)
        snapshot.shortDetails = details
        let measuredDay: ShortUsage.Day? = if let fullDay, fullScan, let scan, quota == scan.totals.quota,
                                               evidence?.daily[fullDay.id] == nil {
            ShortUsage.Day(id: fullDay.id, totals: scan.totals)
        } else {
            nil
        }
        return ShortUsage(summary: snapshot, fullDay: measuredDay, dashboard: hourly)
    }

    private func shortHours(window: UsageWindow, scan: UsageLogScan?, hourly: UsageHourlyScan?, evidence: UsageSnapshot?,
                            reconciled: Bool, quota: Int64?) -> [Int64: UsageShortDetails.Hour] {
        let measured = scan?.hours ?? hourly?.hours ?? [:]
        let scope: UsageMeasurementScope = if scan == nil { .completeHours } else if reconciled { .window } else { .observed }
        var hours = measured.mapValues { UsageShortDetails.Hour(totals: $0, scope: scope) }
        for bucket in window.hourIntervals(from: window.start, until: window.end + 1) {
            let hour = UsageWindow.hourStart(at: bucket.lowerBound)
            guard hours[hour] == nil, let day = window.day(at: bucket.lowerBound) else { continue }
            if reconciled, scan?.daily[day] != nil {
                hours[hour] = UsageShortDetails.Hour(totals: UsageTotals(), scope: .window)
            } else if evidence?.daily[day]?.calls == 0,
                      scan?.daily[day] == nil, hourly?.daily[day] == nil,
                      quota == nil || quota == scan?.totals.quota || quota == 0 {
                hours[hour] = UsageShortDetails.Hour(totals: UsageTotals(), scope: .window)
            }
        }
        return hours
    }

    private func wholeDate(in window: UsageWindow, period: UsagePeriod) -> UsagePeriod.Day? {
        // Today ends at the aggregate timestamp. Yesterday is a closed Shanghai date.
        guard window.days.count == 1, let day = window.days.first, window.start == day.start,
              window.end == period.end || window.end == period.today.start - 1 else { return nil }
        return day
    }

    private func aggregate(_ http: UsageHTTPBudget, period: UsagePeriod, accountID: Int64,
                           window: UsageWindow) async throws -> (snapshot: UsageSnapshot?, hitAggregateLimit: Bool) {
        var attempts = [window]
        var hitAggregateLimit = false
        for range in [UsageRange.last30Days, .last7Days] {
            let narrower = period.window(for: range)
            if narrower.start > window.start { attempts.append(narrower) }
        }
        for attempt in attempts {
            do {
                let snapshot = try await aggregateSnapshot(http, window: attempt, period: period, accountID: accountID)
                return (snapshot, false)
            } catch DesktopUsageError.aggregateLimit {
                // The capability header can advertise interval support when
                // all calendar windows exceed the server's budget.
                hitAggregateLimit = true
            } catch DesktopUsageError.overBudget {
                continue
            }
        }
        return (nil, hitAggregateLimit)
    }

    private func calendarWindow(_ period: UsagePeriod, span: UsageCalendarSpan) -> UsageWindow {
        let days = period.days(in: span)
        return period.window(days.startIndex..<days.endIndex)
    }

    private func emptySnapshot(accountID: Int64, period: UsagePeriod, queriedDays: Int? = nil) -> UsageSnapshot {
        UsageSnapshot(accountID: accountID, updatedAt: Date(timeIntervalSince1970: Double(period.end)),
                      latestDay: period.today.id, queriedDays: queriedDays)
    }

    private func readStatus(_ http: UsageHTTPBudget) async throws -> Status? {
        try await optionalUsageSource {
            try usageDecode(Status.self, response: await http.get("/api/status", authenticated: false, limit: 128 * 1_024))
        }
    }

    private func nativeSpan(_ period: UsagePeriod, status: Status?) -> Int {
        min(period.calendar.count, max(1, Int(status?.maxDays ?? Int64(period.calendar.count))))
    }

    private func completeIfEvidenced(_ snapshot: inout UsageSnapshot, http: UsageHTTPBudget, window: UsageWindow, weekStart: Int64,
                                     status: Status?, reserveRequests: Int) async throws {
        // A sparse server summary is already usable. Fetch detail only when the hourly source
        // has positive evidence on every date of this selected window.
        guard status?.hourlyEnabled != false,
              let hourly = try await readHourly(http, window, snapshot.accountID, limit: 786_432),
              hourly.daily.count == window.days.count, http.remainingRequests > reserveRequests + 1,
              let quota = try await readStat(http, window),
              let scan = try await checkedLogs(http, window: window, accountID: snapshot.accountID, weekStart: weekStart,
                                               status: status, hourly: hourly, quota: quota, reserveRequests: reserveRequests),
              scan.totals.quota == quota, scan.daily.count == window.days.count,
              window.days.allSatisfy({ day in snapshot.daily[day.id].map { $0 == scan.daily[day.id] } ?? true }) else { return }
        let addedDays = scan.daily.filter { snapshot.daily[$0.key] == nil }
        snapshot.daily.merge(scan.daily) { _, fresh in fresh }
        snapshot.summaries[7] = scan.summary(recent: true)
        if window.days.count == 30 {
            snapshot.summaries[30] = scan.summary(recent: false)
        } else if !addedDays.isEmpty {
            // The wider subtotal predates these restored dates. Re-evaluate it
            // on a month request along with the corresponding model counts.
            snapshot.summaries[30] = nil
            snapshot.queriedDays = 7
        }
    }

    private func nativeMetrics(_ snapshot: inout UsageSnapshot, http: UsageHTTPBudget, window: UsageWindow, week: UsageWindow,
                               requestedDays: Int, spans: [Int], status: Status?, reserveRequests: Int) async throws {
        let accountID = snapshot.accountID
        let hourly = status?.hourlyEnabled == false ? nil : try await readHourly(http, window, accountID, limit: 1_572_864)
        let logScan: UsageLogScan?
        if requestedDays == 7, window.days.count > 7 {
            logScan = try await optionalMonthExport(http, window: window, week: week, accountID: accountID, hourly: hourly, status: status)
        } else {
            let quota = try await readStat(http, window)
            logScan = try await checkedLogs(http, window: window, accountID: accountID, weekStart: week.start, status: status,
                                           hourly: hourly, quota: quota, reserveRequests: requestedDays == 7 ? 0 : reserveRequests)
        }
        if let logScan {
            record(logScan, spans: spans, in: &snapshot)
            return
        }

        if requestedDays == 7, window.days.count > 7 {
            // A later month selection should get its own detail budget.
            snapshot.queriedDays = 7
        }
        snapshot.daily.merge(hourly?.daily ?? [:]) { _, measured in measured }
        var weekHourly = hourly
        var weekLogs: UsageLogScan?
        if window.days.count > 7, http.remainingRequests > 1 {
            if weekHourly == nil, status?.hourlyEnabled != false, http.remainingRequests > 2 {
                weekHourly = try await readHourly(http, week, accountID, limit: 786_432)
                snapshot.daily.merge(weekHourly?.daily ?? [:]) { _, measured in measured }
            }
            let quota = try await readStat(http, week)
            weekLogs = try await checkedLogs(http, window: week, accountID: accountID, weekStart: week.start, status: status,
                                            hourly: weekHourly, quota: quota, reserveRequests: 0)
            if let weekLogs { record(weekLogs, spans: [7], in: &snapshot) }
        }

        let weekModels = weekLogs?.models ?? (try? weekHourly?.models(in: week.days)) ?? [:]
        snapshot.observedModels = [7: weekModels]
        if spans.contains(30) {
            let earlierDays = window.days.dropLast(min(7, window.days.count))
            snapshot.observedModels?[30] = if let hourly {
                try? hourly.models(in: earlierDays, including: weekModels)
            } else {
                weekModels
            }
        }
    }

    private func optionalMonthExport(_ http: UsageHTTPBudget, window: UsageWindow, week: UsageWindow, accountID: Int64,
                                     hourly: UsageHourlyScan?, status: Status?) async throws -> UsageLogScan? {
        guard window.days.count == 30, let hourly, status?.exportEnabled != false else { return nil }
        // This read warms both windows on small accounts. Allow only one export
        // and leave room for the week's stat, export and observed page demand.
        let capacity = Int64(http.remainingRequests) * 100
        let weekCalls = week.days.reduce(Int64(0)) { sum, day in
            min(capacity, sum + min(capacity, hourly.daily[day.id]?.calls ?? 0))
        }
        let weekRequests = 2 + max(1, Int((weekCalls + 99) / 100))
        guard http.remainingRequests > weekRequests,
              let scan = try await checkedLogs(http, window: window, accountID: accountID, weekStart: week.start, status: status,
                                               hourly: hourly, quota: nil, reserveRequests: http.remainingRequests - 1,
                                               maxExportBytes: 786_432),
              (try await readStat(http, window) ?? 0) <= scan.totals.quota else { return nil }
        return scan
    }

    private func record(_ scan: UsageLogScan, spans: [Int], in snapshot: inout UsageSnapshot) {
        snapshot.daily.merge(scan.daily) { _, measured in measured }
        for days in spans {
            let measuredDays = scan.window.days.suffix(days).filter { scan.daily[$0.id] != nil }.count
            guard measuredDays > 0 else { continue }
            var summary = scan.summary(recent: days == 7)
            summary.summaryIsPartial = measuredDays < days
            snapshot.summaries[days] = summary
        }
    }

    private func checkedLogs(_ http: UsageHTTPBudget, window: UsageWindow, accountID: Int64, weekStart: Int64,
                             status: Status?, hourly: UsageHourlyScan?, quota: Int64?, reserveRequests: Int,
                             maxExportBytes: Int? = nil, countsHours: Bool = false) async throws -> UsageLogScan? {
        let scan = try await optionalUsageSource {
            try await scanLogs(http, window: window, accountID: accountID, recentStart: weekStart, countsModels: true,
                               useExport: status?.exportEnabled != false,
                               maxExportBytes: maxExportBytes ?? (window.days.count <= 7 ? 786_432 : 2_359_296),
                               reserveRequests: reserveRequests, countsHours: countsHours)
        }
        guard let scan, (quota ?? 0) <= scan.totals.quota else { return nil }
        if let hourly, !covers(hourly, with: scan) { return nil }
        return scan
    }

    private func covers(_ hourly: UsageHourlyScan, with scan: UsageLogScan) -> Bool {
        guard let models = try? hourly.models(in: scan.window.days), contains(scan.models, models) else { return false }
        guard hourly.hours.allSatisfy({ hour, measured in scan.hours[hour]?.covers(measured) == true }) else { return false }
        return scan.window.days.allSatisfy { day in
            guard let measured = hourly.daily[day.id] else { return true }
            return scan.daily[day.id]?.covers(measured) == true
        }
    }

    private func historicalDays(_ snapshot: inout UsageSnapshot, http: UsageHTTPBudget, period: UsagePeriod, startAt: Int, end: Int,
                                maxSpan: Int, status: Status?, reserveRequests: Int = 0, readLogs: Bool = true) async throws {
        var end = end
        while end > startAt, http.remainingRequests > reserveRequests {
            let start = max(startAt, end - maxSpan)
            let history = period.window(start..<end)
            end = start
            guard history.days.contains(where: { snapshot.daily[$0.id] == nil }) else { continue }
            let hourly = status?.hourlyEnabled == false ? nil : try await readHourly(http, history, snapshot.accountID, limit: 524_288)
            var observed = hourly?.daily ?? [:]
            if readLogs, !snapshot.hasExplicitCoverage, http.remainingRequests > reserveRequests, end == startAt || observed.isEmpty {
                let logs = try await optionalUsageSource {
                    try await scanLogs(http, window: history, accountID: snapshot.accountID, recentStart: period.today.start,
                                       countsModels: false, useExport: status?.exportEnabled != false, maxExportBytes: 524_288,
                                       reserveRequests: reserveRequests + (end > startAt ? 1 : 0))
                }
                for (date, totals) in logs?.daily ?? [:] {
                    if let dashboard = observed[date], !totals.covers(dashboard) { continue }
                    observed[date] = totals
                }
            }
            snapshot.daily.merge(observed) { measured, _ in measured }
        }
    }

    private func readHourly(_ http: UsageHTTPBudget, _ window: UsageWindow, _ accountID: Int64, limit: Int,
                            countsHours: Bool = false) async throws -> UsageHourlyScan? {
        try await optionalUsageSource {
            let response = try await http.get("/api/data/self", query: window.query(), limit: limit)
            guard let rows = try usageDecode([UsageHourlyRow].self, response: response) else { return nil }
            let scan = try UsageHourlyScan(rows: rows, window: window, accountID: accountID, countsHours: countsHours)
            if countsHours { _ = try UsageTotals.sum(scan.daily.values) }
            return scan
        }
    }

    private func readStat(_ http: UsageHTTPBudget, _ window: UsageWindow) async throws -> Int64? {
        guard http.allowsUsernameStat else { return nil }
        return try await optionalUsageSource {
            let response = try await http.get("/api/log/self/stat", query: window.query(consume: true), limit: 16_384)
            // rpm/tpm refer to the trailing minute at the gateway, not this window.
            guard let quota = try usageDecode(Stat.self, response: response)?.quota, quota >= 0 else { return nil }
            return quota
        }
    }

    private func contains(_ logs: [String: UsageTotals], _ hourly: [String: UsageTotals]) -> Bool {
        hourly.allSatisfy { name, measured in
            guard let log = logs[name] else { return false }
            return log.covers(measured)
        }
    }

    private func scanLogs(_ http: UsageHTTPBudget, window: UsageWindow, accountID: Int64, recentStart: Int64,
                          countsModels: Bool, useExport: Bool, maxExportBytes: Int, reserveRequests: Int,
                          countsHours: Bool = false) async throws -> UsageLogScan? {
        let empty = UsageLogScan(window: window, accountID: accountID, recentStart: recentStart,
                                 countsModels: countsModels, countsHours: countsHours)
        if useExport, http.remainingRequests > reserveRequests,
           let scan = try await readExport(http, into: empty, limit: maxExportBytes) { return scan }
        return try await readLogPages(http, into: empty, reserveRequests: reserveRequests)?.scan
    }

    private func readShortLogs(_ http: UsageHTTPBudget, window: UsageWindow, accountID: Int64,
                               reserveRequests: Int) async throws -> ShortLogEvidence {
        let empty = UsageLogScan(window: window, accountID: accountID, recentStart: window.start, countsModels: true, countsHours: true)
        if http.remainingRequests > reserveRequests,
           let scan = try await optionalUsageSource({ try await readExport(http, into: empty, limit: 786_432) }) {
            return ShortLogEvidence(scan: scan, complete: true)
        }
        return try await readLogPages(http, into: empty, reserveRequests: reserveRequests, retainFirstPage: true) ?? ShortLogEvidence()
    }

    private func readExport(_ http: UsageHTTPBudget, into empty: UsageLogScan, limit: Int) async throws -> UsageLogScan? {
        let response = try await http.get("/api/log/self/export", query: empty.window.query(consume: true),
                                          accept: "application/x-ndjson, application/json", limit: limit, allowMissing: true)
        guard let response, response.mediaType == "application/x-ndjson" else { return nil }
        var scan = empty
        try scan.readExport(response)
        return scan
    }

    private func readLogPages(_ http: UsageHTTPBudget, into empty: UsageLogScan, reserveRequests: Int,
                              retainFirstPage: Bool = false) async throws -> ShortLogEvidence? {
        var scan = empty
        var firstPage: ShortLogEvidence?
        var page = 1
        while http.remainingRequests > reserveRequests {
            let query = empty.window.query(consume: true) + [URLQueryItem(name: "p", value: String(page)),
                                                             URLQueryItem(name: "page_size", value: "100")]
            let result: UsageLogPage
            do {
                let response = try await http.get("/api/log/self", query: query, limit: 262_144)
                guard let decoded = try usageDecode(UsageLogPage.self, response: response), decoded.page == page,
                      decoded.pageSize == 100, decoded.total >= scan.totals.calls,
                      decoded.total == (firstPage?.total?.value ?? decoded.total),
                      Int64(decoded.items?.count ?? 0) == min(100, decoded.total - scan.totals.calls) else {
                    throw DesktopUsageError.invalidResponse
                }
                for row in decoded.items ?? [] { try scan.addPaginated(row) }
                result = decoded
            } catch let error as DesktopUsageError where retainFirstPage && !error.invalidatesAccount {
                return firstPage
            }
            if page == 1 {
                // rc.50's total can be capped at 10,000 even when the first
                // page is valid. Only smaller totals certify a retained count.
                let count = UsageMeasurement(result.total, result.total < 10_000 ? .consumptionLogs : .observed)
                firstPage = ShortLogEvidence(scan: scan, total: count)
                let capacity = Int64(http.remainingRequests - reserveRequests + 1) * 100
                if count.scope.isSubtotal || result.total > capacity { return retainFirstPage ? firstPage : nil }
            }
            if scan.totals.calls == result.total {
                return ShortLogEvidence(scan: scan, total: firstPage?.total, complete: true)
            }
            page += 1
        }
        return retainFirstPage ? firstPage : nil
    }

    private struct ShortLogEvidence {
        var scan: UsageLogScan?
        var total: UsageMeasurement?
        var complete = false
    }

    private struct ShortUsage {
        struct Day {
            let id: String
            let totals: UsageTotals
        }

        let summary: UsageSnapshot
        let fullDay: Day?
        var dashboard: UsageHourlyScan? = nil
    }

    private struct Profile: Decodable {
        let id: Int64
        let username: String?

        var allowsUsernameStat: Bool {
            guard let username else { return false }
            // rc.50 filters stat by the authenticated username. Empty values
            // omit the predicate and a percent switches it to LIKE.
            return !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !username.contains("%")
        }
    }

    private struct Status: Decodable {
        let hourlyEnabled: Bool?
        let exportEnabled: Bool?
        let maxDays: Int64?

        enum CodingKeys: String, CodingKey {
            case hourlyEnabled = "enable_data_export", exportEnabled = "log_export_enabled"
            case maxDays = "log_max_range_days"
        }
    }

    private struct Stat: Decodable {
        let quota: Int64
    }
}

struct UsageFetch: Sendable {
    var summary: UsageSnapshot
    let calendar: UsageSnapshot?
}
