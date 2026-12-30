import XCTest
@testable import OpenUsage

@MainActor
final class OpenAIProviderTests: XCTestCase {
    private func date(_ text: String) throws -> Date { try XCTUnwrap(OpenUsageISO8601.date(from: text)) }

    private func bucket(_ day: String, _ amounts: String...) throws -> String {
        let start = Int(try date("\(day)T00:00:00Z").timeIntervalSince1970)
        let results = amounts.map { #"{"object":"organization.costs.result","amount":{"value":\#($0),"currency":"usd"}}"# }
        return #"{"object":"bucket","start_time":\#(start),"end_time":\#(start + 86_400),"results":[\#(results.joined(separator: ","))]}"#
    }

    private func page(_ buckets: [String], next: String? = nil) -> String {
        #"{"object":"page","data":[\#(buckets.joined(separator: ","))],"has_more":\#(next != nil),"next_page":\#(next.map { "\"\($0)\"" } ?? "null")}"#
    }

    private let limit = #"{"object":"organization.spend_limit","threshold_amount":10000,"currency":"USD","interval":"month","enforcement":{"status":"inactive"}}"#

    private func spend(_ snapshot: ProviderSnapshot, _ label: String) -> Double? {
        for case .values(label, let values, _) in snapshot.lines { return values.first?.number }
        return nil
    }

    private func read(at now: Date, _ handler: @escaping @Sendable (HTTPRequest) -> HTTPResponse) async throws -> (Result<ProviderSnapshot, RefreshFailure>, [HTTPRequest]) {
        let http = RoutingHTTPClient { handler($0) }
        let runtime = try AccountProviderRuntime.forTesting(.openai, credential: .apiKey("sk-admin-test"), http: http, now: { now })
        return (await runtime.refresh(), http.requests)
    }

    func testReadsEachWindowsSpendAndTheMonthlyLimitAcrossPages() async throws {
        let now = try date("2026-12-31T04:00:00Z")
        let first = page([try bucket("2026-12-01", "4"), try bucket("2026-12-02", "1.5", "0.5")], next: "page_2")
        let second = page([try bucket("2026-12-30", "3"), try bucket("2026-12-31", #""0.25""#)])
        let limit = limit
        let (result, requests) = try await read(at: now) { request in
            if request.url.path().hasSuffix("spend_limit") { return .json(limit) }
            return .json(request.url.query()?.contains("page=page_2") == true ? second : first)
        }
        let snapshot = try result.get()

        XCTAssertEqual(spend(snapshot, "This Month"), 9.25, "a 31-day month includes its first day")
        XCTAssertEqual(spend(snapshot, "Today"), 0.25)
        XCTAssertEqual(spend(snapshot, "Yesterday"), 3)
        XCTAssertEqual(spend(snapshot, "Last 30 Days"), 5.25)
        XCTAssertTrue(snapshot.lines.contains(.progress(
            label: "Monthly Limit", used: 9.25, limit: 100, format: .dollars,
            resetsAt: try date("2027-01-01T00:00:00Z"), periodDurationMs: 31 * 86_400_000
        )), "\(snapshot.lines)")
        XCTAssertEqual(requests.count, 3)
        XCTAssertTrue(requests.allSatisfy { $0.method == "GET" && $0.headers["Authorization"] == "Bearer sk-admin-test" })
        let start = Int(try date("2026-12-01T00:00:00Z").timeIntervalSince1970)
        XCTAssertTrue(requests[0].url.query()?.contains("start_time=\(start)") == true)
    }

    func testEarlyInTheMonthReadsBack30DaysAndAQuietDayIsZero() async throws {
        let now = try date("2026-12-02T04:00:00Z")
        let costs = page([try bucket("2026-11-30", "7"), try bucket("2026-12-01"), try bucket("2026-12-02", "1")])
        let (result, requests) = try await read(at: now) { $0.url.path().hasSuffix("costs") ? .json(costs) : .status(404) }
        let snapshot = try result.get()
        XCTAssertEqual(spend(snapshot, "This Month"), 1)
        XCTAssertEqual(spend(snapshot, "Yesterday"), 0)
        XCTAssertEqual(spend(snapshot, "Last 30 Days"), 8)
        let start = Int(try date("2026-11-03T00:00:00Z").timeIntervalSince1970)
        XCTAssertTrue(requests[0].url.query()?.contains("start_time=\(start)") == true)
    }

    func testNoLimitOrNoAccessToItHidesOnlyTheLimit() async throws {
        let now = try date("2026-12-31T04:00:00Z")
        let costs = page([try bucket("2026-12-31", "2")])
        for status in [404, 403] {
            let (result, _) = try await read(at: now) { $0.url.path().hasSuffix("costs") ? .json(costs) : .status(status) }
            let snapshot = try result.get()
            XCTAssertEqual(spend(snapshot, "Today"), 2)
            XCTAssertFalse(snapshot.lines.contains { if case .progress = $0 { true } else { false } }, "\(status)")
        }
        let (failed, _) = try await read(at: now) { $0.url.path().hasSuffix("costs") ? .json(costs) : .status(503) }
        XCTAssertEqual(failed.failure?.message, ProviderError.requestFailed(503).localizedDescription)
    }

    func testAZeroWithAHugeExponentReadsAsZero() async throws {
        let costs = page([try bucket("2026-12-30", "0E-6176"), try bucket("2026-12-31", "1.25", "-0.00E-6176", "2.5E-1")])
        XCTAssertNil(try? JSONSerialization.jsonObject(with: Data(costs.utf8)), "Foundation reads it now, so the workaround can go")
        let (result, _) = try await read(at: try date("2026-12-31T04:00:00Z")) {
            $0.url.path().hasSuffix("costs") ? .json(costs) : .status(404)
        }
        let snapshot = try result.get()
        XCTAssertEqual(spend(snapshot, "Today"), 1.5)
        XCTAssertEqual(spend(snapshot, "Yesterday"), 0)
    }

    func testAnEmptyReportYieldsNoLines() async throws {
        let (result, _) = try await read(at: try date("2026-12-31T04:00:00Z")) { [limit] in
            $0.url.path().hasSuffix("costs") ? .json(#"{"object":"page","data":[],"has_more":false}"#) : .json(limit)
        }
        XCTAssertEqual(try result.get().lines, [])
    }

    func testAKeyThatCannotReadCostsSaysWhichKeyToUse() async {
        let http = RoutingHTTPClient { _ in .status(403) }
        do {
            _ = try await APIKeyLogin(kind: .openai, http: http).login(prompt: { _ in }, pastedCode: AsyncStream { $0.yield("sk-proj"); $0.finish() })
            XCTFail("a project key signed in")
        } catch {
            XCTAssertEqual(error.localizedDescription, "This key can’t read OpenAI API costs. It needs to be an Admin key that can read usage.")
        }
    }

    func testRejectsAMalformedOrForeignCurrencyReport() throws {
        let euro = #"{"data":[{"start_time":1797465600,"results":[{"amount":{"value":1,"currency":"eur"}}]}]}"#
        let texts = [euro, #"{"ok":true}"#, #"{"data":[{"results":[]}]}"#, #"{"data":[{"start_time":1797465600,"results":[{}]}]}"#,
                     #"{"data":[],"has_more":true}"#]
        for text in texts { XCTAssertThrowsError(try OpenAIUsageMapper.costsPage(Data(text.utf8)), text) }
        XCTAssertThrowsError(try OpenAIUsageMapper.spendLimit(Data(#"{"threshold_amount":100}"#.utf8)))
        let tiny = #"{"data":[{"start_time":1797465600,"results":[{"amount":{"value":"0E-6176","currency":"usd"}}]}]}"#
        XCTAssertEqual(try OpenAIUsageMapper.costsPage(Data(tiny.utf8)).days.values.first?.totals[.spend], 0)
    }
}
