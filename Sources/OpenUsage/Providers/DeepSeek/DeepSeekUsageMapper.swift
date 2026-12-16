import Foundation

/// Maps `/user/balance`: one `balance_infos` entry per currency the account holds, each with its total
/// balance (granted plus topped up) as a decimal string.
enum DeepSeekUsageMapper {
    static func map(_ body: Data) throws -> ProviderUsage {
        guard let object = ProviderParse.jsonObject(body),
              let infos = object["balance_infos"] as? [[String: Any]] else {
            throw ProviderError.invalidResponse
        }
        let values = try infos.map { info in
            guard let currency = (info["currency"] as? String)?.trimmed, !currency.isEmpty,
                  let total = ProviderParse.number(info["total_balance"]) else {
                throw ProviderError.invalidResponse
            }
            return MetricValue(number: max(0, total), kind: .dollars, currencyCode: currency.uppercased())
        }
        let lines: [MetricLine] = values.isEmpty ? [] : [.values(label: "Balance", values: values)]
        return ProviderUsage(plan: nil, lines: lines)
    }
}
