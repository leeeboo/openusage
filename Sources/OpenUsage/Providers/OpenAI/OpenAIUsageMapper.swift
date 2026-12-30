import Foundation

extension AccountProviderRuntime {
    func refreshOpenAI(_ credential: AccountCredential) async throws -> ProviderUsage {
        guard case .apiKey(let key) = credential else { throw ProviderError.invalidResponse }
        let client = OpenAIUsageClient(http: http)
        let asOf = now()
        let days = try await client.days(apiKey: key, now: asOf)
        return OpenAIUsageMapper.map(days: days, spendLimit: try await client.spendLimit(apiKey: key), now: asOf)
    }
}

enum OpenAIUsageMapper {
    static func map(days: [Date: UsageDay], spendLimit: Double?, now: Date) -> ProviderUsage {
        let history = UsageHistory(calendar: .utc, asOf: now, days: days)
        var lines: [MetricLine] = []
        if let spendLimit, let spent = history.summary(over: .thisMonth).usage.totals[.spend] {
            let month = Calendar.utc.dateInterval(of: .month, for: now)
            lines.append(.progress(label: "Monthly Limit", used: max(0, spent), limit: spendLimit, format: .dollars,
                                   resetsAt: month?.end, periodDurationMs: month.map { Int($0.duration * 1000) }))
        }
        return ProviderUsage(lines: lines, history: history)
    }

    /// One page of `/organization/costs`: a bucket per UTC day, whose results are empty on a day that cost
    /// nothing. `next` is the following page's cursor.
    static func costsPage(_ body: Data) throws -> (days: [Date: UsageDay], next: String?) {
        guard let object = ProviderParse.jsonObject(readable(body)), let buckets = object["data"] as? [[String: Any]] else {
            throw ProviderError.invalidResponse
        }
        var days: [Date: UsageDay] = [:]
        for bucket in buckets {
            guard let start = ProviderParse.number(bucket["start_time"]),
                  let results = bucket["results"] as? [[String: Any]] else { throw ProviderError.invalidResponse }
            let spent = try results.reduce(0) { try $0 + dollars($1) }
            let day = Calendar.utc.startOfDay(for: Date(timeIntervalSince1970: start))
            days[day, default: UsageDay(totals: .zero([.spend]))].add(UsageDay(totals: UsageTotals(values: [.spend: spent])))
        }
        guard object["has_more"] as? Bool == true else { return (days, nil) }
        guard let next = object["next_page"] as? String, !next.isEmpty else { throw ProviderError.invalidResponse }
        return (days, next)
    }

    /// OpenAI can write a zero amount as `0E-6176`, whose exponent makes `JSONSerialization` reject the
    /// whole body, so those zeros become `0`.
    private static func readable(_ body: Data) -> Data {
        Data(String(decoding: body, as: UTF8.self)
            .replacing(/("value"\s*:\s*)-?0(?:\.0+)?[eE][+\-]?\d+/) { String($0.output.1) + "0" }.utf8)
    }

    /// The limit OpenAI reports in cents.
    static func spendLimit(_ body: Data) throws -> Double? {
        guard let object = ProviderParse.jsonObject(body), let cents = ProviderParse.number(object["threshold_amount"]),
              isDollars(object["currency"]), object["interval"] as? String == "month" else {
            throw ProviderError.invalidResponse
        }
        return cents > 0 ? cents / 100 : nil
    }

    private static func dollars(_ result: [String: Any]) throws -> Double {
        guard let amount = result["amount"] as? [String: Any], let value = ProviderParse.number(amount["value"]),
              isDollars(amount["currency"]) else { throw ProviderError.invalidResponse }
        return value
    }

    private static func isDollars(_ currency: Any?) -> Bool { (currency as? String)?.lowercased() == "usd" }
}
