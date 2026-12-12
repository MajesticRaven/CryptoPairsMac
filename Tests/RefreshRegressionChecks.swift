import Foundation
import os

// Respond locally through URLSession so the checks exercise the actual clients,
// refresh lease, shared budgets and UI store without using live provider quotas.
private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
    struct Response: Sendable {
        let body: String
        var status = 200
        var headers: [String: String] = [:]
        var delay: TimeInterval = 0
    }

    private struct State: Sendable {
        var requests: [URL] = []
        var responses: [Response] = []
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())
    static var requests: [URL] { state.withLock { $0.requests } }

    static func prepare(_ responses: [Response]) {
        state.withLock { $0 = State(responses: responses) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let response = Self.state.withLock { state in
            state.requests.append(url)
            precondition(!state.responses.isEmpty, "Unexpected request: \(url)")
            return state.responses.removeFirst()
        }
        if response.delay > 0 { Thread.sleep(forTimeInterval: response.delay) }
        let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: nil, headerFields: response.headers)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(response.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main
@MainActor
struct RefreshRegressionChecks {
    private static let eth = AppSettings.defaultPairs[0]
    private static let near = AppSettings.defaultPairs[1]
    private static let markets = [
        Market(id: "ETH/USD", base: "ETH", quote: "USD", requestName: "ETHUSD"),
        Market(id: "NEAR/USD", base: "NEAR", quote: "USD", requestName: "NEARUSD")
    ]
    private static let ticker = #"{"error":[],"result":{"ETH/USD":{"c":["2000","1"]},"NEAR/USD":{"c":["4","1"]}}}"#

    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        try await checkWidgetAndRateLimit(session)
        try await checkSelectedHistory(session)
        try await checkCancellation(session)
        try await checkManualMode(session)
        try await checkYahooCompletion(session)
        print("Refresh regression checks passed")
    }

    private static func makeStore(_ pairs: [TrackedPair], interval: Int = 10) throws -> SharedStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cryptopairs-refresh-\(UUID())")
        let store = try SharedStore(directory: directory)
        try store.saveSettings(AppSettings(pairs: pairs, refreshInterval: interval))
        try store.saveCatalog(MarketCatalog(fetchedAt: Date(), markets: markets))
        return store
    }

    private static func waitUntil(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            precondition(ContinuousClock.now < deadline, message)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func checkWidgetAndRateLimit(_ session: URLSession) async throws {
        let store = try makeStore([eth, near])
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let previous = Quote(value: 3, receivedAt: Date(timeIntervalSince1970: 1_700_000_000), isCalculated: false)
        try store.saveQuotes([near.id.uuidString: previous], for: [near], errors: [:], message: nil, attemptedAt: Date())
        let malformed = ticker.replacingOccurrences(of: #""4""#, with: #""4invalid""#)
        FixtureProtocol.prepare([.init(body: malformed), .init(body: "", status: 429, headers: ["Retry-After": "180"])])
        let refresh = PriceRefresh(store: store, session: session)
        try await refresh.refresh(.widget)
        let first = try store.readSnapshot()
        precondition(FixtureProtocol.requests.map(\.lastPathComponent) == ["Ticker"])
        precondition(first.cache.quotes[eth.id.uuidString]?.value == 2000)
        precondition(first.cache.quotes[near.id.uuidString] == previous && first.cache.errors[near.id.uuidString] != nil)
        precondition(first.history.markets.isEmpty)
        try await refresh.refresh(.widget)
        let limited = try store.readSnapshot()
        precondition(limited.retryAt.timeIntervalSinceNow > 170)
        precondition(limited.cache.quotes == first.cache.quotes && limited.cache.errors.count == 2)
        try await PriceRefresh(store: SharedStore(directory: store.directory), session: session).refresh(.widget)
        precondition(FixtureProtocol.requests.count == 2)
    }

    private static func checkSelectedHistory(_ session: URLSession) async throws {
        let store = try makeStore([eth, near])
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let timestamp = Int(Date().timeIntervalSince1970) / 300 * 300
        let candles = """
        {"error":[],"result":{"NEAR/USD":[[\(timestamp - 300),"1","2","3","4"],[\(timestamp),"5","6","7","8"]],"last":0}}
        """
        FixtureProtocol.prepare([.init(body: ticker), .init(body: candles)])
        let refresh = PriceRefresh(store: store, session: session)
        try await refresh.refresh(.quotes(.kraken, historyPair: near))
        try await refresh.refresh(.history(near))
        let requests = FixtureProtocol.requests
        precondition(requests.map(\.lastPathComponent) == ["Ticker", "OHLC"])
        precondition(requests[1].query?.contains("pair=NEARUSD") == true)
        let history = try store.readHistory()
        precondition(history.markets["NEAR/USD"]?.points.map(\.value) == [4])
        let old = MarketHistory(points: [], fetchedAt: .distantPast, retryAt: Date().addingTimeInterval(60))
        try store.saveHistory(old, for: "ETH/USD")
        try await refresh.refresh(.history(eth))
        precondition(FixtureProtocol.requests.count == 2)
    }

    private static func checkCancellation(_ session: URLSession) async throws {
        let store = try makeStore([eth])
        defer { try? FileManager.default.removeItem(at: store.directory) }
        FixtureProtocol.prepare([])
        let lease = try store.beginRefresh()!
        let pending = Task { try await PriceRefresh(store: store, session: session).refresh(.widget) }
        try await Task.sleep(for: .milliseconds(150))
        pending.cancel()
        do {
            try await pending.value
            preconditionFailure("Waiting refresh ignored cancellation")
        } catch is CancellationError {}
        store.endRefresh(lease)
        precondition(FixtureProtocol.requests.isEmpty)
        FixtureProtocol.prepare([.init(body: #"{"error":["EService:Throttled"],"result":[]}"#)])
        try await PriceRefresh(store: store, session: session).refresh(.widget)
        let snapshot = try store.readSnapshot()
        precondition(snapshot.retryAt > Date() && snapshot.cache.errors[eth.id.uuidString]?.key == "error.krakenRateLimit")
    }

    private static func checkManualMode(_ session: URLSession) async throws {
        let store = try makeStore([eth])
        defer { try? FileManager.default.removeItem(at: store.directory) }
        FixtureProtocol.prepare([.init(body: ticker)])
        let prices = PriceStore(persistence: store, session: session, reloadWidget: {})
        prices.setActive(true)
        try await waitUntil("Prices must appear before OHLC finishes") {
            prices.isRefreshing && prices.cache.quotes[eth.id.uuidString]?.value == 2000
        }
        precondition(prices.setRefreshInterval(0) == nil)
        try await waitUntil("Manual mode must cancel automatic history") { !prices.isRefreshing }
        await prices.selectPair(eth)
        precondition(prices.effectiveInterval == 0 && prices.history.markets.isEmpty)
        precondition(FixtureProtocol.requests.map(\.lastPathComponent) == ["Ticker"])
        prices.setActive(false)
        prices.requestRefresh()
        precondition(!prices.isRefreshing)
    }

    private static func checkYahooCompletion(_ session: URLSession) async throws {
        let store = try makeStore([.vanguard], interval: 3600)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let yahoo = #"{"chart":{"result":[{"meta":{"symbol":"VWCE.DE","currency":"EUR","regularMarketPrice":123.45,"regularMarketTime":1700000000}}]}}"#
        FixtureProtocol.prepare([.init(body: yahoo, delay: 0.3)])
        var reloads = 0
        var prices: PriceStore? = PriceStore(persistence: store, session: session, reloadWidget: { reloads += 1 })
        prices?.setActive(true)
        try await waitUntil("Yahoo request did not start") { FixtureProtocol.requests.count == 1 }
        prices?.setActive(false)
        try await waitUntil("Widget was not notified after Yahoo completed") { reloads > 0 }
        let saved = try store.readSnapshot()
        precondition(saved.cache.quotes[TrackedPair.vanguard.id.uuidString]?.value == 123.45)
        precondition(saved.yahooNextRequestAt.timeIntervalSinceNow > 1790)
        prices?.setActive(true)
        try await waitUntil("Reload after activation missed the Yahoo quote") { prices?.cache.quotes.count == 1 }
        try await PriceRefresh(store: store, session: session).refresh(.widget)
        precondition(FixtureProtocol.requests.count == 1)
        let released = { [weak prices] in prices == nil }
        prices = nil
        try await waitUntil("Polling retained its owner while sleeping", released)
    }
}
