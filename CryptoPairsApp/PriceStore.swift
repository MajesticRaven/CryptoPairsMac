import Foundation
import SwiftUI
import WidgetKit

@MainActor
final class PriceStore: ObservableObject {
    @Published private(set) var settings = AppSettings(pairs: [])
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
    private let session: URLSession
    private let reloadWidget: () -> Void
    private var loadingTask: Task<Void, Never>?
    private var selectedPair: TrackedPair?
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

    init(persistence: SharedStore? = nil, session: URLSession = PriceRefresh.priceSession, reloadWidget: @escaping () -> Void = {
        WidgetCenter.shared.reloadTimelines(ofKind: AppIdentity.widgetKind)
    }) {
        self.persistence = persistence
        self.session = session
        self.reloadWidget = reloadWidget
        loadStorage()
    }

    deinit {
        pollingTask?.cancel()
        loadingTask?.cancel()
        refreshTask?.cancel()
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
            isRefreshing = false
            reloadAfterRefresh = false
            // The reserved Yahoo request may still commit after cancellation.
            if refreshTask == nil { reloadWidgetIfNeeded() }
            return
        }

        isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        loadStorage()
    }

    func retryStorage() {
        loadStorage()
    }

    func requestRefresh() {
        requestRefresh(request: .quotes(.all, historyPair: selectedPair ?? settings.pairs.first))
    }

    private func requestRefresh(updateWidget: Bool = true, request: PriceRefreshRequest) {
        guard isActive, isReady, let persistence else { return }
        if let refreshTask, !refreshTask.isCancelled {
            reloadAfterRefresh = reloadAfterRefresh || updateWidget
            return
        }

        let previousTask = refreshTask
        let pendingLoad = loadingTask
        let id = UUID()
        refreshID = id
        reloadAfterRefresh = updateWidget
        isRefreshing = true
        refreshTask = Task { [weak self] in
            await previousTask?.value
            await pendingLoad?.value
            guard let self else { return }
            defer {
                if self.refreshID == id {
                    self.isRefreshing = false
                    self.refreshTask = nil
                    self.reloadAfterRefresh = false
                }
                if !self.isActive || Task.isCancelled { self.reloadWidgetIfNeeded() }
            }

            do {
                try Task.checkCancellation()
                guard self.isActive, self.isReady, self.refreshID == id else { return }
                if case .catalog = request {
                    self.catalogError = nil
                } else {
                    self.needsWidgetReload = true
                }
                let refresh = PriceRefresh(store: persistence, session: self.session) { [weak self] quotes in
                    await self?.showQuotes(quotes, for: id)
                }
                try await refresh.refresh(request)
                try Task.checkCancellation()
                guard self.isActive, self.refreshID == id else { return }
                let snapshot = try await Task.detached(priority: .utility) {
                    try persistence.readSnapshot()
                }.value
                try Task.checkCancellation()
                guard self.isActive, self.refreshID == id else { return }
                self.apply(snapshot)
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

    private func showQuotes(_ quotes: QuoteCache, for id: UUID) {
        guard isActive, refreshID == id, !Task.isCancelled else { return }
        cache = quotes
    }

    private func apply(_ snapshot: SharedSnapshot) {
        if catalog?.fetchedAt != snapshot.catalog?.fetchedAt || catalog?.retryAt != snapshot.catalog?.retryAt ||
            catalog?.markets != snapshot.catalog?.markets {
            catalog = snapshot.catalog
        }
        cache = snapshot.cache
        if history.markets != snapshot.history.markets { history = snapshot.history }
        retryAt = snapshot.retryAt
        lastYahooRequest = snapshot.yahooLastRequestAt
        if yahooNextRequestAt != snapshot.yahooNextRequestAt { yahooNextRequestAt = snapshot.yahooNextRequestAt }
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
        await loadingTask?.value
        await refreshTask?.value
        guard !Task.isCancelled, catalog?.isExpired() != false else { return }
        requestRefresh(updateWidget: false, request: .catalog)
        await refreshTask?.value
    }

    func selectPair(_ pair: TrackedPair) async {
        guard !Task.isCancelled else { return }
        selectedPair = pair
        guard !pair.isYahooMarket else { return }
        await loadingTask?.value
        await refreshTask?.value
        let now = Date()
        guard !Task.isCancelled, selectedPair == pair, settings.refreshInterval > 0,
              max(retryAt, automaticRetryAt) <= now, let route = catalog?.route(for: pair) else { return }
        let needsHistory = route.marketIDs.contains { history.markets[$0]?.needsRefresh(at: now) ?? true }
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
        guard interval != settings.refreshInterval else { return nil }
        var updated = settings
        updated.refreshInterval = interval
        if let message = save(updated) { return message }
        if interval == 0, let refreshTask {
            refreshTask.cancel()
            loadStorage()
        }
        startPolling()
        return nil
    }

    func setLanguage(_ language: AppLanguage) -> LocalizedMessage? {
        guard language != settings.language else { return nil }
        do {
            guard isReady, let persistence else { return LocalizedMessage("error.retryStorage") }
            try persistence.saveLanguage(language)
            settings.language = language
            reloadWidget()
            return nil
        } catch {
            return PriceError.message(for: error)
        }
    }

    private func loadStorage() {
        guard loadingTask == nil else { return }
        let existingStore = persistence
        let previousSettings = settings
        let previous = refreshTask
        storageError = nil
        loadingTask = Task { [weak self] in
            await previous?.value
            do {
                let (store, snapshot) = try await Task.detached(priority: .userInitiated) {
                    let store = try existingStore ?? SharedStore()
                    return (store, try store.readSnapshot())
                }.value
                guard let self, !Task.isCancelled else { return }
                self.loadingTask = nil
                self.persistence = store
                if self.settings == previousSettings && self.settings != snapshot.settings {
                    self.settings = snapshot.settings
                }
                self.apply(snapshot)
                self.isReady = true
                self.startPolling()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.loadingTask = nil
                self.storageError = PriceError.message(for: error)
                self.isReady = false
                self.pollingTask?.cancel()
            }
        }
    }

    private func save(_ updated: AppSettings) -> LocalizedMessage? {
        guard isReady, let persistence else {
            return LocalizedMessage("error.retryStorage")
        }
        do {
            try persistence.saveSettings(updated)
            if Set(updated.pairs) != Set(settings.pairs) {
                loadingTask?.cancel()
                loadingTask = nil
                apply(try persistence.readSnapshot())
            }
            settings = updated
            if refreshTask == nil { needsWidgetReload = false }
            reloadWidget()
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
        reloadWidget()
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
        guard isActive, isReady, loadingTask == nil, effectiveInterval > 0, !settings.pairs.isEmpty else { return }

        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshTask?.value
                guard !Task.isCancelled, let delay = self?.pollDelay() else { return }
                if delay > 0 {
                    do {
                        try await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(250))
                    } catch { return }
                }
            }
        }
    }

    // Do not retain the store across a sleep, which can last up to a day.
    private func pollDelay() -> TimeInterval? {
        guard isActive, isReady, loadingTask == nil, effectiveInterval > 0 else { return nil }
        let schedule = settings.refreshSchedule(
            interval: effectiveInterval,
            lastKrakenRefresh: lastKrakenRefresh,
            krakenRetryAt: max(retryAt, automaticRetryAt),
            lastYahooRequest: lastYahooRequest,
            yahooNextRequestAt: yahooNextRequestAt
        )
        let due = schedule.dueSources(at: Date())
        if !due.isEmpty {
            requestRefresh(updateWidget: false, request: .quotes(due, historyPair: selectedPair ?? settings.pairs.first))
            return 0
        }
        return schedule.nextDate.map { min(86_400, max(0.25, $0.timeIntervalSinceNow)) }
    }
}
