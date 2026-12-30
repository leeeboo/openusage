import Foundation

/// Reads an OpenAI API organization's costs and its monthly spend limit with an Admin key. OpenAI has no
/// API for the prepaid credit balance.
struct OpenAIUsageClient: Sendable {
    static let costsURL = URL(string: "https://api.openai.com/v1/organization/costs")!
    static let spendLimitURL = URL(string: "https://api.openai.com/v1/organization/spend_limit")!
    /// Bounds the page loop should OpenAI ever repeat its cursor.
    static let maxPages = 5

    var http: any HTTPClient

    /// What each UTC day cost, from the start of the month or 30 days back, whichever is earlier.
    func days(apiKey: String, now: Date) async throws -> [Date: UsageDay] {
        let calendar = Calendar.utc
        let span = UsageHistory.dayStarts(0..<30, now: now, calendar: calendar)
        guard let oldest = span.last, let month = calendar.dateInterval(of: .month, for: now)?.start else {
            throw ProviderError.invalidResponse
        }
        let query = [
            URLQueryItem(name: "start_time", value: String(Int(min(oldest, month).timeIntervalSince1970))),
            URLQueryItem(name: "bucket_width", value: "1d"),
            URLQueryItem(name: "limit", value: "31")
        ]
        var days: [Date: UsageDay] = [:]
        var cursor: String?
        for _ in 0..<Self.maxPages {
            let url = Self.costsURL.appending(queryItems: query + (cursor.map { [URLQueryItem(name: "page", value: $0)] } ?? []))
            let response = try await get(url, apiKey: apiKey)
            if response.statusCode == 403, ProviderError.isAuthFailure(response) {
                throw ProviderError.keyRejected("This key can’t read OpenAI API costs. It needs to be an Admin key that can read usage.")
            }
            try ProviderError.requireSuccess(response, kind: .openai)
            let page = try OpenAIUsageMapper.costsPage(response.body)
            for (day, usage) in page.days { days[day, default: UsageDay(totals: .zero([.spend]))].add(usage) }
            guard let next = page.next else { return days }
            cursor = next
        }
        throw ProviderError.invalidResponse
    }

    /// The organization's monthly spend limit in dollars; nil when it has none, or when the key may read
    /// costs but not the limit.
    func spendLimit(apiKey: String) async throws -> Double? {
        let response = try await get(Self.spendLimitURL, apiKey: apiKey)
        if response.statusCode == 404 { return nil }
        if ProviderError.isAuthFailure(response) {
            AppLog.info(LogTag.plugin("openai"), "spend limit: HTTP \(response.statusCode), so the card shows none")
            return nil
        }
        try ProviderError.requireSuccess(response, kind: .openai)
        return try OpenAIUsageMapper.spendLimit(response.body)
    }

    private func get(_ url: URL, apiKey: String) async throws -> HTTPResponse {
        try await http.get(url, bearer: apiKey, headers: ["Accept": "application/json"])
    }
}
