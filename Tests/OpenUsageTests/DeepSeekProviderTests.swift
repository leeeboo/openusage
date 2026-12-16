import XCTest
@testable import OpenUsage

@MainActor
final class DeepSeekProviderTests: XCTestCase {
    // The shape DeepSeek documents for GET /user/balance.
    private let cnyBalance = #"""
    {"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"110.00","granted_balance":"10.00","topped_up_balance":"100.00"}]}
    """#

    func testMapsTheTotalBalanceWithItsCurrency() throws {
        let usage = try DeepSeekUsageMapper.map(Data(cnyBalance.utf8))
        XCTAssertNil(usage.plan)
        XCTAssertEqual(usage.lines, [.values(label: "Balance", values: [MetricValue(number: 110, kind: .dollars, currencyCode: "CNY")])])
    }

    func testKeepsEveryCurrencyTheAccountHolds() throws {
        let body = #"{"is_available":false,"balance_infos":[{"currency":"CNY","total_balance":"0.00"},{"currency":"usd","total_balance":"2.5"}]}"#
        let usage = try DeepSeekUsageMapper.map(Data(body.utf8))
        XCTAssertEqual(usage.lines, [.values(label: "Balance", values: [
            MetricValue(number: 0, kind: .dollars, currencyCode: "CNY"),
            MetricValue(number: 2.5, kind: .dollars, currencyCode: "USD")
        ])])
    }

    func testAnAccountWithNoBalanceEntriesShowsNoRow() throws {
        XCTAssertEqual(try DeepSeekUsageMapper.map(Data(#"{"is_available":false,"balance_infos":[]}"#.utf8)).lines, [])
    }

    func testRejectsAMalformedResponse() {
        for text in [#"{"ok":true}"#, #"{"balance_infos":[{"currency":"CNY"}]}"#,
                     #"{"balance_infos":[{"total_balance":"1.00"}]}"#, #"{"balance_infos":[{"currency":"CNY","total_balance":"abc"}]}"#] {
            XCTAssertThrowsError(try DeepSeekUsageMapper.map(Data(text.utf8)), text)
        }
    }

    func testRefreshReadsTheBalanceWithTheKey() async throws {
        let http = RoutingHTTPClient { [cnyBalance] _ in .json(cnyBalance) }
        let runtime = try AccountProviderRuntime.forTesting(.deepseek, credential: .apiKey("sk-test"), http: http)
        let snapshot = try await runtime.refresh().get()
        XCTAssertEqual(snapshot.lines, [.values(label: "Balance", values: [MetricValue(number: 110, kind: .dollars, currencyCode: "CNY")])])
        XCTAssertEqual(http.requests.map(\.url), [DeepSeekUsageClient.balanceURL])
        XCTAssertEqual(http.requests.first?.headers["Authorization"], "Bearer sk-test")
    }
}
