import Foundation

@main
struct SharedRegressionChecks {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        checkProviderSchedule(now: now)
        try checkWidgetPages()
        checkChartCoverage(now: now)
        try checkLanguagePersistence()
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
