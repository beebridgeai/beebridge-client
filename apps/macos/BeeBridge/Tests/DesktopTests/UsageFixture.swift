import Foundation
@testable import BeeBridgeDesktop

actor UsageFixture {
    static let now = Date(timeIntervalSince1970: 1_796_629_740)
    private(set) var requests: [Request] = []
    private(set) var consumedBytes = 0
    private var bodyBytesByPath: [String: Int] = [:]
    private var events: [Event]
    private let maxRange: Int
    private let exportEnabled: Bool
    private let endpointAvailable: Bool
    private let exactWindowAvailable: Bool
    private let aggregateOverride: UsageHTTPResponse?
    private let footerAdjustment: Int
    private let overlapPages: Bool
    private var aggregateUncoveredDays: Int
    private var hold = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var responseWaiters: [CheckedContinuation<Void, Never>] = []
    private var profileStatus = 200

    init(events: [Event], maxRange: Int = 365, exportEnabled: Bool = true,
         endpointAvailable: Bool = false, footerAdjustment: Int = 0,
         overlapPages: Bool = false, aggregateUncoveredDays: Int = 0, aggregateOverride: UsageHTTPResponse? = nil,
         exactWindowAvailable: Bool = false) {
        self.events = events
        self.maxRange = maxRange
        self.exportEnabled = exportEnabled
        self.endpointAvailable = endpointAvailable
        self.exactWindowAvailable = exactWindowAvailable
        self.aggregateOverride = aggregateOverride
        self.footerAdjustment = footerAdjustment
        self.overlapPages = overlapPages
        self.aggregateUncoveredDays = aggregateUncoveredDays
    }

    func replace(events: [Event]) { self.events = events }
    func setUncoveredDays(_ count: Int) { aggregateUncoveredDays = count }
    func responseBytes(for path: String) -> Int { bodyBytesByPath[path, default: 0] }
    func setProfileStatus(_ status: Int) { profileStatus = status }
    func holdProfile() { hold = true }
    func releaseProfile() {
        hold = false
        for continuation in responseWaiters { continuation.resume() }
        responseWaiters.removeAll()
    }

    func waitUntilProfileRequested() async {
        if requests.contains(where: { $0.path == "/api/user/self" }) { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    struct Request: Sendable {
        let path: String
        let auth: String?
        let limit: Int
        let start: Int64
        let end: Int64
        let consume: Bool
        let page: Int
        let view: String?
        let accountID: Int64
    }

    struct Event: Sendable {
        var day = 0
        var hour: Int
        var second = 0
        var model = "gpt"
        var quota: Int64 = 170
        var prompt: Int64 = 100
        var completion: Int64 = 10
        var other = #"{"cache_tokens":10}"#

        var timestamp: Int64 {
            let midnight = Int64(UsageFixture.now.timeIntervalSince1970) / 86_400 * 86_400 - 8 * 3_600
            return midnight + Int64((hour - day * 24) * 3_600 + second)
        }

        var totals: UsageTotals { UsageTotals(calls: 1, tokens: prompt + completion, quota: quota) }

        func raw(id: Int, accountID: Int64, requestID: Int? = nil) -> [String: Any] {
            ["id": id, "user_id": accountID, "created_at": timestamp, "type": 2, "content": "",
             "username": "synthetic", "token_name": "Synthetic Desktop", "model_name": model, "quota": quota,
             "prompt_tokens": prompt, "completion_tokens": completion, "use_time": 13, "is_stream": true,
             "channel": 17, "channel_name": "", "token_id": 723, "group": "auto", "ip": "",
             "request_id": "20261207-synthetic-request-\(requestID ?? id)", "other": other]
        }
    }

    func respond(_ urlRequest: URLRequest, limit: Int) async throws -> UsageHTTPResponse {
        let result = try await response(to: urlRequest, limit: limit)
        consumedBytes += min(limit, result.data.count)
        if let path = urlRequest.url?.path { bodyBytesByPath[path, default: 0] += min(limit, result.data.count) }
        if result.data.count > limit { throw DesktopUsageError.overBudget }
        return result
    }

    private func response(to urlRequest: URLRequest, limit: Int) async throws -> UsageHTTPResponse {
        let url = urlRequest.url!
        let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(uniqueKeysWithValues: params.map { ($0.name, $0.value ?? "") })
        let auth = urlRequest.value(forHTTPHeaderField: "Authorization")
        let accountID: Int64 = auth == "Bearer synthetic-b" ? 124 : 123
        let request = Request(path: url.path, auth: auth, limit: limit,
                              start: Int64(query["start_timestamp"] ?? "") ?? 0,
                              end: Int64(query["end_timestamp"] ?? "") ?? 0,
                              consume: query["type"] == "2", page: Int(query["p"] ?? "") ?? 0,
                              view: query["view"], accountID: accountID)
        requests.append(request)
        if request.path == "/api/user/self" {
            for continuation in waiters { continuation.resume() }
            waiters.removeAll()
            if hold { await withCheckedContinuation { responseWaiters.append($0) } }
            if profileStatus != 200 { return Self.http(status: profileStatus) }
            return Self.json(["id": accountID, "username": "synthetic", "request_count": events.count, "used_quota": events.reduce(0) { $0 + $1.quota }])
        }
        if request.path == "/api/status" {
            return Self.json(["log_max_range_days": maxRange, "enable_data_export": true, "log_export_enabled": exportEnabled])
        }
        let selected = events.filter { (request.start...request.end).contains($0.timestamp) }
        switch request.path {
        case "/api/log/self/stat":
            return Self.json(["quota": selected.reduce(0) { $0 + $1.quota }, "rpm": 999, "tpm": 999])
        case "/api/data/self":
            struct Bucket: Hashable {
                let model: String
                let hour: Int64
            }
            var buckets: [Bucket: UsageTotals] = [:]
            for event in selected {
                let bucket = Bucket(model: event.model, hour: event.timestamp / 3600 * 3600)
                try buckets[bucket, default: UsageTotals()].add(event.totals)
            }
            let rows = buckets.map { key, value -> [String: Any] in
                ["id": 0, "user_id": accountID, "username": "synthetic", "model_name": key.model, "created_at": key.hour,
                 "use_group": "", "token_id": 0, "channel_id": 0, "node_name": "", "count": value.calls, "quota": value.quota,
                 "token_used": value.tokens, "cache_read_tokens": 1, "cache_creation_tokens": 0]
            }
            return Self.json(rows)
        case "/api/log/self/export":
            return Self.export(events: selected, accountID: accountID, footer: selected.count + footerAdjustment)
        case "/api/log/self":
            let startIndex = (request.page - 1) * 100
            let pageOffset = overlapPages && startIndex > 0 ? startIndex - 1 : startIndex
            let items = selected.dropFirst(pageOffset).prefix(min(100, selected.count - startIndex)).enumerated().map { index, event in
                event.raw(id: startIndex + index + 1, accountID: accountID, requestID: pageOffset + index + 1)
            }
            return Self.json(["page": request.page, "page_size": 100, "total": selected.count, "items": items])
        case "/desktop/v1/usage":
            if request.view == "interval", exactWindowAvailable { return try interval(events: selected, request: request) }
            if let aggregateOverride { return aggregateOverride }
            if endpointAvailable { return try aggregate(events: selected, request: request) }
            return Self.http(status: 404)
        default:
            return Self.http(status: 404)
        }
    }

    private func aggregate(events: [Event], request: Request) throws -> UsageHTTPResponse {
        let period = UsagePeriod(now: Self.now)
        var days: [[String: Any]] = []
        let coveredDays = period.calendar.dropLast(aggregateUncoveredDays)
        for day in coveredDays where day.start >= request.start && day.start <= request.end {
            var totals = UsageTotals()
            for event in events where event.timestamp >= day.start && event.timestamp < day.start + 86_400 {
                try totals.add(event.totals)
            }
            days.append(["date": day.id, "metrics": Self.metrics(totals)])
        }
        var summaries: [[String: Any]] = []
        for duration in [7, 30] {
            let rangeStart = period.calendar.suffix(duration).first!.start
            guard rangeStart >= request.start else { continue }
            let measured = coveredDays.filter { $0.start >= rangeStart && $0.start <= request.end }
            guard let last = measured.last else { continue }
            var totals: [String: UsageTotals] = [:]
            for event in events where event.timestamp >= rangeStart && event.timestamp < last.start + 86_400 {
                try totals[event.model, default: UsageTotals()].add(event.totals)
            }
            summaries.append(["days": duration, "coverage": measured.count == duration ? "complete" : "observed_partial",
                              "models": totals.map { ["name": $0.key, "metrics": Self.metrics($0.value)] },
                              "cache_read_tokens": totals.isEmpty ? "0" : "100", "cache_input_tokens": totals.isEmpty ? "0" : "1000"])
        }
        var result: [String: Any] = ["account_id": request.accountID, "timezone": "Asia/Shanghai", "start_timestamp": request.start,
                                     "end_timestamp": request.end, "days": days, "summaries": summaries]
        if exactWindowAvailable { result["supports_exact_window"] = true }
        return Self.json(result)
    }

    private func interval(events: [Event], request: Request) throws -> UsageHTTPResponse {
        let period = UsagePeriod(now: Date(timeIntervalSince1970: Double(request.end)))
        let dates = period.calendar.filter { $0.start <= request.end && $0.start + 86_400 > request.start }
        var days: [String: UsageTotals] = [:]
        var hours: [Int64: UsageTotals] = [:]
        var models: [String: UsageTotals] = [:]
        var total = UsageTotals()
        for event in events {
            guard let date = dates.last(where: { $0.start <= event.timestamp }) else { continue }
            try days[date.id, default: UsageTotals()].add(event.totals)
            try hours[UsageWindow.hourStart(at: event.timestamp), default: UsageTotals()].add(event.totals)
            try models[event.model, default: UsageTotals()].add(event.totals)
            try total.add(event.totals)
        }
        let data: Any = if events.isEmpty {
            NSNull()
        } else {
            ["coverage": days.count == dates.count ? "complete" : "observed_partial",
             "metrics": Self.metrics(total), "models": models.map { ["name": $0.key, "metrics": Self.metrics($0.value)] },
             "hours": hours.map { ["start_timestamp": $0.key, "metrics": Self.metrics($0.value)] },
             "cache_read_tokens": "0", "cache_input_tokens": "100"] as [String: Any]
        }
        return Self.json(["account_id": request.accountID, "timezone": "Asia/Shanghai", "start_timestamp": request.start,
                          "end_timestamp": request.end, "summaries": [], "supports_exact_window": true,
                          "days": days.map { ["date": $0.key, "metrics": Self.metrics($0.value)] }, "interval": data])
    }

    private static func metrics(_ totals: UsageTotals) -> [String: Any] {
        ["calls": totals.calls, "tokens": totals.tokens, "quota": totals.quota]
    }

    static func http(status: Int) -> UsageHTTPResponse { UsageHTTPResponse(status: status, mediaType: "application/json", data: Data()) }

    static func json(_ data: Any) -> UsageHTTPResponse {
        UsageHTTPResponse(status: 200, mediaType: "application/json", data: encode(["success": true, "message": "", "data": data]))
    }

    static func export(events: [Event], accountID: Int64, footer: Int? = nil) -> UsageHTTPResponse {
        var data = Data()
        for (index, event) in events.enumerated() {
            data.append(encode(event.raw(id: index + 1, accountID: accountID)))
            data.append(10)
        }
        if footer != -1 { data.append(json(["count": footer ?? events.count]).data) }
        return UsageHTTPResponse(status: 200, mediaType: "application/x-ndjson", data: data)
    }

    private static func encode(_ value: Any) -> Data { try! JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]) }

    static let newAPIShell = UsageHTTPResponse(status: 200, mediaType: "text/html", data: Data("""
        <!doctype html>
        <html lang="en">
          <head>
            <meta charset="UTF-8" />
            <meta name="google" content="notranslate" />
            <title>New API</title>
            <script>
              try { localStorage.getItem('newapi:theme:v1:mode') } catch (e) {}
            </script>
            <script defer src="/static/js/index.1ed0c91818.js"></script>
            <link href="/static/css/index.b2ddf7e07f.css" rel="stylesheet">
          </head>
          <body>
            <div id="root" translate="no" class="notranslate"></div>
          </body>
        </html>
        """.utf8))

    static let gptMetadata = #"{"cache_tokens":4096,"model_ratio":24,"group_ratio":0.3,"completion_ratio":5,"cache_ratio":0.1,"frt":1752,"request_path":"/v1/chat/completions","stream_status":{"status":"ok","response_status":"completed"},"usage_semantic":"openai"}"#
    static let claudeMetadata = #"{"cache_tokens":4096,"model_ratio":24,"group_ratio":0.3,"completion_ratio":5,"cache_ratio":0.1,"frt":1752,"request_path":"/v1/messages","stream_status":{"status":"ok","response_status":"completed"},"usage_semantic":"anthropic","cache_creation_tokens":1024}"#
}
