import Foundation
import Darwin
import os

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

    func visiblePairs(_ pairs: [TrackedPair], size: WidgetPageSize) -> ArraySlice<TrackedPair> {
        let start = page(for: size, pairCount: pairs.count) * size.rawValue
        return pairs.dropFirst(start).prefix(size.rawValue)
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

// Keep only the latest decoded version. Compare the bytes under storage.lock
// so a replacement by the other process is visible even on the same clock tick.
private struct DecodedFile<Value: Decodable & Sendable>: Sendable {
    let name: String
    private let cache = OSAllocatedUnfairLock<(data: Data, value: Value)?>(initialState: nil)

    init(_ name: String) { self.name = name }

    func lookup(_ data: Data) -> Value? {
        let entry = cache.withLock { $0 }
        return entry?.data == data ? entry?.value : nil
    }

    func store(_ value: Value, data: Data) {
        cache.withLock { $0 = (data, value) }
    }
}

// Keep the existing {"markets": {...}} file readable by both targets.
// After a write, each slice shares the backing data of that one version.
// On an external replacement the decoded document starts with no slices.
private struct HistoryDocument: Decodable, Sendable {
    private(set) var history: HistoryCache
    private var entries: [String: Data] = [:]

    init() { history = HistoryCache() }
    init(from decoder: Decoder) throws { history = try HistoryCache(from: decoder) }

    mutating func update(_ value: MarketHistory, for id: String) {
        history.markets[id] = value
        entries[id] = nil
    }

    mutating func retain(_ ids: Set<String>) {
        history.markets = history.markets.filter { ids.contains($0.key) }
    }

    mutating func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        var output = Data(#"{"markets":{"#.utf8)
        var ranges: [String: Range<Int>] = [:]
        for (id, value) in history.markets {
            if !ranges.isEmpty { output.append(UInt8(ascii: ",")) }
            let start = output.count
            if let entry = entries[id] {
                output.append(entry)
            } else {
                // JSONEncoder escapes the key and encodes Decimal and Date.
                // Strip just the outer braces of this one-property object.
                let object = try encoder.encode([id: value])
                output.append(object.dropFirst().dropLast())
            }
            ranges[id] = start..<output.count
        }
        output.append(contentsOf: "}}".utf8)
        entries = ranges.mapValues { output[$0] }
        return output
    }
}

// Decode only the markets used by the current widget page. Never put this
// partial view into the app's read/write cache.
private struct WidgetHistory: Decodable {
    static let marketIDs = CodingUserInfoKey(rawValue: "widgetMarkets")!
    private enum Keys: CodingKey { case markets }
    private struct MarketKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    var history = HistoryCache()

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: Keys.self)
        let markets = try root.nestedContainer(keyedBy: MarketKey.self, forKey: .markets)
        for id in decoder.userInfo[Self.marketIDs] as? [String] ?? [] {
            history.markets[id] = try? markets.decode(MarketHistory.self, forKey: MarketKey(stringValue: id))
        }
    }
}

struct SharedStore: Sendable {
    let directory: URL
    private let catalogFile = DecodedFile<MarketCatalog>("catalog.json")
    private let historyFile = DecodedFile<HistoryDocument>("history.json")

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

    func readSnapshot(includeCatalog: Bool = true, widgetSize: WidgetPageSize? = nil) throws -> SharedSnapshot {
        try withLock {
            let settings = try readSettingsFile()
            let pages = try readPages()
            let catalog = includeCatalog ? try readCacheFile(catalogFile) : nil
            let history: HistoryCache
            if let widgetSize {
                let pairs = pages.visiblePairs(settings.pairs, size: widgetSize)
                history = try readWidgetHistory(ids: catalog?.uniqueMarketIDs(for: Array(pairs)) ?? [])
            } else {
                history = try readCacheFile(historyFile)?.history ?? HistoryCache()
            }
            let yahooBudget = try read(YahooRequestBudget.self, file: "yahoo-budget.json")
            return SharedSnapshot(
                settings: settings,
                catalog: catalog,
                cache: try readRecoverable(QuoteCache.self, file: "quotes.json") ?? QuoteCache(),
                history: history,
                pages: pages,
                retryAt: try read(RequestBudget.self, file: "request-budget.json")?.retryAt ?? .distantPast,
                yahooLastRequestAt: yahooBudget?.lastAttemptAt,
                yahooNextRequestAt: yahooBudget?.availableAt ?? .distantPast
            )
        }
    }

    private func readWidgetHistory(ids: [String]) throws -> HistoryCache {
        guard !ids.isEmpty, let data = try bytes(file: historyFile.name) else { return HistoryCache() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        decoder.userInfo[WidgetHistory.marketIDs] = ids
        do { return try decoder.decode(WidgetHistory.self, from: data).history }
        catch is DecodingError { return HistoryCache() }
    }

    func saveSettings(_ settings: AppSettings) throws {
        try withLock {
            let previous = try readSettingsFile()
            try validatePairIDs(settings)
            let previousPairs = Set(previous.pairs)
            guard previousPairs != Set(settings.pairs) else {
                try write(settings, file: "settings.json")
                return
            }
            let unchangedIDs = Set(settings.pairs.filter { previousPairs.contains($0) }.map { $0.id.uuidString })
            var cache = try readRecoverable(QuoteCache.self, file: "quotes.json") ?? QuoteCache()
            cache.quotes = cache.quotes.filter { unchangedIDs.contains($0.key) }
            cache.errors = cache.errors.filter { unchangedIDs.contains($0.key) }
            if !settings.pairs.contains(where: { !$0.isYahooMarket }) { cache.message = nil }
            if let catalog = try readCacheFile(catalogFile) {
                let marketIDs = Set(catalog.uniqueMarketIDs(for: settings.pairs))
                if var document = try readCacheFile(historyFile),
                   document.history.markets.keys.contains(where: { !marketIDs.contains($0) }) {
                    document.retain(marketIDs)
                    try writeHistory(document)
                }
            }
            try write(cache, file: "quotes.json")
            try write(settings, file: "settings.json")
        }
    }

    func readCatalog() throws -> MarketCatalog? {
        try withLock { try readCacheFile(catalogFile) }
    }

    func saveCatalog(_ catalog: MarketCatalog) throws {
        try withLock {
            let data = try write(catalog, file: catalogFile.name)
            catalogFile.store(catalog, data: data)
        }
    }

    func readCache() throws -> QuoteCache {
        try withLock { try readRecoverable(QuoteCache.self, file: "quotes.json") ?? QuoteCache() }
    }

    func readHistory() throws -> HistoryCache {
        try withLock { try readCacheFile(historyFile)?.history ?? HistoryCache() }
    }

    func saveHistory(_ history: MarketHistory, for marketID: String) throws {
        try withLock {
            let settings = try readSettingsFile()
            let catalog = try readCacheFile(catalogFile)
            guard catalog?.uniqueMarketIDs(for: settings.pairs).contains(marketID) == true else { return }
            var document = try readCacheFile(historyFile) ?? HistoryDocument()
            if let previous = document.history.markets[marketID], previous.fetchedAt > history.fetchedAt { return }
            document.update(history, for: marketID)
            try writeHistory(document)
        }
    }

    func saveQuotes(_ quotes: [String: Quote], for expectedPairs: [TrackedPair], errors: [String: LocalizedMessage], message: LocalizedMessage?, attemptedAt: Date, updateMessage: Bool = true) throws {
        try withLock {
            var cache = try readRecoverable(QuoteCache.self, file: "quotes.json") ?? QuoteCache()
            let settings = try readSettingsFile()
            let validIDs = Set(settings.pairs.map { $0.id.uuidString })
            let expected = Set(expectedPairs)
            let pairIDs = Set(settings.pairs.filter { expected.contains($0) }.map { $0.id.uuidString })
            guard !pairIDs.isEmpty else { return }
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
            if updateMessage && pairIDs.count == expected.count { cache.message = message }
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
        if let pages = try readRecoverable(WidgetPages.self, file: "widget-pages.json") { return pages }
        let previousPage = try readRecoverable(Int.self, file: "page.json") ?? 0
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
        try validatePairIDs(settings)
        guard settings.yahooETFAdded != true else { return settings }
        if !settings.pairs.contains(where: \.isYahooMarket) {
            var etf = TrackedPair.vanguard
            if settings.pairs.contains(where: { $0.id == etf.id }) { etf.id = UUID() }
            settings.pairs.insert(etf, at: min(3, settings.pairs.count))
        }
        settings.yahooETFAdded = true
        try write(settings, file: "settings.json")
        return settings
    }

    private func validatePairIDs(_ settings: AppSettings) throws {
        guard Set(settings.pairs.map(\.id)).count == settings.pairs.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        try autoreleasepool {
            try withStorageLock(body)
        }
    }

    private func withStorageLock<T>(_ body: () throws -> T) throws -> T {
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

    private func bytes(file: String) throws -> Data? {
        do {
            return try Data(contentsOf: directory.appendingPathComponent(file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func read<T: Decodable>(_ type: T.Type, file: String) throws -> T? {
        guard let data = try bytes(file: file) else { return nil }
        return try decode(type, from: data)
    }

    // Only disposable data can be regenerated. Preserve settings, request
    // budgets and real I/O failures instead of silently resetting them.
    private func readRecoverable<T: Decodable>(_ type: T.Type, file: String) throws -> T? {
        do { return try read(type, file: file) }
        catch is DecodingError { return nil }
    }

    private func readCacheFile<T>(_ file: DecodedFile<T>) throws -> T? {
        guard let data = try bytes(file: file.name) else { return nil }
        if let value = file.lookup(data) { return value }
        do {
            let value = try decode(T.self, from: data)
            file.store(value, data: data)
            return value
        } catch is DecodingError {
            return nil
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(type, from: data)
    }

    private func writeHistory(_ history: HistoryDocument) throws {
        var document = history
        let data = try document.encoded()
        try persist(data, file: historyFile.name)
        historyFile.store(document, data: data)
    }

    @discardableResult
    private func write<T: Encodable>(_ value: T, file: String) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(value)
        try persist(data, file: file)
        return data
    }

    private func persist(_ data: Data, file: String) throws {
        #if os(iOS)
        try data.write(to: directory.appendingPathComponent(file), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: directory.appendingPathComponent(file), options: .atomic)
        #endif
    }
}
