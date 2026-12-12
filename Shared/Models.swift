import Foundation

enum AppIdentity {
    static let groupID = Bundle.main.object(forInfoDictionaryKey: "CryptoPairsAppGroup") as? String
    static let widgetKind = "CryptoPairsMacWidget"
}

struct TrackedPair: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var base: String
    var quote: String
    var source: PairSource?

    init(id: UUID = UUID(), base: String, quote: String, source: PairSource? = nil) {
        self.id = id
        self.base = base
        self.quote = quote
        self.source = source
    }

    var symbol: String { "\(base)/\(quote)" }
    var isYahooMarket: Bool { source == .yahooMarket }

    static let vanguard = TrackedPair(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000005")!,
        base: "VWCE", quote: "EUR", source: .yahooMarket
    )
}

enum PairSource: String, Codable, Sendable {
    // Keep the stored identifier so installed watchlists retain their ETF.
    case yahooMarket = "yahooAsk"
}

struct RefreshSources: OptionSet, Sendable {
    let rawValue: Int

    static let kraken = Self(rawValue: 1)
    static let yahoo = Self(rawValue: 2)
    static let all: Self = [.kraken, .yahoo]
}

struct RefreshSchedule {
    let kraken: Date?
    let yahoo: Date?

    var nextDate: Date? { [kraken, yahoo].compactMap { $0 }.min() }

    func dueSources(at date: Date) -> RefreshSources {
        var sources: RefreshSources = []
        if let kraken, kraken <= date { sources.insert(.kraken) }
        if let yahoo, yahoo <= date { sources.insert(.yahoo) }
        return sources
    }
}

struct AppSettings: Codable, Equatable, Sendable {
    var pairs: [TrackedPair]
    var refreshInterval: Int
    var yahooETFAdded: Bool?
    private var languageCode: String?

    var language: AppLanguage {
        get { languageCode.flatMap(AppLanguage.init(rawValue:)) ?? .english }
        set { languageCode = newValue.rawValue }
    }

    init(pairs: [TrackedPair] = Self.defaultPairs, refreshInterval: Int = 10, yahooETFAdded: Bool? = true) {
        self.pairs = pairs
        self.refreshInterval = refreshInterval
        self.yahooETFAdded = yahooETFAdded
    }

    func refreshSchedule(interval: Int, lastKrakenRefresh: Date?, krakenRetryAt: Date,
                         lastYahooRequest: Date?, yahooNextRequestAt: Date) -> RefreshSchedule {
        guard interval > 0 else { return RefreshSchedule(kraken: nil, yahoo: nil) }
        let tracksKraken = pairs.contains { !$0.isYahooMarket }
        let tracksYahoo = pairs.contains(where: \.isYahooMarket)
        let krakenDue = max(lastKrakenRefresh?.addingTimeInterval(TimeInterval(interval)) ?? .distantPast, krakenRetryAt)
        let yahooOnlyDue = lastYahooRequest?.addingTimeInterval(TimeInterval(interval)) ?? .distantPast
        let yahooDue = tracksKraken ? yahooNextRequestAt : max(yahooNextRequestAt, yahooOnlyDue)
        return RefreshSchedule(kraken: tracksKraken ? krakenDue : nil, yahoo: tracksYahoo ? yahooDue : nil)
    }

    static let defaultPairs = [
        TrackedPair(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, base: "ETH", quote: "USD"),
        TrackedPair(id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!, base: "NEAR", quote: "USD"),
        TrackedPair(id: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!, base: "NEAR", quote: "ETH"),
        .vanguard
    ]
}

struct Market: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let base: String
    let quote: String
    let requestName: String
}

struct MarketCatalog: Codable, Sendable {
    let fetchedAt: Date
    let markets: [Market]
    let retryAt: Date?
    private struct Symbol: Hashable, Sendable {
        let base: String
        let quote: String
    }
    private let marketIDs: [Symbol: String]
    private enum CodingKeys: CodingKey { case fetchedAt, markets, retryAt }

    init(fetchedAt: Date, markets: [Market], retryAt: Date? = nil) {
        self.fetchedAt = fetchedAt
        self.markets = markets
        self.retryAt = retryAt
        var index: [Symbol: String] = [:]
        index.reserveCapacity(markets.count)
        // Keep the first match, just as a lookup in the sorted catalog would.
        for market in markets {
            let symbol = Symbol(base: market.base, quote: market.quote)
            if index[symbol] == nil { index[symbol] = market.id }
        }
        marketIDs = index
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(fetchedAt: values.decode(Date.self, forKey: .fetchedAt),
                      markets: values.decode([Market].self, forKey: .markets),
                      retryAt: values.decodeIfPresent(Date.self, forKey: .retryAt))
    }

    func isExpired(at date: Date = Date()) -> Bool {
        date.timeIntervalSince(fetchedAt) >= 86_400
    }

    var assets: [String] {
        Array(Set(markets.flatMap { [$0.base, $0.quote] })).sorted()
    }

    func route(for pair: TrackedPair) -> PriceRoute? {
        guard !pair.isYahooMarket, pair.base != pair.quote else { return nil }
        if let direct = leg(base: pair.base, quote: pair.quote) {
            return PriceRoute(numerator: direct, denominator: nil)
        }
        guard let base = leg(base: pair.base, quote: "USD"),
              let quote = leg(base: pair.quote, quote: "USD") else { return nil }
        return PriceRoute(numerator: base, denominator: quote)
    }

    private func leg(base: String, quote: String) -> PriceLeg? {
        if let id = marketIDs[Symbol(base: base, quote: quote)] {
            return PriceLeg(marketID: id, inverted: false)
        }
        if let id = marketIDs[Symbol(base: quote, quote: base)] {
            return PriceLeg(marketID: id, inverted: true)
        }
        return nil
    }

    func uniqueMarketIDs(for pairs: [TrackedPair]) -> [String] {
        var ids = Set<String>()
        for pair in pairs {
            guard let route = route(for: pair) else { continue }
            ids.insert(route.numerator.marketID)
            if let id = route.denominator?.marketID { ids.insert(id) }
        }
        return ids.sorted()
    }

    func minimumInterval(for pairs: [TrackedPair]) -> Int {
        let marketCount = uniqueMarketIDs(for: pairs).count
        let priceRequests = (marketCount + 49) / 50
        let historyRequests = marketCount == 0 ? 0 : 1
        return max(5, 2 * (priceRequests + historyRequests))
    }
}

struct PriceLeg: Sendable {
    let marketID: String
    let inverted: Bool

    func value(_ price: Decimal?) -> Decimal? {
        guard let price, !price.isNaN, price > 0 else { return nil }
        guard inverted else { return price }
        let result = 1 / price
        return result.isNaN || result <= 0 ? nil : result
    }
}

struct PriceRoute: Sendable {
    let numerator: PriceLeg
    let denominator: PriceLeg?

    var marketIDs: [String] { denominator.map { [numerator.marketID, $0.marketID] } ?? [numerator.marketID] }
    var isCalculated: Bool { denominator != nil || numerator.inverted }

    func value(prices: [String: Decimal]) -> Decimal? {
        value(prices[numerator.marketID], denominator.flatMap { prices[$0.marketID] })
    }

    private func value(_ first: Decimal?, _ second: Decimal?) -> Decimal? {
        guard let base = numerator.value(first) else { return nil }
        guard let denominator else { return base }
        guard let quote = denominator.value(second) else { return nil }
        let value = base / quote
        return value.isNaN || value <= 0 ? nil : value
    }

    func history(from markets: [String: MarketHistory]) -> [HistoryPoint] {
        guard let points = markets[numerator.marketID]?.points else { return [] }
        if !isCalculated { return points.filter { !$0.value.isNaN && $0.value > 0 } }
        var pricesByDate: [Date: Decimal] = [:]
        if let denominator {
            guard let other = markets[denominator.marketID]?.points else { return [] }
            pricesByDate.reserveCapacity(other.count)
            for point in other { pricesByDate[point.date] = point.value }
        }
        return points.compactMap { point in
            guard let value = value(point.value, pricesByDate[point.date]) else { return nil }
            return HistoryPoint(date: point.date, value: value)
        }
    }
}

struct HistoryPoint: Codable, Hashable, Sendable {
    let date: Date
    let value: Decimal
}

struct MarketHistory: Codable, Equatable, Sendable {
    static let candleInterval: TimeInterval = 300
    let points: [HistoryPoint]
    let fetchedAt: Date
    var retryAt: Date?
    var error: LocalizedMessage?

    func needsRefresh(at now: Date) -> Bool {
        guard (retryAt ?? .distantPast) <= now else { return false }
        // Candles close on UTC boundaries, independently of when the last
        // request happened to finish.
        let current = floor(now.timeIntervalSince1970 / Self.candleInterval)
        return floor(fetchedAt.timeIntervalSince1970 / Self.candleInterval) < current
    }

    init(points: [HistoryPoint], fetchedAt: Date, retryAt: Date? = nil, error: LocalizedMessage? = nil) {
        self.points = points
        self.fetchedAt = fetchedAt
        self.retryAt = retryAt
        self.error = error
    }
}

struct HistoryCache: Codable, Sendable {
    var markets: [String: MarketHistory] = [:]

    func refreshOrder(_ left: String, _ right: String) -> Bool {
        func priority(_ id: String) -> Date {
            guard let history = markets[id] else { return .distantPast }
            return max(history.fetchedAt, history.retryAt ?? .distantPast)
        }
        let a = priority(left)
        let b = priority(right)
        return a == b ? left < right : a < b
    }
}

struct Quote: Codable, Hashable, Sendable {
    let value: Decimal
    let receivedAt: Date
    let isCalculated: Bool
    let previousValue: Decimal?
    let marketAt: Date?

    init(value: Decimal, receivedAt: Date, isCalculated: Bool, previousValue: Decimal? = nil, marketAt: Date? = nil) {
        self.value = value
        self.receivedAt = receivedAt
        self.isCalculated = isCalculated
        self.previousValue = previousValue
        self.marketAt = marketAt
    }

    func convertedValue(amount text: String, reversed: Bool) -> Decimal? {
        guard let amount = PriceFormat.quantity(text), value > 0 else { return nil }
        let result = reversed ? amount / value : amount * value
        guard !result.isNaN, result >= 0, amount == 0 || result > 0 else { return nil }
        return result
    }

    var movement: PriceMovement {
        guard let previousValue else { return .unknown }
        if value > previousValue { return .up }
        if value < previousValue { return .down }
        return .unchanged
    }
}

enum PriceMovement: Sendable {
    case up
    case down
    case unchanged
    case unknown
}

struct QuoteCache: Codable, Sendable {
    var quotes: [String: Quote] = [:]
    var errors: [String: LocalizedMessage] = [:]
    var message: LocalizedMessage?
    var lastAttempt: Date?
}

enum PriceError: LocalizedError {
    case storageUnavailable
    case catalogUnavailable
    case invalidResponse
    case provider(LocalizedMessage)
    case rateLimited(Date)
    case unknownMarket
    case yahooRateLimited(Date?)

    var errorDescription: String? { message.text(in: Translations()) }

    var message: LocalizedMessage {
        switch self {
        case .storageUnavailable:
            return LocalizedMessage("error.containerUnavailable")
        case .catalogUnavailable:
            return LocalizedMessage("error.catalogUnavailable")
        case .invalidResponse:
            return LocalizedMessage("error.krakenInvalid")
        case .provider(let message):
            return message
        case .rateLimited(let date):
            return LocalizedMessage("error.krakenRateLimit", .date(date))
        case .unknownMarket:
            return LocalizedMessage("error.krakenUnknownMarket")
        case .yahooRateLimited:
            return LocalizedMessage("error.yahooRateLimit")
        }
    }

    static func message(for error: Error) -> LocalizedMessage {
        if let priceError = error as? PriceError { return priceError.message }
        return LocalizedMessage("error.storageDetail", .text(error.localizedDescription))
    }
}

enum PriceFormat {
    private static let numberStyle = Decimal.FormatStyle.number
        .precision(.fractionLength(0...6))

    static func value(_ value: Decimal, locale: Locale) -> String {
        let numberStyle = numberStyle.locale(locale)
        if value > 0 && value < Decimal(1) / 1_000_000 {
            return value.formatted(numberStyle.notation(.scientific))
        }
        let formatted = value.formatted(numberStyle)
        return formatted.count > 24 ? value.formatted(numberStyle.notation(.scientific)) : formatted
    }

    static func quantity(_ text: String) -> Decimal? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard !raw.isEmpty, raw.contains(where: { $0.isASCII && $0.isNumber }),
              raw.allSatisfy({ ($0.isASCII && $0.isNumber) || $0 == "." }),
              raw.filter({ $0 == "." }).count <= 1,
              raw.filter({ $0.isNumber }).count <= 28,
              let value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")),
              !value.isNaN, value >= 0 else { return nil }
        return value
    }
}
