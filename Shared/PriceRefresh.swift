import Foundation

enum PriceRefreshRequest: Sendable {
    case quotes(RefreshSources, historyPair: TrackedPair? = nil, includeHistory: Bool = true)
    case history(TrackedPair)
    case catalog

    static let widget = Self.quotes(.all, includeHistory: false)

    var includesKrakenQuotes: Bool {
        guard case .quotes(let sources, _, _) = self else { return false }
        return sources.contains(.kraken)
    }
}

struct PriceRefresh {
    // All endpoints return time-sensitive prices. Persist only the validated
    // values in SharedStore, without a second HTTP cache or a cookie store.
    static let priceSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    let store: SharedStore
    var session: URLSession = priceSession
    var onQuotesSaved: (@Sendable (QuoteCache) async -> Void)?

    private var kraken: KrakenAPI { KrakenAPI(store: store, session: session) }

    func refresh(_ request: PriceRefreshRequest = .quotes(.all)) async throws {
        try Task.checkCancellation()
        let descriptor = try await acquireRefreshLock()
        defer { store.endRefresh(descriptor) }
        let settings = try store.readSettings()
        let krakenPairs = settings.pairs.filter { !$0.isYahooMarket }
        let attemptedAt = Date()
        switch request {
        case .catalog:
            try await refreshCatalogIfNeeded()
        case .history(let pair):
            guard let catalog = try store.readCatalog() else { return }
            try await loadHistory(catalog: catalog, pairs: krakenPairs, historyPair: pair, onlySelected: true)
        case .quotes(let sources, let historyPair, let includeHistory):
            let yahooPairs = sources.contains(.yahoo) ? settings.pairs.filter(\.isYahooMarket) : []
            async let yahoo: Void = refreshYahoo(pairs: yahooPairs, attemptedAt: attemptedAt)
            if sources.contains(.kraken), !krakenPairs.isEmpty {
                try await refreshKraken(pairs: krakenPairs, historyPair: historyPair,
                                        includeHistory: includeHistory, attemptedAt: attemptedAt)
            }
            try await yahoo
        }
    }

    private func acquireRefreshLock() async throws -> Int32 {
        var delay = 100
        while true {
            try Task.checkCancellation()
            if let descriptor = try store.beginRefresh() { return descriptor }
            try await Task.sleep(for: .milliseconds(delay))
            delay = min(delay * 2, 1000)
        }
    }

    private func refreshCatalogIfNeeded() async throws {
        let catalog = try store.readCatalog()
        let now = Date()
        guard catalog.map({ $0.isExpired(at: now) }) ?? true,
              (catalog?.retryAt ?? .distantPast) <= now else { return }
        do {
            let freshCatalog = try await kraken.fetchCatalog()
            try Task.checkCancellation()
            try store.saveCatalog(freshCatalog)
        } catch let error as PriceError {
            if let catalog {
                switch error {
                case .rateLimited: break
                default: _ = try postponeCatalogRefresh(catalog)
                }
            }
            throw error
        }
    }

    private func refreshKraken(pairs: [TrackedPair], historyPair: TrackedPair?, includeHistory: Bool, attemptedAt: Date) async throws {
        var catalog = try store.readCatalog()
        let api = kraken
        var catalogWarning: LocalizedMessage?
        let catalogExpired = catalog.map { $0.isExpired(at: attemptedAt) } ?? true
        let catalogRetryAt = catalog?.retryAt ?? .distantPast
        if catalogExpired && catalogRetryAt > attemptedAt {
            catalogWarning = LocalizedMessage("error.catalogCachedRetry", .date(catalogRetryAt))
        }
        if catalogExpired && catalogRetryAt <= attemptedAt {
            do {
                let freshCatalog = try await api.fetchCatalog()
                try Task.checkCancellation()
                try store.saveCatalog(freshCatalog)
                catalog = freshCatalog
            } catch let error as PriceError {
                guard let savedCatalog = catalog else {
                    try Task.checkCancellation()
                    try saveKrakenFailure(error, pairs: pairs, attemptedAt: attemptedAt)
                    return
                }
                if case .rateLimited = error {
                    try Task.checkCancellation()
                    try saveKrakenFailure(error, pairs: pairs, attemptedAt: attemptedAt)
                    return
                }
                catalog = try postponeCatalogRefresh(savedCatalog)
                catalogWarning = LocalizedMessage("error.catalogCachedCause", .message(error.message))
            }
        }
        guard var catalog else {
            try Task.checkCancellation()
            try saveKrakenFailure(PriceError.catalogUnavailable, pairs: pairs, attemptedAt: attemptedAt)
            return
        }
        var loaded = try await loadPrices(catalog: catalog, pairs: pairs, api: api)
        var failureMessage = loaded.failure?.message
        if case .unknownMarket? = loaded.failure {
            if let retryAt = catalog.retryAt, retryAt > Date() {
                failureMessage = LocalizedMessage("error.catalogRetry", .date(retryAt))
            } else {
                do {
                    let freshCatalog = try await api.fetchCatalog()
                    try Task.checkCancellation()
                    try store.saveCatalog(freshCatalog)
                    catalog = freshCatalog
                    catalogWarning = nil
                    loaded = try await loadPrices(catalog: catalog, pairs: pairs, api: api)
                    failureMessage = loaded.failure?.message
                    if case .unknownMarket? = loaded.failure {
                        catalog = try postponeCatalogRefresh(catalog)
                    }
                } catch let error as PriceError {
                    failureMessage = error.message
                    switch error {
                    case .rateLimited:
                        break
                    default:
                        catalog = try postponeCatalogRefresh(catalog)
                    }
                }
            }
        }
        try Task.checkCancellation()
        var quotes: [String: Quote] = [:]
        var errors: [String: LocalizedMessage] = [:]
        for pair in pairs {
            let id = pair.id.uuidString
            guard let route = catalog.route(for: pair) else {
                errors[id] = LocalizedMessage("error.pairUnavailable")
                continue
            }
            guard let value = route.value(prices: loaded.prices),
                  let receivedAt = route.marketIDs.compactMap({ loaded.receivedDates[$0] }).min() else {
                errors[id] = failureMessage ?? LocalizedMessage("error.krakenMissingQuote")
                continue
            }
            quotes[id] = Quote(value: value, receivedAt: receivedAt, isCalculated: route.isCalculated)
        }
        let message = failureMessage ?? catalogWarning ?? (errors.isEmpty ? nil : LocalizedMessage("error.partialUpdate"))
        try Task.checkCancellation()
        try store.saveQuotes(quotes, for: pairs, errors: errors, message: message, attemptedAt: attemptedAt)
        if includeHistory, loaded.failure == nil, !quotes.isEmpty {
            try await loadHistory(catalog: catalog, pairs: pairs, historyPair: historyPair, onlySelected: false)
        }
    }

    private func saveKrakenFailure(_ error: PriceError, pairs: [TrackedPair], attemptedAt: Date) throws {
        let message = error.message
        let errors = Dictionary(uniqueKeysWithValues: pairs.map { ($0.id.uuidString, message) })
        try store.saveQuotes([:], for: pairs, errors: errors, message: message, attemptedAt: attemptedAt)
    }

    private func refreshYahoo(pairs: [TrackedPair], attemptedAt: Date) async throws {
        try Task.checkCancellation()
        guard !pairs.isEmpty, try store.reserveYahooRequest() else { return }
        // Once a slot is reserved, finish the request and persist its result even if the window closes.
        let attempt = Task { try await finishYahooRequest(pairs: pairs, attemptedAt: attemptedAt) }
        try await attempt.value
    }

    private func finishYahooRequest(pairs: [TrackedPair], attemptedAt: Date) async throws {
        var quotes: [String: Quote] = [:]
        var errors: [String: LocalizedMessage] = [:]
        do {
            let quote = try await YahooAPI(session: session).fetchPrice()
            try Task.checkCancellation()
            for pair in pairs where pair.base == "VWCE" && pair.quote == "EUR" {
                quotes[pair.id.uuidString] = quote
            }
            try store.recordYahooSuccess()
        } catch let error as PriceError {
            try Task.checkCancellation()
            let requestedDate: Date?
            if case .yahooRateLimited(let retryAt) = error {
                requestedDate = retryAt
            } else {
                requestedDate = nil
            }
            _ = try store.recordYahooFailure(retryAt: requestedDate)
            for pair in pairs {
                errors[pair.id.uuidString] = error.message
            }
        }
        try Task.checkCancellation()
        try store.saveQuotes(quotes, for: pairs, errors: errors, message: nil, attemptedAt: attemptedAt, updateMessage: false)
    }

    private func loadHistory(catalog: MarketCatalog, pairs: [TrackedPair], historyPair: TrackedPair?,
                             onlySelected: Bool) async throws {
        let cache = try store.readHistory()
        let now = Date()
        let preferred = historyPair.flatMap { pairs.contains($0) ? catalog.route(for: $0)?.marketIDs : nil } ?? []
        let ids = onlySelected ? preferred : catalog.uniqueMarketIDs(for: pairs)
        let due = Set(ids.filter { cache.markets[$0]?.needsRefresh(at: now) ?? true })
        guard !due.isEmpty else { return }

        let priority = preferred.filter { due.contains($0) }
        let targets: Set<String>
        if !priority.isEmpty {
            targets = Set(priority)
        } else if let oldest = due.min(by: { cache.refreshOrder($0, $1) }) {
            targets = [oldest]
        } else {
            return
        }
        // Display prices before the rate limiter and OHLC requests can delay the UI.
        if !onlySelected, let onQuotesSaved {
            try Task.checkCancellation()
            try await onQuotesSaved(store.readCache())
        }
        for market in catalog.markets where targets.contains(market.id) {
            try Task.checkCancellation()
            do {
                let history = try await kraken.fetchHistory(market: market)
                try Task.checkCancellation()
                try store.saveHistory(history, for: market.id)
            } catch let error as PriceError {
                try Task.checkCancellation()
                var saved = cache.markets[market.id] ?? MarketHistory(points: [], fetchedAt: .distantPast)
                saved.error = error.message
                if case .rateLimited(let retryAt) = error {
                    saved.retryAt = max(retryAt, Date().addingTimeInterval(120))
                    try store.saveHistory(saved, for: market.id)
                    return
                }
                saved.retryAt = Date().addingTimeInterval(120)
                try store.saveHistory(saved, for: market.id)
            }
        }
    }

    private func postponeCatalogRefresh(_ catalog: MarketCatalog) throws -> MarketCatalog {
        let savedCatalog = MarketCatalog(fetchedAt: catalog.fetchedAt, markets: catalog.markets, retryAt: Date().addingTimeInterval(120))
        try Task.checkCancellation()
        try store.saveCatalog(savedCatalog)
        return savedCatalog
    }

    private func loadPrices(catalog: MarketCatalog, pairs: [TrackedPair], api: KrakenAPI) async throws -> (
        prices: [String: Decimal], receivedDates: [String: Date], failure: PriceError?
    ) {
        let marketIDs = Set(catalog.uniqueMarketIDs(for: pairs))
        let markets = catalog.markets.filter { marketIDs.contains($0.id) }
        var prices: [String: Decimal] = [:]
        var receivedDates: [String: Date] = [:]
        var failure: PriceError?
        batches: for start in stride(from: 0, to: markets.count, by: 50) {
            try Task.checkCancellation()
            let batch = Array(markets[start..<min(start + 50, markets.count)])
            do {
                let values = try await api.fetchPrices(markets: batch)
                let receivedAt = Date()
                for (id, value) in values {
                    prices[id] = value
                    receivedDates[id] = receivedAt
                }
            } catch let error as PriceError {
                failure = error
                switch error {
                case .rateLimited, .unknownMarket:
                    break batches
                default:
                    continue
                }
            }
        }
        try Task.checkCancellation()
        return (prices, receivedDates, failure)
    }
}
