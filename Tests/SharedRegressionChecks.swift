import Foundation

@main
struct SharedRegressionChecks {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        checkProviderSchedule(now: now)
        try checkWidgetPages()
        checkChartCoverage(now: now)
        try checkLanguagePersistence()
        try checkRoutes(now: now)
        try checkSharedCaches(now: now)
        try checkHistoryPages(now: now)
        try checkCacheRecovery()
        try checkConcurrentWrites()
        for path in CommandLine.arguments.dropFirst() {
            try checkTranslations(bundleURL: URL(fileURLWithPath: path), now: now)
        }
        print("Shared regression checks passed")
    }

    private static func checkProviderSchedule(now: Date) {
        let etf = TrackedPair.vanguard
        let crypto = AppSettings.defaultPairs[0]
        let yahooDue = now.addingTimeInterval(1800)
        let mixed = AppSettings(pairs: [crypto, etf], refreshInterval: 3600)
        let schedule = mixed.refreshSchedule(interval: 3600, lastKrakenRefresh: now, krakenRetryAt: .distantPast,
                                             lastYahooRequest: now, yahooNextRequestAt: yahooDue)
        precondition(schedule.nextDate == yahooDue && schedule.dueSources(at: yahooDue) == .yahoo)
        precondition(schedule.kraken == now.addingTimeInterval(3600))

        let etfOnly = AppSettings(pairs: [etf], refreshInterval: 3600)
        let etfSchedule = etfOnly.refreshSchedule(interval: 3600, lastKrakenRefresh: nil, krakenRetryAt: .distantPast,
                                                 lastYahooRequest: now, yahooNextRequestAt: yahooDue)
        precondition(etfSchedule.nextDate == now.addingTimeInterval(3600))

        let manual = mixed.refreshSchedule(interval: 0, lastKrakenRefresh: nil, krakenRetryAt: .distantPast,
                                          lastYahooRequest: nil, yahooNextRequestAt: .distantPast)
        precondition(manual.nextDate == nil && manual.dueSources(at: now).isEmpty)
    }

    private static func checkWidgetPages() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cryptopairs-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        let pairs = (0..<9).map { TrackedPair(base: "COIN\($0)", quote: "USD") }
        try store.saveSettings(AppSettings(pairs: pairs))
        try Data("1".utf8).write(to: directory.appendingPathComponent("page.json"))

        let original = try store.readSnapshot().pages
        precondition(original[.medium] == 1 && original[.large] == 1)
        try store.movePage(delta: 1, size: .medium)
        try store.movePage(delta: -1, size: .large)
        let pages = try store.readSnapshot().pages
        precondition(pages[.medium] == 2 && pages[.large] == 0)
    }

    private static func checkChartCoverage(now: Date) {
        let points = (0...288).map { step in
            HistoryPoint(date: now.addingTimeInterval(Double(step - 288) * 300), value: Decimal(100 + step))
        }
        let full = PriceHistory(points: points, quote: nil, now: now)
        precondition(full.changePercent == 288)
        let sparse = PriceHistory(points: [points[0], points[276], points[288]], quote: nil, now: now)
        precondition(!sparse.isComplete && sparse.changePercent == nil)

        var missing = points
        missing.remove(at: 123)
        let gap = PriceHistory(points: missing, quote: nil, now: now)
        precondition(!gap.isComplete && gap.changePercent == nil)
        let shifted = PriceHistory(points: points.reversed(), quote: nil, now: now.addingTimeInterval(150))
        precondition(shifted.isComplete && shifted.minimum == 100.5 && shifted.maximum == 388)
        let beforeClose = MarketHistory(points: points, fetchedAt: now.addingTimeInterval(290))
        precondition(!beforeClose.needsRefresh(at: now.addingTimeInterval(299)))
        precondition(beforeClose.needsRefresh(at: now.addingTimeInterval(300)))
        precondition(!PriceHistory(points: points, quote: nil, now: now.addingTimeInterval(301)).isComplete)
        let expiration = full.cacheExpirationDates
        precondition(expiration.count == 2)
        let staleChange = PriceHistory(points: points, quote: nil, now: expiration[0])
        let staleChart = PriceHistory(points: points, quote: nil, now: expiration[1])
        precondition(staleChange.changePercent == nil && staleChart.points.count < 2)
    }

    private static func checkLanguagePersistence() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cryptopairs-language-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        let legacySettings = Data(#"{"pairs":[],"refreshInterval":60,"yahooETFAdded":true}"#.utf8)
        try legacySettings.write(to: directory.appendingPathComponent("settings.json"))
        let defaults = try store.readSnapshot()
        precondition(defaults.settings.language == .english)

        try store.saveLanguage(.russian)
        let reopened = try SharedStore(directory: directory).readSnapshot()
        precondition(reopened.settings.language == .russian)
        precondition(reopened.settings.refreshInterval == 60 && reopened.settings.pairs.isEmpty)

        var updated = reopened.settings
        updated.refreshInterval = 30
        try store.saveSettings(updated)
        let updatedSnapshot = try store.readSnapshot()
        precondition(updatedSnapshot.settings.language == .russian)

        try store.saveLanguage(.english)
        let switchedBack = try SharedStore(directory: directory).readSnapshot()
        precondition(switchedBack.settings.language == .english)
    }

    private static func checkRoutes(now: Date) throws {
        let pairs = AppSettings.defaultPairs
        let eth = Market(id: "eth", base: "ETH", quote: "USD", requestName: "ETHUSD")
        let near = Market(id: "near", base: "USD", quote: "NEAR", requestName: "USDNEAR")
        let direct = Market(id: "direct", base: "NEAR", quote: "ETH", requestName: "NEARETH")
        let catalog = MarketCatalog(fetchedAt: now, markets: [eth, near])
        let data = try JSONEncoder().encode(catalog)
        let reopened = try JSONDecoder().decode(MarketCatalog.self, from: data)
        precondition(reopened.uniqueMarketIDs(for: pairs) == ["eth", "near"])
        precondition(reopened.route(for: .vanguard) == nil)
        precondition(reopened.route(for: TrackedPair(base: "USD", quote: "USD")) == nil)
        let rates: [String: Decimal] = ["eth": 2000, "near": 0.25, "direct": 0.003]
        precondition(reopened.route(for: pairs[0])?.value(prices: rates) == 2000)
        precondition(reopened.route(for: pairs[1])?.value(prices: rates) == 4)
        let cross = reopened.route(for: pairs[2])!
        precondition(cross.isCalculated && cross.value(prices: rates) == 0.002)
        precondition(cross.value(prices: ["eth": 2000, "near": 0]) == nil)
        let preferred = MarketCatalog(fetchedAt: now, markets: [eth, near, direct])
        precondition(preferred.route(for: pairs[2])?.value(prices: rates) == 0.003)
        let earlier = now.addingTimeInterval(-300)
        let markets = [
            "near": MarketHistory(points: [HistoryPoint(date: earlier, value: 1), HistoryPoint(date: now, value: 0.25)], fetchedAt: now),
            "eth": MarketHistory(points: [HistoryPoint(date: now, value: 2000)], fetchedAt: now)
        ]
        precondition(cross.history(from: markets) == [HistoryPoint(date: now, value: 0.002)])
        precondition(reopened.route(for: pairs[1])?.history(from: markets).map(\.value) == [1, 4])
        precondition(reopened.route(for: pairs[0])?.history(from: markets) == markets["eth"]?.points)
    }

    private static func checkSharedCaches(now: Date) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cryptopairs-shared-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try SharedStore(directory: directory)
        let widget = try SharedStore(directory: directory)
        let pair = AppSettings.defaultPairs[0]
        try app.saveSettings(AppSettings(pairs: [pair, .vanguard]))
        let market = Market(id: "ETH/USD", base: "ETH", quote: "USD", requestName: "ETHUSD")
        try app.saveCatalog(MarketCatalog(fetchedAt: now, markets: [market]))
        let initial = MarketHistory(points: [HistoryPoint(date: now, value: 20)], fetchedAt: now)
        try app.saveHistory(initial, for: market.id)
        let updated = MarketHistory(points: [HistoryPoint(date: now, value: 21)], fetchedAt: now.addingTimeInterval(1))
        try widget.saveHistory(updated, for: market.id)
        try widget.saveCatalog(MarketCatalog(fetchedAt: now.addingTimeInterval(1), markets: [market]))
        try app.saveHistory(initial, for: market.id)
        let snapshot = try app.readSnapshot()
        precondition(snapshot.history.markets[market.id]?.points == updated.points)
        precondition(snapshot.catalog?.fetchedAt == now.addingTimeInterval(1))

        let id = TrackedPair.vanguard.id.uuidString
        let quote = Quote(value: 10, receivedAt: now, isCalculated: false, marketAt: now)
        let older = Quote(value: 9, receivedAt: now.addingTimeInterval(1), isCalculated: false, marketAt: now.addingTimeInterval(-1))
        try app.saveQuotes([id: quote], for: [.vanguard], errors: [:], message: nil, attemptedAt: now)
        try widget.saveQuotes([id: older], for: [.vanguard], errors: [:], message: nil, attemptedAt: now)
        let kept = try app.readCache()
        precondition(kept.quotes[id] == quote && kept.errors[id]?.key == "error.olderQuote")

        let edited = TrackedPair(id: pair.id, base: "BTC", quote: "USD")
        try app.saveSettings(AppSettings(pairs: [edited, .vanguard]))
        try widget.saveHistory(updated, for: market.id)
        try widget.saveQuotes([pair.id.uuidString: quote], for: [pair], errors: [:],
                              message: LocalizedMessage("error.partialUpdate"), attemptedAt: now)
        let final = try app.readSnapshot()
        precondition(final.history.markets.isEmpty && final.cache.quotes[pair.id.uuidString] == nil)
        precondition(final.cache.message == nil && final.cache.quotes[id] == quote)
    }

    private static func checkHistoryPages(now: Date) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cryptopairs-pages-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try SharedStore(directory: directory)
        let widget = try SharedStore(directory: directory)
        let markets = (0..<7).map { Market(id: "ASSET\($0)/USD", base: "ASSET\($0)", quote: "USD", requestName: "A\($0)") }
        let pairs = markets.map { TrackedPair(base: $0.base, quote: $0.quote) }
        let cross = TrackedPair(base: pairs[0].base, quote: pairs[1].base)
        try app.saveSettings(AppSettings(pairs: pairs + [cross]))
        try app.saveCatalog(MarketCatalog(fetchedAt: now, markets: markets))
        for (i, market) in markets.enumerated() {
            let point = HistoryPoint(date: now, value: Decimal(i + 1) / 100)
            try app.saveHistory(MarketHistory(points: [point], fetchedAt: now), for: market.id)
        }
        try widget.movePage(delta: 1, size: .medium)
        let medium = try widget.readSnapshot(widgetSize: .medium)
        let large = try widget.readSnapshot(widgetSize: .large)
        precondition(Set(medium.history.markets.keys) == Set([0, 1, 4, 5, 6].map { markets[$0].id }))
        precondition(Set(large.history.markets.keys) == Set(markets.prefix(5).map(\.id)))
        let widgetPoints = medium.catalog?.route(for: cross)?.history(from: medium.history.markets)
        precondition(widgetPoints?.first?.value == 0.5)

        let warning = LocalizedMessage("error.krakenProvider", .text("unexpected \"quote\" / ₽"))
        let changed = MarketHistory(points: [], fetchedAt: now, retryAt: now.addingTimeInterval(30), error: warning)
        try widget.saveHistory(changed, for: markets[2].id)
        try app.saveSettings(AppSettings(pairs: Array(pairs.dropLast())))
        let reopened = try SharedStore(directory: directory).readHistory()
        precondition(reopened.markets.count == 6 && reopened.markets[markets[6].id] == nil)
        precondition(reopened.markets[markets[2].id]?.error?.key == warning.key)
        precondition(reopened.markets[markets[3].id]?.points.first?.value == 0.04)
        let data = try Data(contentsOf: directory.appendingPathComponent("history.json"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let legacy = try decoder.decode(HistoryCache.self, from: data)
        precondition(legacy.markets.count == 6 && legacy.markets[markets[2].id]?.retryAt == changed.retryAt)
    }

    private static func checkCacheRecovery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cryptopairs-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        let settings = AppSettings(pairs: [.vanguard], refreshInterval: 60)
        try store.saveSettings(settings)
        let invalid = Data("{".utf8)
        for file in ["catalog", "history", "quotes", "widget-pages", "page"] {
            try invalid.write(to: directory.appendingPathComponent(file + ".json"), options: .atomic)
        }
        let recovered = try store.readSnapshot()
        precondition(recovered.settings == settings && recovered.catalog == nil && recovered.history.markets.isEmpty)
        precondition(recovered.cache.quotes.isEmpty && recovered.pages.medium == 0)
        for file in ["request-budget", "yahoo-budget", "settings"] {
            let url = directory.appendingPathComponent(file + ".json")
            try invalid.write(to: url, options: .atomic)
            precondition((try? store.readSnapshot()) == nil)
            let unchanged = try Data(contentsOf: url)
            precondition(unchanged == invalid)
            try FileManager.default.removeItem(at: url)
        }
        let duplicates = AppSettings(pairs: [.vanguard, .vanguard])
        precondition((try? store.saveSettings(duplicates)) == nil)
    }

    private static func checkConcurrentWrites() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cryptopairs-concurrent-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try SharedStore(directory: directory)
        let widget = try SharedStore(directory: directory)
        let pairs = (0..<32).map { TrackedPair(base: "COIN\($0)", quote: "USD") }
        try app.saveSettings(AppSettings(pairs: pairs))
        DispatchQueue.concurrentPerform(iterations: 128) { i in
            let store = i.isMultiple(of: 3) ? widget : app
            let pair = pairs[i % pairs.count]
            let date = Date(timeIntervalSince1970: Double(1_800_000_000 + i))
            let quote = Quote(value: Decimal(i + 1), receivedAt: date, isCalculated: false)
            do {
                try store.saveQuotes([pair.id.uuidString: quote], for: [pair], errors: [:], message: nil, attemptedAt: date)
            } catch { preconditionFailure("Concurrent write failed: \(error)") }
        }
        let cache = try app.readCache()
        precondition(cache.quotes.count == pairs.count)
        for (index, pair) in pairs.enumerated() {
            precondition(cache.quotes[pair.id.uuidString]?.value == Decimal(97 + index))
        }
    }

    private static func checkTranslations(bundleURL: URL, now: Date) throws {
        guard let bundle = Bundle(url: bundleURL) else { preconditionFailure("Missing application or widget bundle") }
        let english = Translations(.english, bundle: bundle)
        let russian = Translations(.russian, bundle: bundle)
        precondition(english.text("settings.language") == "Language")
        precondition(russian.text("settings.language") == "Язык")
        precondition(english.text("widget.previous") == "Previous pairs")
        precondition(russian.text("widget.previous") == "Предыдущие пары")
        precondition(PriceFormat.value(12.5, locale: english.locale) == "12.5")
        precondition(PriceFormat.value(12.5, locale: russian.locale) == "12,5")

        let nested = LocalizedMessage("error.catalogCachedCause", .message(PriceError.rateLimited(now).message))
        let encoded = try JSONEncoder().encode(nested)
        let decoded = try JSONDecoder().decode(LocalizedMessage.self, from: encoded)
        precondition(decoded.text(in: english).contains("Kraken has limited requests."))
        precondition(decoded.text(in: russian).contains("Kraken ограничил запросы."))
        precondition(decoded.text(in: russian).contains(now.formatted(russian.language.dateStyle)))

        let legacy = Data(#"{"quotes":{},"errors":{"pair":"Старая ошибка"},"message":"Старое предупреждение"}"#.utf8)
        let cache = try JSONDecoder().decode(QuoteCache.self, from: legacy)
        precondition(cache.errors["pair"]?.text(in: english) == english.text("error.previousUpdate"))
        precondition(cache.message?.text(in: russian) == russian.text("error.previousUpdate"))
    }
}
