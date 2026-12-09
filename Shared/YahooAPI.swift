import Foundation

struct YahooAPI {
    static let shared = YahooAPI()
    private let session: URLSession = .shared

    private struct Response: Decodable {
        let chart: Chart
    }

    private struct Chart: Decodable {
        let result: [Result]?
        let error: APIError?
    }

    private struct APIError: Decodable {
        let code: String
    }

    private struct Result: Decodable {
        let meta: Metadata
    }

    private struct Metadata: Decodable {
        let symbol: String
        let currency: String?
        let regularMarketPrice: Decimal?
        let regularMarketTime: Int64?
    }

    func fetchPrice() async throws -> Quote {
        let url = URL(string: "https://query1.finance.yahoo.com/v8/finance/chart/VWCE.DE?interval=1d&range=5d")!
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("CryptoPairs/1.0", forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
            throw PriceError.provider(LocalizedMessage("error.yahooNetwork"))
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw PriceError.provider(LocalizedMessage("error.yahooInvalidResponse"))
        }
        if http.statusCode == 429 {
            throw PriceError.yahooRateLimited(RequestBudget.retryDate(http.value(forHTTPHeaderField: "Retry-After")))
        }
        guard http.statusCode == 200 else {
            throw PriceError.provider(LocalizedMessage("error.yahooHTTP", .text(String(http.statusCode))))
        }
        return try Self.price(from: data)
    }

    static func price(from data: Data) throws -> Quote {
        let payload: Response
        do {
            payload = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw PriceError.provider(LocalizedMessage("error.yahooInvalidData"))
        }
        guard payload.chart.error == nil,
              let meta = payload.chart.result?.first(where: { $0.meta.symbol == "VWCE.DE" })?.meta else {
            throw PriceError.provider(LocalizedMessage("error.yahooMissingSymbol"))
        }
        guard meta.currency == "EUR" else {
            throw PriceError.provider(LocalizedMessage("error.yahooCurrency"))
        }
        guard let value = meta.regularMarketPrice, !value.isNaN, value > 0,
              let timestamp = meta.regularMarketTime, timestamp > 0,
              TimeInterval(timestamp) <= Date().timeIntervalSince1970 + 300 else {
            throw PriceError.provider(LocalizedMessage("error.yahooMissingQuote"))
        }
        return Quote(value: value, receivedAt: Date(), isCalculated: false,
                     marketAt: Date(timeIntervalSince1970: TimeInterval(timestamp)))
    }
}
