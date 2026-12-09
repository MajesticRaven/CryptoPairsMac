import Foundation
import Darwin

struct RequestBudget: Codable {
    var nextRequestAt = Date.distantPast
    var retryAt = Date.distantPast
    var backoffSeconds: TimeInterval = 15

    static func retryDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        if let seconds = TimeInterval(value), seconds.isFinite, seconds >= 0 {
            return Date().addingTimeInterval(seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return formatter.date(from: value)
    }
}

private struct YahooRequestBudget: Codable {
    static let minimumInterval: TimeInterval = 30 * 60
    var nextRequestAt = Date.distantPast
    var lastRequestAt: Date?
    var retryAt = Date.distantPast
    var backoffSeconds = minimumInterval

    var lastAttemptAt: Date {
        // Older versions saved only the end of a one-minute reservation.
        lastRequestAt ?? nextRequestAt.addingTimeInterval(-60)
    }

    var availableAt: Date {
        max(retryAt, nextRequestAt, lastAttemptAt.addingTimeInterval(Self.minimumInterval))
    }
}

enum WidgetPageSize: Int, Sendable {
    case medium = 4
    case large = 5

    func pageCount(for pairCount: Int) -> Int {
        max(1, (pairCount + rawValue - 1) / rawValue)
    }
}

struct WidgetPages: Codable, Sendable {
    var medium = 0
    var large = 0

    subscript(size: WidgetPageSize) -> Int {
        get { size == .medium ? medium : large }
        set {
            switch size {
            case .medium: medium = newValue
            case .large: large = newValue
            }
        }
    }

    func page(for size: WidgetPageSize, pairCount: Int) -> Int {
        min(max(0, self[size]), size.pageCount(for: pairCount) - 1)
    }
}

struct SharedSnapshot: Sendable {
    let settings: AppSettings
    let catalog: MarketCatalog?
    let cache: QuoteCache
    let history: HistoryCache
    let pages: WidgetPages
    let retryAt: Date
    let yahooLastRequestAt: Date?
    let yahooNextRequestAt: Date
}

struct SharedStore: Sendable {
    let directory: URL

    init(directory: URL? = nil) throws {
        if let directory {
            self.directory = directory
        } else {
            guard let groupID = AppIdentity.groupID, !groupID.isEmpty,
                  let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
                throw PriceError.storageUnavailable
            }
            self.directory = group.appendingPathComponent("CryptoPairs", isDirectory: true)
        }
        #if os(iOS)
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        let attributes: [FileAttributeKey: Any]? = nil
        #endif
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true, attributes: attributes)
    }

    func readSettings() throws -> AppSettings {
        try withLock { try readSettingsFile() }
    }

    static var preferredLanguage: AppLanguage {
        (try? SharedStore().readSettings().language) ?? .english
    }

    func saveLanguage(_ language: AppLanguage) throws {
        try withLock {
            var settings = try readSettingsFile()
            settings.language = language
            try write(settings, file: "settings.json")
        }
    }

    func readSnapshot(includeCatalog: Bool = true) throws -> SharedSnapshot {
        try withLock {
            let yahooBudget = try read(YahooRequestBudget.self, file: "yahoo-budget.json")
            return SharedSnapshot(
                settings: try readSettingsFile(),
                catalog: includeCatalog ? try read(MarketCatalog.self, file: "catalog.json") : nil,
                cache: try read(QuoteCache.self, file: "quotes.json") ?? QuoteCache(),
                history: try read(HistoryCache.self, file: "history.json") ?? HistoryCache(),
                pages: try readPages(),
                retryAt: try read(RequestBudget.self, file: "request-budget.json")?.retryAt ?? .distantPast,
                yahooLastRequestAt: yahooBudget?.lastAttemptAt,
                yahooNextRequestAt: yahooBudget?.availableAt ?? .distantPast
            )
        }
    }

    func saveSettings(_ settings: AppSettings) throws {
        try withLock {
            let previous = try read(AppSettings.self, file: "settings.json") ?? AppSettings()
            let unchangedIDs = Set(settings.pairs.filter { previous.pairs.contains($0) }.map { $0.id.uuidString })
            var cache = try read(QuoteCache.self, file: "quotes.json") ?? QuoteCache()
            cache.quotes = cache.quotes.filter { unchangedIDs.contains($0.key) }
            cache.errors = cache.errors.filter { unchangedIDs.contains($0.key) }
            if !settings.pairs.contains(where: { !$0.isYahooMarket }) { cache.message = nil }
            if Set(previous.pairs) != Set(settings.pairs),
               let catalog = try read(MarketCatalog.self, file: "catalog.json") {
                let marketIDs = Set(catalog.uniqueMarketIDs(for: settings.pairs))
                var history = try read(HistoryCache.self, file: "history.json") ?? HistoryCache()
                let retained = history.markets.filter { marketIDs.contains($0.key) }
                if retained.count != history.markets.count {
                    history.markets = retained
                    try write(history, file: "history.json")
                }
            }
            try write(cache, file: "quotes.json")
            try write(settings, file: "settings.json")
        }
    }

    func readCatalog() throws -> MarketCatalog? {
        try withLock { try read(MarketCatalog.self, file: "catalog.json") }
    }

    func saveCatalog(_ catalog: MarketCatalog) throws {
        try withLock { try write(catalog, file: "catalog.json") }
    }

    func readCache() throws -> QuoteCache {
        try withLock { try read(QuoteCache.self, file: "quotes.json") ?? QuoteCache() }
    }

    func readHistory() throws -> HistoryCache {
        try withLock { try read(HistoryCache.self, file: "history.json") ?? HistoryCache() }
    }

    func saveHistory(_ history: MarketHistory, for marketID: String) throws {
        try withLock {
            let settings = try read(AppSettings.self, file: "settings.json") ?? AppSettings()
            let catalog = try read(MarketCatalog.self, file: "catalog.json")
            guard catalog?.uniqueMarketIDs(for: settings.pairs).contains(marketID) == true else { return }
            var cache = try read(HistoryCache.self, file: "history.json") ?? HistoryCache()
            if let previous = cache.markets[marketID], previous.fetchedAt > history.fetchedAt { return }
            cache.markets[marketID] = history
            try write(cache, file: "history.json")
        }
    }

    func saveQuotes(_ quotes: [String: Quote], for expectedPairs: [TrackedPair], errors: [String: LocalizedMessage], message: LocalizedMessage?, attemptedAt: Date, updateMessage: Bool = true) throws {
        try withLock {
            var cache = try read(QuoteCache.self, file: "quotes.json") ?? QuoteCache()
            let settings = try read(AppSettings.self, file: "settings.json") ?? AppSettings()
            let validIDs = Set(settings.pairs.map { $0.id.uuidString })
            let pairIDs = Set(settings.pairs.filter { expectedPairs.contains($0) }.map { $0.id.uuidString })
            cache.quotes = cache.quotes.filter { validIDs.contains($0.key) }
            var quoteErrors = errors
            for (id, quote) in quotes where pairIDs.contains(id) {
                let previous = cache.quotes[id]
                if let previous, previous.receivedAt >= quote.receivedAt { continue }
                if let oldMarketAt = previous?.marketAt, let marketAt = quote.marketAt, marketAt < oldMarketAt {
                    quoteErrors[id] = LocalizedMessage("error.olderQuote")
                    continue
                }
                cache.quotes[id] = Quote(
                    value: quote.value,
                    receivedAt: quote.receivedAt,
                    isCalculated: quote.isCalculated,
                    previousValue: previous?.value,
                    marketAt: quote.marketAt
                )
            }
            cache.errors = cache.errors.filter { validIDs.contains($0.key) && !pairIDs.contains($0.key) }
            for (id, error) in quoteErrors where pairIDs.contains(id) { cache.errors[id] = error }
            if updateMessage { cache.message = message }
            cache.lastAttempt = max(cache.lastAttempt ?? .distantPast, attemptedAt)
            try write(cache, file: "quotes.json")
        }
    }

    func reserveYahooRequest() throws -> Bool {
        try withLock {
            var budget = try read(YahooRequestBudget.self, file: "yahoo-budget.json") ?? YahooRequestBudget()
            let now = Date()
            guard budget.availableAt <= now else { return false }
            budget.lastRequestAt = now
            budget.nextRequestAt = now.addingTimeInterval(YahooRequestBudget.minimumInterval)
            try write(budget, file: "yahoo-budget.json")
            return true
        }
    }

    func recordYahooFailure(retryAt requestedDate: Date? = nil) throws -> Date {
        try withLock {
            var budget = try read(YahooRequestBudget.self, file: "yahoo-budget.json") ?? YahooRequestBudget()
            let backoff = max(YahooRequestBudget.minimumInterval, budget.backoffSeconds)
            let retryAt = max(requestedDate ?? .distantPast, Date().addingTimeInterval(backoff))
            budget.retryAt = max(budget.retryAt, retryAt)
            budget.backoffSeconds = min(3600, backoff * 2)
            try write(budget, file: "yahoo-budget.json")
            return budget.retryAt
        }
    }

    func recordYahooSuccess() throws {
        try withLock {
            var budget = try read(YahooRequestBudget.self, file: "yahoo-budget.json") ?? YahooRequestBudget()
            budget.retryAt = .distantPast
            budget.backoffSeconds = YahooRequestBudget.minimumInterval
            try write(budget, file: "yahoo-budget.json")
        }
    }

    func movePage(delta: Int, size: WidgetPageSize) throws {
        try withLock {
            let pairCount = try readSettingsFile().pairs.count
            let count = size.pageCount(for: pairCount)
            var pages = try readPages()
            let page = pages.page(for: size, pairCount: pairCount)
            pages[size] = (page + delta.signum() + count) % count
            try write(pages, file: "widget-pages.json")
        }
    }

    private func readPages() throws -> WidgetPages {
        if let pages = try read(WidgetPages.self, file: "widget-pages.json") { return pages }
        let previousPage = try read(Int.self, file: "page.json") ?? 0
        return WidgetPages(medium: previousPage, large: previousPage)
    }

    func reserveRequest() async throws {
        while true {
            try Task.checkCancellation()
            let delay: TimeInterval = try withLock {
                var budget = try read(RequestBudget.self, file: "request-budget.json") ?? RequestBudget()
                let now = Date()
                if budget.retryAt > now { throw PriceError.rateLimited(budget.retryAt) }
                let wait = budget.nextRequestAt.timeIntervalSince(now)
                if wait > 0 { return wait }
                budget.nextRequestAt = now.addingTimeInterval(2)
                try write(budget, file: "request-budget.json")
                return 0
            }
            if delay == 0 { return }
            try await Task.sleep(for: .seconds(delay))
        }
    }

    func recordRateLimit(retryAt requestedDate: Date?) throws -> Date {
        try withLock {
            var budget = try read(RequestBudget.self, file: "request-budget.json") ?? RequestBudget()
            let retryAt = max(requestedDate ?? Date.distantPast, Date().addingTimeInterval(budget.backoffSeconds))
            budget.retryAt = max(budget.retryAt, retryAt)
            budget.backoffSeconds = min(120, budget.backoffSeconds * 2)
            try write(budget, file: "request-budget.json")
            return budget.retryAt
        }
    }

    func recordRequestSuccess() throws {
        try withLock {
            var budget = try read(RequestBudget.self, file: "request-budget.json") ?? RequestBudget()
            guard budget.retryAt != .distantPast || budget.backoffSeconds != 15 else { return }
            budget.retryAt = .distantPast
            budget.backoffSeconds = 15
            try write(budget, file: "request-budget.json")
        }
    }

    func beginRefresh() throws -> Int32? {
        let descriptor = try openLock(file: "refresh.lock")
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return descriptor }
        let code = errno
        close(descriptor)
        if code == EWOULDBLOCK { return nil }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    func endRefresh(_ descriptor: Int32) {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    private func readSettingsFile() throws -> AppSettings {
        var settings = try read(AppSettings.self, file: "settings.json") ?? AppSettings()
        guard settings.yahooETFAdded != true else { return settings }
        if !settings.pairs.contains(where: \.isYahooMarket) {
            settings.pairs.insert(.vanguard, at: min(3, settings.pairs.count))
        }
        settings.yahooETFAdded = true
        try write(settings, file: "settings.json")
        return settings
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        let descriptor = try openLock(file: "storage.lock")
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    private func openLock(file: String) throws -> Int32 {
        let descriptor = open(directory.appendingPathComponent(file).path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return descriptor
    }

    private func read<T: Decodable>(_ type: T.Type, file: String) throws -> T? {
        let data: Data
        do {
            data = try Data(contentsOf: directory.appendingPathComponent(file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(type, from: data)
    }

    private func write<T: Encodable>(_ value: T, file: String) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(value)
        #if os(iOS)
        try data.write(to: directory.appendingPathComponent(file), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: directory.appendingPathComponent(file), options: .atomic)
        #endif
    }
}
