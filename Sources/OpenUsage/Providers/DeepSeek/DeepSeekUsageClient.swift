import Foundation

struct DeepSeekUsageClient: Sendable {
    static let balanceURL = URL(string: "https://api.deepseek.com/user/balance")!

    var http: any HTTPClient

    func fetchBalance(apiKey: String) async throws -> HTTPResponse {
        try await http.get(Self.balanceURL, bearer: apiKey, headers: ["Accept": "application/json"])
    }
}
