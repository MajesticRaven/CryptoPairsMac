import Foundation

enum PriceRefreshRequest: Sendable {
    case quotes(RefreshSources, historyPair: TrackedPair? = nil)
    case history(TrackedPair)
    case catalog

    var includesKrakenQuotes: Bool {
        guard case .quotes(let sources, _) = self else { return false }
        return sources.contains(.kraken)
    }
}

struct PriceRefresh {
    let store: SharedStore

    func refresh(_ request: PriceRefreshRequest = .quotes(.all)) async throws {
        try Task.checkCancellation()
        var lease = try store.beginRefresh()
        while lease == nil {
            try await Task.sleep(for: .milliseconds(250))
            try Task.checkCancellation()
            lease = try store.beginRefresh()
        }
        guard let descriptor = lease else { return }
        defer { store.endRefresh(descriptor) }
        let settings = try store.readSettings()
        let krakenPairs = settings.pairs.filter { !$0.isYahooMarket }
        let attemptedAt = Date()
        switch request {
        case .catalog:
            try await refreshCatalogIfNeeded()
        case .history(let pair):
            guard let catalog = try store.readCatalog() else { return }
            try await loadHistory(catalog: catalog, pairs: krakenPairs, historyPair: pair, api: KrakenAPI(store: store))
        case .quotes(let sources, let historyPair):
            let yahooPairs = sources.contains(.yahoo) ? settings.pairs.filter(\.isYahooMarket) : []
            async let yahoo: Void = refreshYahoo(pairs: yahooPairs, attemptedAt: attemptedAt)
            if sources.contains(.kraken), !krakenPairs.isEmpty {
                try await refreshKraken(pairs: krakenPairs, historyPair: historyPair, attemptedAt: attemptedAt)
            }
            try await yahoo
        }
    }

    private func refreshCatalogIfNeeded() async throws {
        let catalog = try store.readCatalog()
        let now = Date()
        guard catalog.map({ $0.isExpired(at: now) }) ?? true,
              (catalog?.retryAt ?? .distantPast) <= now else { return }
        do {
            let freshCatalog = try await KrakenAPI(store: store).fetchCatalog()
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

    private func refreshKraken(pairs: [TrackedPair], historyPair: TrackedPair?, attemptedAt: Date) async throws {
        var catalog = try store.readCatalog()
        let api = KrakenAPI(store: store)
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
        if loaded.failure == nil, !quotes.isEmpty {
            try await loadHistory(catalog: catalog, pairs: pairs, historyPair: historyPair, api: api)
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
            let quote = try await YahooAPI.shared.fetchPrice()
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

    private func loadHistory(catalog: MarketCatalog, pairs: [TrackedPair], historyPair: TrackedPair?, api: KrakenAPI) async throws {
        let cache = try store.readHistory()
        let now = Date()
        let marketIDs: Set<String>
        let requestCount: Int
        if let historyPair {
            guard pairs.contains(historyPair), let route = catalog.route(for: historyPair) else { return }
            marketIDs = Set(route.marketIDs)
            requestCount = 2
        } else {
            marketIDs = Set(catalog.uniqueMarketIDs(for: pairs))
            requestCount = 1
        }
        let markets = catalog.markets.filter { market in
            guard marketIDs.contains(market.id) else { return false }
            guard let history = cache.markets[market.id] else { return true }
            return now.timeIntervalSince(history.fetchedAt) >= 300 && (history.retryAt ?? .distantPast) <= now
        }.sorted { left, right in
            let leftDate = max(cache.markets[left.id]?.fetchedAt ?? .distantPast, cache.markets[left.id]?.retryAt ?? .distantPast)
            let rightDate = max(cache.markets[right.id]?.fetchedAt ?? .distantPast, cache.markets[right.id]?.retryAt ?? .distantPast)
            return leftDate == rightDate ? left.id < right.id : leftDate < rightDate
        }
        for market in markets.prefix(requestCount) {
            try Task.checkCancellation()
            do {
                let history = try await api.fetchHistory(market: market)
                try Task.checkCancellation()
                try store.saveHistory(history, for: market.id)
            } catch let error as PriceError {
                try Task.checkCancellation()
                var saved = cache.markets[market.id] ?? MarketHistory(points: [], fetchedAt: .distantPast)
                saved.error = error.message
                if case .rateLimited(let retryAt) = error {
                    saved.retryAt = max(retryAt, now.addingTimeInterval(120))
                    try store.saveHistory(saved, for: market.id)
                    return
                }
                saved.retryAt = now.addingTimeInterval(120)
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
