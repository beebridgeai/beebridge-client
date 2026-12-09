import CryptoKit
import Foundation

actor DesktopUsageService {
    private let api: UsageAPI
    private let cacheDirectory: URL?
    private let now: @Sendable () -> Date
    private var sessions: [Int64: Session] = [:]
    private var flights: [UUID: Flight] = [:]
    private var snapshots: [CacheKey: UsageSnapshot] = [:]
    private var openings: [CacheKey: UsageSnapshot] = [:]
    private var acceptedOrders: [CacheKey: UInt64] = [:]
    private var monthBaselines: [Int64: MonthBaseline] = [:]
    private var nextOrder: UInt64 = 0

    init() {
        api = UsageAPI(base: URL(string: "https://api.beeaicloud.com")!, transport: { request, limit in
            try await UsageHTTPSession.shared.send(request, limit: limit)
        })
        cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.beeaicloud.BeeBridge/Usage-v1", isDirectory: true)
        now = { Date() }
    }

    init(cacheDirectory: URL?, now: @escaping @Sendable () -> Date, transport: @escaping UsageTransport) {
        api = UsageAPI(base: URL(string: "https://api.beeaicloud.com")!, transport: transport)
        self.cacheDirectory = cacheDirectory
        self.now = now
    }

    func overview(accountID: Int64, pat: String, quotaPerUSD: Decimal?, force: Bool) async throws -> UsageReport {
        try await load(accountID: accountID, pat: pat, range: .last7Days, ratio: quotaPerUSD,
                       span: nil, mode: force ? .manual : .load, overview: true)
    }

    func load(accountID: Int64, pat: String, days: Int, quotaPerUSD: Decimal?, includeCalendar: Bool) async throws -> UsageReport {
        try await legacy(accountID: accountID, pat: pat, days: days, ratio: quotaPerUSD, calendar: includeCalendar, force: false)
    }

    func refresh(accountID: Int64, pat: String, days: Int, quotaPerUSD: Decimal?, includeCalendar: Bool) async throws -> UsageReport {
        try await legacy(accountID: accountID, pat: pat, days: days, ratio: quotaPerUSD, calendar: includeCalendar, force: true)
    }

    func load(accountID: Int64, pat: String, range: UsageRange, quotaPerUSD: Decimal?, calendarSpan: UsageCalendarSpan) async throws -> UsageReport {
        try await load(accountID: accountID, pat: pat, range: range, ratio: quotaPerUSD, span: calendarSpan, mode: .load)
    }

    func refresh(accountID: Int64, pat: String, range: UsageRange, quotaPerUSD: Decimal?, calendarSpan: UsageCalendarSpan) async throws -> UsageReport {
        try await load(accountID: accountID, pat: pat, range: range, ratio: quotaPerUSD, span: calendarSpan, mode: .manual)
    }

    func refreshRecent(accountID: Int64, pat: String, range: UsageRange, quotaPerUSD: Decimal?, calendarSpan: UsageCalendarSpan) async throws -> UsageReport {
        try await load(accountID: accountID, pat: pat, range: range, ratio: quotaPerUSD, span: calendarSpan, mode: .recent)
    }

    private func legacy(accountID: Int64, pat: String, days: Int, ratio: Decimal?, calendar: Bool, force: Bool) async throws -> UsageReport {
        guard days == 7 || days == 30 else { throw DesktopUsageError.invalidInput }
        return try await load(accountID: accountID, pat: pat, range: days == 7 ? .last7Days : .last30Days,
                              ratio: ratio, span: calendar ? .year : nil, mode: force ? .manual : .load)
    }

    private func load(accountID: Int64, pat: String, range: UsageRange, ratio: Decimal?, span: UsageCalendarSpan?,
                      mode: RefreshMode, overview: Bool = false) async throws -> UsageReport {
        try Task.checkCancellation()
        guard accountID > 0, !pat.isEmpty, pat.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw DesktopUsageError.invalidInput
        }
        let period = UsagePeriod(now: now(), calendarSpan: span ?? .month)
        let credential = SHA256.hash(data: Data(pat.utf8)).map { String(format: "%02x", $0) }.joined()
        let session = session(for: accountID, credential: credential)
        let query = Selection(accountID: accountID, range: range, span: span, period: period, overview: overview)

        let fetch = fetchPlan(for: query, credential: credential, mode: mode)
        let force = mode != .load
        let recent = mode == .recent
        let fetchSpan = fetch.span
        let fallback = bestSummary(for: query, credential: credential)
        let calendarFlight = fetchSpan.flatMap { target in
            flights.values.filter {
                $0.span == target && $0.matches(query, mode: mode)
            }.max { $0.order < $1.order }
        }
        var snapshot: UsageSnapshot
        var stale = false

        if !force, fetchSpan == nil, fetch.reuseYear == nil,
           span == nil || query.calendarKey.flatMap({ openings[$0] }).map({ isRecent($0, period: period, calendar: true) }) == true,
           let opening = opening(for: query) {
            snapshot = opening
            if let fallback, shouldUseFallback(opening, fallback: fallback, query: query) {
                snapshot = fallback
                stale = true
            }
        } else {
            var flight = matchingFlight(for: query, fetchSpan: fetchSpan, calendarFlight: calendarFlight, mode: mode)
                ?? start(query, pat: pat, span: calendarFlight == nil ? fetchSpan : nil, mode: mode, plan: fetch)
            do {
                var fetched = try await finish(flight, session: session)
                if let days = range.summaryDays, (fetched.summary.queriedDays ?? 30) < days, flight.selection.range != range {
                    flight = matchingFlight(for: query, fetchSpan: nil, calendarFlight: nil, mode: mode)
                        ?? start(query, pat: pat, span: nil, mode: mode, plan: fetch)
                    fetched = try await finish(flight, session: session)
                }
                if let available = fallback ?? bestSummary(for: query, credential: credential, allowLegacy: true),
                   shouldUseFallback(fetched.summary, fallback: available, query: query) {
                    snapshot = available
                    stale = true
                } else {
                    snapshot = fetched.summary
                }
                if flight.span != query.span, let span, fetch.updateCalendar {
                    if let fullDays = fetched.calendar {
                        updateCalendar(fullDays, span: span, period: flight.period, credential: credential, order: flight.order, fetchedSpan: flight.span)
                    } else if var saved = fetch.reuseYear, let key = query.calendarKey {
                        saved.credentialDigest = credential
                        saved.dailySpan = query.calendarDays.count
                        remember(saved, at: key, order: flight.order)
                    }
                }
                if !query.overview {
                    for key in query.summaryCandidates {
                        guard let legacy = cached(key), legacy.credentialDigest == nil else { continue }
                        var migrated = legacy
                        migrated.credentialDigest = credential
                        save(migrated, key: key)
                    }
                }
            } catch {
                if error is CancellationError || (error as? DesktopUsageError)?.invalidatesAccount == true { throw error }
                guard let fallback = fallback ?? verifiedCalendar(for: query, credential: credential).map({ _ in query.emptySnapshot }) else {
                    throw error
                }
                snapshot = fallback
                stale = true
            }
        }
        if let calendarFlight {
            do {
                let fetched = try await finish(calendarFlight, session: session)
                if recent, calendarFlight.span != query.span, let span, let calendar = fetched.calendar {
                    updateCalendar(calendar, span: span, period: calendarFlight.period, credential: credential, order: calendarFlight.order,
                                   fetchedSpan: calendarFlight.span)
                }
            } catch {
                if error is CancellationError || (error as? DesktopUsageError)?.invalidatesAccount == true { throw error }
                stale = true
            }
        }
        try Task.checkCancellation()
        guard sessions[accountID] == session else { throw CancellationError() }
        if overview { return snapshot.overviewReport(for: period, ratio: ratio, stale: stale) }
        let calendar = verifiedCalendar(for: query, credential: credential)
        if let calendar, !calendar.daily.isEmpty, !isRecent(calendar, period: period, calendar: true) { stale = true }
        let cachedYesterdayAt = calendar?.latestDay == period.today.id ? calendar?.calendarCachedYesterdayAt : nil
        return snapshot.report(for: period, range: range, ratio: ratio, calendarDays: query.calendarDays,
                               calendarTotals: calendar?.daily ?? [:], stale: stale || cachedYesterdayAt != nil,
                               cachedYesterdayAt: cachedYesterdayAt)
    }

    private func fetchPlan(for query: Selection, credential: String, mode: RefreshMode) -> FetchPlan {
        let opening = query.calendarKey.flatMap { openings[$0] }
        let hasCalendar = opening?.calendarHistoryAttempted != false && opening?.latestDay == query.period.today.id &&
            (opening?.dailySpan ?? 0) >= query.calendarDays.count
        let calendar = query.calendarKey.flatMap { cached($0) }
        let year = query.span == .year ? calendar : nil
        if mode != .recent {
            let reuseYear = mode == .load && !hasCalendar && year?.calendarHistoryAttempted != false &&
                (year?.credentialDigest == credential || year?.credentialDigest == nil) ? year : nil
            let span = mode == .manual || (!hasCalendar && reuseYear == nil) ? query.span : nil
            return FetchPlan(span: span, updateCalendar: hasCalendar || reuseYear != nil, reuseYear: reuseYear)
        }

        let monthKey = CacheKey(accountID: query.accountID, content: .calendar(.month))
        let month = openings[monthKey] ?? cached(monthKey)
        let hasMonth = month?.credentialDigest == credential && (month?.dailySpan ?? 0) >= 30
        let hasHistory = hasMonth || hasCalendar || (calendar?.credentialDigest == credential && (calendar?.dailySpan ?? 0) >= 30)
        let baseline = query.range == .last30Days ? monthBaseline(for: query, credential: credential) : nil
        let needsMonth = !hasHistory || (query.range == .last30Days && baseline == nil)
        return FetchPlan(span: needsMonth ? .month : nil, updateCalendar: true,
                         recentOnly: query.range != .last30Days || !needsMonth, monthHistory: baseline?.history)
    }

    private func monthBaseline(for query: Selection, credential: String) -> MonthBaseline? {
        let period = query.period
        if let baseline = monthBaselines[query.accountID], baseline.day == period.today.id { return baseline }
        let monthQuery = Selection(accountID: query.accountID, range: .last30Days, span: .year, period: period)
        guard let saved = bestSummary(for: monthQuery, credential: credential, requireMonthHistory: true) else { return nil }
        let baseline = MonthBaseline(snapshot: saved, period: period, order: 0)
        monthBaselines[query.accountID] = baseline
        return baseline
    }

    private func start(_ selection: Selection, pat: String, span: UsageCalendarSpan?, mode: RefreshMode, plan: FetchPlan) -> Flight {
        let task = Task { [api] in
            try await api.fetch(accountID: selection.accountID, pat: pat, period: selection.period, range: selection.range,
                                calendarSpan: span, recentOnly: plan.recentOnly, monthHistory: plan.monthHistory,
                                manual: mode == .manual, overview: selection.overview)
        }
        nextOrder &+= 1
        let flight = Flight(id: UUID(), order: nextOrder, selection: selection, span: span, mode: mode,
                            updatesMonthBaseline: !plan.recentOnly, task: task)
        flights[flight.id] = flight
        return flight
    }

    private func matchingFlight(for query: Selection, fetchSpan: UsageCalendarSpan?, calendarFlight: Flight?, mode: RefreshMode) -> Flight? {
        if let calendarFlight, calendarFlight.canServe(query) { return calendarFlight }
        return flights.values.filter { flight in
            flight.matches(query, mode: mode) && flight.canServe(query) &&
                (fetchSpan == nil || calendarFlight != nil || flight.span == fetchSpan)
        }.max { $0.order < $1.order }
    }

    private func finish(_ flight: Flight, session: Session) async throws -> UsageFetch {
        let result = await flight.task.result
        let selection = flight.selection
        if sessions[selection.accountID] != session {
            if case .failure(let error as DesktopUsageError) = result, error.invalidatesAccount,
               sessions[selection.accountID]?.credential == session.credential { throw error }
            throw CancellationError()
        }
        if flights.removeValue(forKey: flight.id) != nil {
            switch result {
            case .success(var fetched):
                fetched.summary.credentialDigest = session.credential
                if let calendar = fetched.calendar, let span = flight.span {
                    updateCalendar(calendar, span: span, period: flight.period, credential: session.credential, order: flight.order, fetchedSpan: span)
                }
                if !selection.overview, flight.updatesMonthBaseline,
                   fetched.summary.summaries[30] != nil || selection.range == .last30Days || flight.span != nil,
                   (monthBaselines[selection.accountID]?.order ?? 0) <= flight.order {
                    let current = fetched.summary
                    if current.hasExplicitCoverage || current.hasCoverage || monthBaselines[selection.accountID]?.day != flight.period.today.id {
                        monthBaselines[selection.accountID] = MonthBaseline(snapshot: current, period: flight.period, order: flight.order)
                    }
                }
                if flight.span == nil || flight.mode == .recent || selection.range.summaryDays == nil {
                    remember(fetched.summary, at: selection.summaryKey, order: flight.order)
                }
            case .failure(let error as DesktopUsageError) where error.invalidatesAccount:
                invalidate(accountID: selection.accountID, credential: session.credential)
                purgeCache(accountID: selection.accountID, matching: error == .accountMismatch ? session.credential : nil)
            case .failure:
                if acceptedOrders[selection.summaryKey, default: 0] <= flight.order {
                    openings.removeValue(forKey: selection.summaryKey)
                }
            }
        }
        return try result.get()
    }

    private func session(for accountID: Int64, credential: String) -> Session {
        if let session = sessions[accountID], session.credential == credential { return session }
        return invalidate(accountID: accountID, credential: credential)
    }

    @discardableResult
    private func invalidate(accountID: Int64, credential: String) -> Session {
        for flight in Array(flights.values) where flight.selection.accountID == accountID {
            flight.task.cancel()
            flights.removeValue(forKey: flight.id)
        }
        for key in openings.keys.filter({ $0.accountID == accountID }) { openings.removeValue(forKey: key) }
        for key in acceptedOrders.keys.filter({ $0.accountID == accountID }) { acceptedOrders.removeValue(forKey: key) }
        monthBaselines.removeValue(forKey: accountID)
        let session = Session(credential: credential, generation: UUID())
        sessions[accountID] = session
        return session
    }

    private func purgeCache(accountID: Int64, matching credential: String?) {
        for content in CacheContent.all {
            let key = CacheKey(accountID: accountID, content: content)
            if let credential, cached(key)?.credentialDigest != credential { continue }
            snapshots.removeValue(forKey: key)
            if let url = cacheDirectory?.appendingPathComponent(key.filename) { try? FileManager.default.removeItem(at: url) }
        }
    }

    private func opening(for query: Selection) -> UsageSnapshot? {
        if query.overview, let last = openings[query.summaryKey], isRecent(last, period: query.period) { return last }
        return query.summaryCandidates.compactMap { openings[$0] }.filter { snapshot in
            guard isRecent(snapshot, period: query.period),
                  !query.overview || snapshot.completeWeeklyQuota(for: query.period) != nil else { return false }
            if let days = query.range.summaryDays { return (snapshot.queriedDays ?? 30) >= days }
            if query.range == .last24Hours { return snapshot.shortEnd == query.period.end - 1 }
            return true
        }.max { $0.updatedAt < $1.updatedAt }
    }

    private func isRecent(_ snapshot: UsageSnapshot, period: UsagePeriod, calendar: Bool = false) -> Bool {
        let measuredAt = calendar ? snapshot.calendarTodayMeasuredAt ?? snapshot.updatedAt : snapshot.updatedAt
        let age = period.end - Int64(measuredAt.timeIntervalSince1970)
        return snapshot.latestDay == period.today.id && (0..<60).contains(age)
    }

    private func bestSummary(for query: Selection, credential: String, allowLegacy: Bool = false,
                             requireMonthHistory: Bool = false) -> UsageSnapshot? {
        query.summaryCandidates.compactMap { key in
            guard let snapshot = cached(key),
                  snapshot.credentialDigest == credential || (allowLegacy && !query.overview && snapshot.credentialDigest == nil) else {
                return nil
            }
            let future = snapshot.updatedAt.timeIntervalSince1970 >= Double(query.period.end) + 1
            if (query.overview && future) || (query.range.summaryDays == nil && (snapshot.latestDay != query.period.today.id || future)) {
                return nil
            }
            if requireMonthHistory {
                guard snapshot.latestDay == query.period.today.id,
                      snapshot.updatedAt <= query.period.date,
                      snapshot.monthHistory != nil || (snapshot.dailySpan ?? snapshot.queriedDays ?? 0) >= 30 &&
                      (snapshot.summary(for: query.period, days: 30) != nil || snapshot.observedModels?[30] != nil ||
                       snapshot.summaries[7] != nil && snapshot.hasExplicitCoverage) else { return nil }
            }
            return snapshot
        }.max { lhs, rhs in
            if query.overview {
                let a = lhs.completeWeeklyQuota(for: query.period), b = rhs.completeWeeklyQuota(for: query.period)
                if (a != nil) != (b != nil) { return b != nil }
                return lhs.updatedAt < rhs.updatedAt
            }
            if rhs.hasExplicitCoverage && rhs.updatedAt > lhs.updatedAt { return true }
            if lhs.hasExplicitCoverage && lhs.updatedAt > rhs.updatedAt { return false }
            guard let days = query.range.summaryDays else { return lhs.updatedAt < rhs.updatedAt }
            let a = lhs.summary(for: query.period, days: days), b = rhs.summary(for: query.period, days: days)
            if (a != nil) != (b != nil) { return b != nil }
            if let a, let b, a.summaryIsPartial != b.summaryIsPartial { return a.summaryIsPartial }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
            return query.measuredSummaryDays(in: lhs) < query.measuredSummaryDays(in: rhs)
        }
    }

    private func shouldUseFallback(_ fresh: UsageSnapshot, fallback: UsageSnapshot, query: Selection) -> Bool {
        if query.overview {
            let period = query.period
            guard fresh.completeWeeklyQuota(for: period) == nil, let observed = fresh.recordedWeeklyQuota(for: period) else { return false }
            if let quota = fallback.completeWeeklyQuota(for: period) { return observed <= quota }
            // A fresh aggregate speaks for retention. Plain hourly responses can temporarily lose observations.
            return !fresh.hasExplicitCoverage && observed == 0 && (fallback.recordedWeeklyQuota(for: period) ?? 0) > 0
        }
        if !fresh.hasCoverage && !fresh.hasExplicitCoverage { return fallback.hasCoverage || fallback.hasExplicitCoverage }
        guard let days = query.range.summaryDays, fresh.summaries[days] == nil,
              (fresh.authoritativeDaySpan ?? 0) < days,
              fallback.summary(for: query.period, days: days) != nil else { return false }
        let dates = query.period.window(for: query.range).days
        let authoritative = Set(dates.suffix(fresh.authoritativeDaySpan ?? 0).map(\.id))
        return dates.allSatisfy { date in
            if let measured = fresh.daily[date.id] { return measured == fallback.daily[date.id] }
            return !authoritative.contains(date.id) || fallback.daily[date.id] == nil
        }
    }

    private func verifiedCalendar(for query: Selection, credential: String) -> UsageSnapshot? {
        guard let key = query.calendarKey else { return nil }
        if let opening = openings[key], opening.credentialDigest == credential {
            if opening.hasCoverage || opening.hasExplicitCoverage { return opening }
        }
        if let disk = cached(key), disk.credentialDigest == credential { return disk }
        if query.span == .month, let year = cached(CacheKey(accountID: query.accountID, content: .calendar(.year))),
           year.credentialDigest == credential { return year }
        return nil
    }

    private func updateCalendar(_ snapshot: UsageSnapshot, span: UsageCalendarSpan, period: UsagePeriod, credential: String,
                                order: UInt64, fetchedSpan: UsageCalendarSpan?) {
        let key = CacheKey(accountID: snapshot.accountID, content: .calendar(span))
        let previous = openings[key] ?? cached(key)
        var refreshed = snapshot
        refreshed.credentialDigest = credential
        if var previous, previous.credentialDigest == credential || previous.credentialDigest == nil {
            if previous.credentialDigest == nil { previous.dailySpan = period.days(in: span).count }
            if span == .year { refreshed.calendarHistoryAttempted = previous.calendarHistoryAttempted ?? true }
            refreshed = withPriorDays(refreshed, previous: previous, period: period)
        }
        if span == .year, fetchedSpan == .year || refreshed.calendarHistoryAttempted == nil {
            refreshed.calendarHistoryAttempted = fetchedSpan == .year
        }
        if let month = cached(CacheKey(accountID: snapshot.accountID, content: .calendar(.month))), span == .year,
           month.credentialDigest == credential, (snapshot.authoritativeDaySpan ?? 0) < 30 {
            refreshed = withPriorDays(refreshed, previous: month, period: period)
        }
        remember(refreshed, at: key, order: order)
    }

    private func withPriorDays(_ snapshot: UsageSnapshot, previous: UsageSnapshot, period: UsagePeriod) -> UsageSnapshot {
        guard let newSpan = snapshot.dailySpan else { return previous }
        let range = period.calendar.suffix(max(previous.dailySpan ?? previous.queriedDays ?? 30, newSpan))
        let knownSpan = snapshot.authoritativeDaySpan ?? 0
        let firstAuthoritativeDay = knownSpan > 0 ? range.suffix(knownSpan).first?.id : nil
        let firstCachedDay = range.first?.id ?? period.today.id
        let yesterday = period.window(for: .yesterday).days.first?.id
        let priorYesterdayAt = previous.latestDay == period.today.id ? previous.calendarCachedYesterdayAt : nil
        var merged = snapshot
        merged.dailySpan = range.count
        for (day, totals) in previous.daily where day >= firstCachedDay {
            if let firstAuthoritativeDay, day >= firstAuthoritativeDay { continue }
            if day == previous.latestDay && day != period.today.id { continue }
            if day == yesterday, merged.calendarYesterdayObservedOnly == true {
                // Native hourly rows can omit earlier consumption from this closed date.
                if let existing = merged.daily[day], merged.calendarCachedYesterdayAt == nil,
                   previous.calendarYesterdayObservedOnly == true, existing.covers(totals) {
                    continue
                }
                if merged.daily[day] != totals || priorYesterdayAt != nil {
                    merged.calendarCachedYesterdayAt = merged.calendarCachedYesterdayAt ?? priorYesterdayAt ?? previous.updatedAt
                }
                merged.calendarYesterdayObservedOnly = previous.calendarYesterdayObservedOnly
            } else if merged.daily[day] != nil {
                continue
            } else if day == yesterday {
                merged.calendarCachedYesterdayAt = priorYesterdayAt
            }
            merged.daily[day] = totals
            if day == period.today.id {
                merged.calendarTodayMeasuredAt = previous.calendarTodayMeasuredAt ?? previous.updatedAt
            }
        }
        // Saved calendar dates fill display gaps. Summaries retain their own coverage and totals.
        for days in Array(merged.summaries.keys) {
            let dates = period.calendar.suffix(days)
            guard merged.summary(for: period, days: days) == nil || dates.contains(where: { merged.daily[$0.id] != snapshot.daily[$0.id] }) else { continue }
            merged.summaries.removeValue(forKey: days)
            merged.observedModels?[days] = nil
            merged.queriedDays = min(merged.queriedDays ?? 30, days - 1)
        }
        return merged
    }

    private func remember(_ snapshot: UsageSnapshot, at key: CacheKey, order: UInt64) {
        guard acceptedOrders[key, default: 0] <= order else { return }
        if let opened = openings[key], opened.updatedAt > snapshot.updatedAt { return }
        openings[key] = snapshot
        acceptedOrders[key] = order
        guard snapshot.hasCoverage || snapshot.hasExplicitCoverage else { return }
        if let previous = cached(key), previous.credentialDigest == snapshot.credentialDigest {
            if previous.updatedAt > snapshot.updatedAt { return }
            if key.content == .overview {
                let period = UsagePeriod(now: snapshot.updatedAt, calendarSpan: .month)
                let query = Selection(accountID: snapshot.accountID, range: .last7Days, span: nil, period: period, overview: true)
                if shouldUseFallback(snapshot, fallback: previous, query: query) { return }
            } else if !snapshot.hasExplicitCoverage, previous.latestDay == snapshot.latestDay,
                      previous.summaries.keys.contains(where: { snapshot.summaries[$0] == nil }) {
                // Preserve a usable same-day summary if a native retry has only observations.
                return
            }
        }
        save(snapshot, key: key)
    }

    private func cached(_ key: CacheKey) -> UsageSnapshot? {
        if let snapshot = snapshots[key] { return snapshot }
        guard let url = cacheDirectory?.appendingPathComponent(key.filename),
              let length = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, length <= UsageHTTPBudget.maxBytes,
              let data = try? Data(contentsOf: url), data.count <= UsageHTTPBudget.maxBytes,
              let snapshot = try? JSONDecoder().decode(UsageSnapshot.self, from: data), snapshot.accountID == key.accountID else {
            return nil
        }
        snapshots[key] = snapshot
        return snapshot
    }

    private func save(_ snapshot: UsageSnapshot, key: CacheKey) {
        snapshots[key] = snapshot
        guard let directory = cacheDirectory, let data = try? JSONEncoder().encode(snapshot),
              data.count <= UsageHTTPBudget.maxBytes else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let url = directory.appendingPathComponent(key.filename)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            // The verified in-memory snapshot is still available for this run.
        }
    }

    private enum RefreshMode { case load, manual, recent }

    private struct FetchPlan {
        let span: UsageCalendarSpan?
        let updateCalendar: Bool
        var reuseYear: UsageSnapshot?
        var recentOnly = false
        var monthHistory: UsageMonthHistory?
    }

    private struct Session: Equatable {
        let credential: String
        let generation: UUID
    }

    private struct MonthBaseline {
        let day: String
        let history: UsageMonthHistory
        let order: UInt64

        init(snapshot: UsageSnapshot, period: UsagePeriod, order: UInt64) {
            day = period.today.id
            history = snapshot.monthHistory ?? UsageMonthHistory(snapshot: snapshot, period: period)
            self.order = order
        }
    }

    private struct Flight {
        let id: UUID
        let order: UInt64
        let selection: Selection
        let span: UsageCalendarSpan?
        let mode: RefreshMode
        let updatesMonthBaseline: Bool
        let task: Task<UsageFetch, Error>
        var period: UsagePeriod { selection.period }

        func matches(_ query: Selection, mode requested: RefreshMode) -> Bool {
            guard selection.accountID == query.accountID, period.today.id == query.period.today.id else { return false }
            switch requested {
            case .load: return mode != .recent
            case .manual: return mode == .manual && period.end == query.period.end
            case .recent: return mode != .load && period.end == query.period.end
            }
        }

        func canServe(_ query: Selection) -> Bool {
            guard selection.overview == query.overview else { return false }
            if let days = query.range.summaryDays, let activeDays = selection.range.summaryDays {
                if mode == .recent && days == 30 { return activeDays == days }
                return activeDays >= days || (query.span != nil && query.span == span)
            }
            return selection.range == query.range && (query.range != .last24Hours || period.end == query.period.end)
        }
    }

    private struct Selection {
        let accountID: Int64
        let range: UsageRange
        let span: UsageCalendarSpan?
        let period: UsagePeriod
        var overview = false

        var summaryKey: CacheKey { CacheKey(accountID: accountID, content: overview ? .overview : .summary(range)) }
        var calendarKey: CacheKey? { span.map { CacheKey(accountID: accountID, content: .calendar($0)) } }
        var calendarDays: ArraySlice<UsagePeriod.Day> { span.map { period.days(in: $0) } ?? [] }
        var summaryCandidates: [CacheKey] {
            guard range.summaryDays != nil else { return [summaryKey] }
            var contents: [CacheContent] = [.summary(range), .summary(range == .last7Days ? .last30Days : .last7Days), .calendar(.month)]
            if overview { contents.insert(.overview, at: 0) }
            if span != .month { contents.append(.calendar(.year)) }
            return contents.map { CacheKey(accountID: accountID, content: $0) }
        }
        func measuredSummaryDays(in snapshot: UsageSnapshot) -> Int {
            period.window(for: range).days.filter { snapshot.daily[$0.id] != nil }.count
        }
        var emptySnapshot: UsageSnapshot {
            UsageSnapshot(accountID: accountID, updatedAt: Date(timeIntervalSince1970: Double(period.end)), latestDay: period.today.id)
        }
    }

    private enum CacheContent: Hashable {
        case summary(UsageRange)
        case calendar(UsageCalendarSpan)
        case overview

        static var all: [Self] { [.overview] + UsageRange.allCases.map(Self.summary) + UsageCalendarSpan.allCases.map(Self.calendar) }
    }

    private struct CacheKey: Hashable {
        let accountID: Int64
        let content: CacheContent
        var filename: String {
            switch content {
            case .overview: return "\(accountID)-overview.json"
            case .summary(.last7Days): return "\(accountID)-recent.json"
            case .calendar(.year): return "\(accountID)-calendar.json"
            case .calendar(.month): return "\(accountID)-calendar-month.json"
            case .summary(let range): return "\(accountID)-\(range.rawValue).json"
            }
        }
    }
}
