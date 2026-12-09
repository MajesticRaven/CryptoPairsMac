import Foundation
import SwiftUI
import WidgetKit

@MainActor
final class PriceStore: ObservableObject {
    @Published private(set) var settings = AppSettings()
    @Published private(set) var catalog: MarketCatalog?
    @Published private(set) var history = HistoryCache()
    @Published private(set) var cache = QuoteCache(
        quotes: [:], errors: [:], message: nil, lastAttempt: nil
    )
    @Published private(set) var isReady = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var storageError: LocalizedMessage?
    @Published private(set) var catalogError: LocalizedMessage?
    @Published private(set) var yahooNextRequestAt = Date.distantPast
    @Published private(set) var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    private var persistence: SharedStore?
    private var isActive = false
    private var refreshTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    private var refreshID: UUID?
    private var needsWidgetReload = false
    private var reloadAfterRefresh = false
    private var retryAt = Date.distantPast
    private var lastKrakenRefresh: Date?
    private var lastYahooRequest: Date?
    private var automaticBackoff: TimeInterval = 0
    private var automaticRetryAt = Date.distantPast

    init() {
        loadStorage()
    }

    var minimumInterval: Int {
        catalog?.minimumInterval(for: settings.pairs) ?? 5
    }

    var effectiveInterval: Int {
        guard settings.refreshInterval > 0 else { return 0 }
        let configured = min(settings.refreshInterval, 86_400)
        if settings.pairs.contains(where: { !$0.isYahooMarket }) {
            return max(configured, minimumInterval, isLowPowerMode ? 60 : 0)
        }
        return settings.pairs.isEmpty ? configured : max(configured, 1800)
    }

    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        guard active else {
            pollingTask?.cancel()
            pollingTask = nil
            refreshTask?.cancel()
            refreshID = nil
            isRefreshing = false
            reloadAfterRefresh = false
            reloadWidgetIfNeeded()
            return
        }

        isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        loadStorage()
        if let refreshTask, refreshTask.isCancelled {
            Task { [weak self] in
                await refreshTask.value
                guard let self, self.isActive else { return }
                self.loadStorage()
            }
        }
        startPolling()
    }

    func retryStorage() {
        loadStorage()
        startPolling()
    }

    func requestRefresh(updateWidget: Bool = true, request: PriceRefreshRequest = .quotes(.all)) {
        guard isActive, isReady, let persistence else { return }
        if let refreshTask, !refreshTask.isCancelled {
            reloadAfterRefresh = reloadAfterRefresh || updateWidget
            return
        }

        let previousTask = refreshTask
        let id = UUID()
        refreshID = id
        reloadAfterRefresh = updateWidget
        isRefreshing = true
        refreshTask = Task { [weak self] in
            await previousTask?.value
            guard let self else { return }
            defer {
                if self.refreshID == id {
                    self.isRefreshing = false
                    self.refreshTask = nil
                    self.reloadAfterRefresh = false
                }
                if !self.isActive { self.reloadWidgetIfNeeded() }
            }

            do {
                try Task.checkCancellation()
                guard self.isActive, self.refreshID == id else { return }
                if case .catalog = request {
                    self.catalogError = nil
                } else {
                    self.needsWidgetReload = true
                }
                try await PriceRefresh(store: persistence).refresh(request)
                try Task.checkCancellation()
                guard self.isActive, self.refreshID == id else { return }
                let snapshot = try await Task.detached(priority: .utility) {
                    try persistence.readSnapshot()
                }.value
                try Task.checkCancellation()
                guard self.isActive, self.refreshID == id else { return }
                if self.catalog?.fetchedAt != snapshot.catalog?.fetchedAt ||
                    self.catalog?.retryAt != snapshot.catalog?.retryAt {
                    self.catalog = snapshot.catalog
                }
                self.cache = snapshot.cache
                self.history = snapshot.history
                self.retryAt = snapshot.retryAt
                self.lastYahooRequest = snapshot.yahooLastRequestAt
                self.yahooNextRequestAt = snapshot.yahooNextRequestAt
                if request.includesKrakenQuotes {
                    self.recordKrakenRefresh(snapshot)
                }
                if self.reloadAfterRefresh { self.reloadWidgetIfNeeded() }
            } catch is CancellationError {
                return
            } catch let error as PriceError where self.refreshID == id {
                if case .catalog = request { self.catalogError = PriceError.message(for: error) }
                else { self.storageError = PriceError.message(for: error) }
            } catch {
                guard self.isActive, self.refreshID == id else { return }
                self.storageError = PriceError.message(for: error)
                self.isReady = false
                self.pollingTask?.cancel()
            }
        }
    }

    private func recordKrakenRefresh(_ snapshot: SharedSnapshot) {
        let krakenPairs = settings.pairs.filter { !$0.isYahooMarket }
        guard !krakenPairs.isEmpty else { return }
        lastKrakenRefresh = Date()
        let hasFreshQuote = snapshot.cache.lastAttempt.map { attemptedAt in
            krakenPairs.contains { pair in
                snapshot.cache.quotes[pair.id.uuidString].map { $0.receivedAt >= attemptedAt } ?? false
            }
        } ?? false
        if hasFreshQuote {
            automaticBackoff = 0
            automaticRetryAt = .distantPast
        } else if snapshot.retryAt <= Date() {
            automaticBackoff = automaticBackoff == 0 ? 15 : min(120, automaticBackoff * 2)
            automaticRetryAt = Date().addingTimeInterval(automaticBackoff)
        }
    }

    func prepareCatalog() async {
        await refreshTask?.value
        guard !Task.isCancelled, catalog?.isExpired() != false else { return }
        requestRefresh(updateWidget: false, request: .catalog)
        await refreshTask?.value
    }

    func refreshHistory(for pair: TrackedPair) async {
        await refreshTask?.value
        guard !Task.isCancelled, settings.refreshInterval > 0, let route = catalog?.route(for: pair) else { return }
        let now = Date()
        let needsHistory = route.marketIDs.contains { id in
            guard let market = history.markets[id] else { return true }
            return now.timeIntervalSince(market.fetchedAt) >= 300 && (market.retryAt ?? .distantPast) <= now
        }
        guard needsHistory else { return }
        requestRefresh(request: .history(pair))
        await refreshTask?.value
    }

    func validationMessage(for pair: TrackedPair) -> LocalizedMessage? {
        if pair.base.isEmpty || pair.quote.isEmpty {
            return LocalizedMessage("editor.chooseCurrencies")
        }
        if pair.base == pair.quote {
            return LocalizedMessage("editor.distinctCurrencies")
        }
        if settings.pairs.contains(where: {
            $0.id != pair.id && $0.base == pair.base && $0.quote == pair.quote && $0.source == pair.source
        }) {
            return LocalizedMessage("editor.duplicatePair")
        }
        if pair.isYahooMarket {
            return pair.base == "VWCE" && pair.quote == "EUR" ? nil : LocalizedMessage("editor.etfCurrency")
        }
        guard let catalog else {
            return LocalizedMessage("editor.catalogRequired")
        }
        if catalog.route(for: pair) == nil {
            return LocalizedMessage("editor.noRoute")
        }
        return nil
    }

    func savePair(_ pair: TrackedPair) -> LocalizedMessage? {
        if let message = validationMessage(for: pair) { return message }
        var updated = settings
        if let index = updated.pairs.firstIndex(where: { $0.id == pair.id }) {
            updated.pairs[index] = pair
        } else {
            updated.pairs.append(pair)
        }
        refreshTask?.cancel()
        if let message = save(updated) { return message }
        if settings.refreshInterval > 0 { requestRefresh() }
        startPolling()
        return nil
    }

    func deletePairs(at offsets: IndexSet) {
        var updated = settings
        updated.pairs.remove(atOffsets: offsets)
        refreshTask?.cancel()
        if let message = save(updated) {
            storageError = message
            return
        }
        if settings.refreshInterval > 0 { requestRefresh() }
        startPolling()
    }

    func movePairs(from source: IndexSet, to destination: Int) {
        var updated = settings
        updated.pairs.move(fromOffsets: source, toOffset: destination)
        if let message = save(updated) {
            storageError = message
        }
    }

    func setRefreshInterval(_ interval: Int) -> LocalizedMessage? {
        guard interval <= 86_400 else { return LocalizedMessage("settings.maximumInterval") }
        if interval != 0 && interval < minimumInterval {
            return LocalizedMessage("settings.minimumIntervalError", .text(String(minimumInterval)))
        }
        var updated = settings
        updated.refreshInterval = interval
        if let message = save(updated) { return message }
        startPolling()
        return nil
    }

    func setLanguage(_ language: AppLanguage) -> LocalizedMessage? {
        guard language != settings.language else { return nil }
        do {
            let store = try persistence ?? SharedStore()
            try store.saveLanguage(language)
            settings.language = language
            WidgetCenter.shared.reloadTimelines(ofKind: AppIdentity.widgetKind)
            return nil
        } catch {
            return PriceError.message(for: error)
        }
    }

    private func loadStorage() {
        do {
            let store = try SharedStore()
            let snapshot = try store.readSnapshot()
            persistence = store
            settings = snapshot.settings
            catalog = snapshot.catalog
            cache = snapshot.cache
            history = snapshot.history
            retryAt = snapshot.retryAt
            lastYahooRequest = snapshot.yahooLastRequestAt
            yahooNextRequestAt = snapshot.yahooNextRequestAt
            storageError = nil
            isReady = true
        } catch {
            persistence = nil
            if let storedSettings = try? SharedStore().readSettings() { settings = storedSettings }
            storageError = PriceError.message(for: error)
            isReady = false
        }
    }

    private func save(_ updated: AppSettings) -> LocalizedMessage? {
        guard let persistence else {
            return LocalizedMessage("error.retryStorage")
        }
        do {
            try persistence.saveSettings(updated)
            let snapshot = try persistence.readSnapshot()
            settings = snapshot.settings
            cache = snapshot.cache
            history = snapshot.history
            lastYahooRequest = snapshot.yahooLastRequestAt
            yahooNextRequestAt = snapshot.yahooNextRequestAt
            needsWidgetReload = false
            WidgetCenter.shared.reloadTimelines(ofKind: AppIdentity.widgetKind)
            return nil
        } catch {
            storageError = PriceError.message(for: error)
            isReady = false
            pollingTask?.cancel()
            return PriceError.message(for: error)
        }
    }

    private func reloadWidgetIfNeeded() {
        guard needsWidgetReload else { return }
        needsWidgetReload = false
        WidgetCenter.shared.reloadTimelines(ofKind: AppIdentity.widgetKind)
    }

    func updatePowerMode() {
        let enabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        guard enabled != isLowPowerMode else { return }
        isLowPowerMode = enabled
        startPolling()
    }

    private func startPolling() {
        pollingTask?.cancel()
        pollingTask = nil
        guard isActive, isReady, effectiveInterval > 0, !settings.pairs.isEmpty else { return }

        pollingTask = Task { [weak self] in
            guard let self else { return }
            do {
                while self.isActive && self.isReady && self.effectiveInterval > 0 {
                    await self.refreshTask?.value
                    try Task.checkCancellation()
                    guard self.isActive, self.isReady, self.effectiveInterval > 0 else { return }
                    let schedule = self.settings.refreshSchedule(
                        interval: self.effectiveInterval,
                        lastKrakenRefresh: self.lastKrakenRefresh,
                        krakenRetryAt: max(self.retryAt, self.automaticRetryAt),
                        lastYahooRequest: self.lastYahooRequest,
                        yahooNextRequestAt: self.yahooNextRequestAt
                    )
                    let due = schedule.dueSources(at: Date())
                    if !due.isEmpty {
                        self.requestRefresh(updateWidget: false, request: .quotes(due))
                    } else if let nextDate = schedule.nextDate {
                        try await Task.sleep(for: .seconds(max(0.25, nextDate.timeIntervalSinceNow)), tolerance: .milliseconds(250))
                    } else {
                        return
                    }
                }
            } catch {
                return
            }
        }
    }
}
