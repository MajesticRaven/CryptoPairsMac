import Foundation

struct KrakenAPI {
    let store: SharedStore
    let session: URLSession

    private struct Response<T: Decodable>: Decodable {
        let error: [String]
        let result: T?

        private enum CodingKeys: CodingKey { case error, result }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            error = try values.decode([String].self, forKey: .error)
            // A provider error may come with an empty result of a different type.
            result = error.isEmpty ? try values.decode(T.self, forKey: .result) : nil
        }
    }

    private static let priceLocale = Locale(identifier: "en_US_POSIX")

    // Decimal(string:) also accepts numeric prefixes such as "12.5oops".
    static func parsePrice(_ raw: String) -> Decimal? {
        var separator = false
        for byte in raw.utf8 {
            if byte == UInt8(ascii: ".") && !separator { separator = true }
            else if !(UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) { return nil }
        }
        guard let value = Decimal(string: raw, locale: priceLocale), !value.isNaN, value > 0 else { return nil }
        return value
    }

    private struct CatalogMarket: Decodable {
        let base: String
        let quote: String
        let altname: String
        let status: String
    }

    private struct Ticker: Decodable {
        let c: [String]
    }

    private struct Candle: Decodable {
        let openedAt: Date
        let close: Decimal

        init(from decoder: Decoder) throws {
            var values = try decoder.unkeyedContainer()
            let timestamp = try values.decode(Int64.self)
            _ = try values.decode(String.self) // Open
            _ = try values.decode(String.self) // High
            _ = try values.decode(String.self) // Low
            let rawClose = try values.decode(String.self)
            guard timestamp > 0,
                  let close = KrakenAPI.parsePrice(rawClose) else {
                throw PriceError.invalidResponse
            }
            openedAt = Date(timeIntervalSince1970: TimeInterval(timestamp))
            self.close = close
        }
    }

    private struct OHLCResult: Decodable {
        let candles: [String: [Candle]]

        private struct MarketKey: CodingKey {
            let stringValue: String
            let intValue: Int? = nil

            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: MarketKey.self)
            var candles: [String: [Candle]] = [:]
            for key in values.allKeys where key.stringValue != "last" {
                candles[key.stringValue] = try values.decode([Candle].self, forKey: key)
            }
            self.candles = candles
        }
    }

    func fetchCatalog() async throws -> MarketCatalog {
        let markets: [String: CatalogMarket] = try await request(
            endpoint: "AssetPairs",
            query: [URLQueryItem(name: "aclass_base", value: "currency")]
        )
        let active = markets.filter { $0.value.status == "online" }.map { id, market in
            Market(id: id, base: market.base, quote: market.quote, requestName: market.altname)
        }.sorted { $0.id < $1.id }
        guard !active.isEmpty else { throw PriceError.invalidResponse }
        return MarketCatalog(fetchedAt: Date(), markets: active)
    }

    func fetchPrices(markets: [Market]) async throws -> [String: Decimal] {
        let tickers: [String: Ticker] = try await request(
            endpoint: "Ticker",
            query: [URLQueryItem(name: "pair", value: markets.map(\.requestName).joined(separator: ","))]
        )
        var prices: [String: Decimal] = [:]
        for market in markets {
            guard let raw = tickers[market.id]?.c.first,
                  let value = Self.parsePrice(raw) else { continue }
            prices[market.id] = value
        }
        return prices
    }

    func fetchHistory(market: Market) async throws -> MarketHistory {
        let cutoff = Date().addingTimeInterval(-86_400)
        let result: OHLCResult = try await request(
            endpoint: "OHLC",
            query: [
                URLQueryItem(name: "pair", value: market.requestName),
                URLQueryItem(name: "interval", value: "5"),
                URLQueryItem(name: "since", value: String(Int(cutoff.timeIntervalSince1970) - 600))
            ]
        )
        guard let candles = result.candles[market.id], candles.count > 1,
              let current = candles.last, current.openedAt <= Date().addingTimeInterval(60),
              zip(candles, candles.dropFirst()).allSatisfy({ $0.openedAt < $1.openedAt }) else {
            throw PriceError.invalidResponse
        }
        // Kraken always includes the unfinished current candle as its last entry.
        let completed = candles.dropLast().map {
            HistoryPoint(date: $0.openedAt.addingTimeInterval(MarketHistory.candleInterval), value: $0.close)
        }
        var points = completed.filter { $0.date >= cutoff }
        guard !points.isEmpty else { throw PriceError.invalidResponse }
        if let baseline = completed.last(where: { $0.date < cutoff }) {
            points.insert(baseline, at: 0)
        }
        return MarketHistory(points: points, fetchedAt: Date())
    }

    private func request<T: Decodable>(endpoint: String, query: [URLQueryItem]) async throws -> T {
        try await store.reserveRequest()
        try Task.checkCancellation()
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.kraken.com"
        components.path = "/0/public/\(endpoint)"
        components.queryItems = query + [URLQueryItem(name: "assetVersion", value: "1")]
        guard let url = components.url else { throw PriceError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
            if error.code == .timedOut {
                throw PriceError.provider(LocalizedMessage("error.krakenTimeout"))
            }
            throw PriceError.provider(LocalizedMessage("error.krakenNetwork"))
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw PriceError.invalidResponse }
        if http.statusCode == 429 {
            let retryAt = RequestBudget.retryDate(http.value(forHTTPHeaderField: "Retry-After"))
            try Task.checkCancellation()
            throw PriceError.rateLimited(try store.recordRateLimit(retryAt: retryAt))
        }
        guard (200...299).contains(http.statusCode) else {
            throw PriceError.provider(LocalizedMessage("error.krakenHTTP", .text(String(http.statusCode))))
        }
        let payload: Response<T>
        do {
            payload = try JSONDecoder().decode(Response<T>.self, from: data)
        } catch {
            throw PriceError.invalidResponse
        }
        if !payload.error.isEmpty {
            if let throttled = payload.error.first(where: { $0.contains("Rate limit") || $0.contains("Throttled") }) {
                let rawTimestamp = throttled.split(separator: ":").last.map(String.init)
                let timestamp = rawTimestamp.flatMap {
                    Double($0.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                let retryAt: Date?
                if let timestamp, timestamp.isFinite, timestamp >= 0 {
                    retryAt = Date(timeIntervalSince1970: timestamp)
                } else {
                    retryAt = nil
                }
                try Task.checkCancellation()
                throw PriceError.rateLimited(try store.recordRateLimit(retryAt: retryAt))
            }
            if payload.error.contains("EQuery:Unknown asset pair") {
                throw PriceError.unknownMarket
            }
            throw PriceError.provider(LocalizedMessage("error.krakenProvider", .text(payload.error.joined(separator: "; "))))
        }
        guard let result = payload.result else { throw PriceError.invalidResponse }
        try Task.checkCancellation()
        try store.recordRequestSuccess()
        return result
    }

}
