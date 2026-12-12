import SwiftUI
import WidgetKit

private struct WidgetRow: Identifiable {
    let pair: TrackedPair
    let quote: Quote?
    let history: PriceHistory
    let error: LocalizedMessage?
    var id: UUID { pair.id }

    func value(locale: Locale) -> String {
        quote.map { PriceFormat.value($0.value, locale: locale) } ?? "—"
    }
}

private struct PriceEntry: TimelineEntry {
    let date: Date
    let rows: [WidgetRow]
    let page: Int
    let pageCount: Int
    let error: LocalizedMessage?
    let language: AppLanguage

    static var preview: PriceEntry {
        let date = Date()
        let values: [Decimal] = [2489.42, 4.59, 0.001844, 172.86]
        let rows = AppSettings.defaultPairs.enumerated().map { index, pair in
            let value = values[index]
            let quote = Quote(value: value, receivedAt: date, isCalculated: index == 2, previousValue: value * Decimal(string: "0.999")!)
            let points: [HistoryPoint] = pair.isYahooMarket ? [] : (0...288).map { step in
                let change = sin(Double(step) / 19) * 0.008 + Double(step) / 288 * 0.025
                return HistoryPoint(date: date.addingTimeInterval(Double(step - 288) * 300), value: value * Decimal(0.975 + change))
            }
            return WidgetRow(pair: pair, quote: quote, history: PriceHistory(points: points, quote: quote, now: date), error: nil)
        }
        return PriceEntry(date: date, rows: rows, page: 0, pageCount: 1, error: nil,
                          language: SharedStore.preferredLanguage)
    }
}

// Join the market histories once per visible pair, then clip the same
// points to each future timeline entry's 24-hour window.
private struct WidgetPage {
    private let rows: [(pair: TrackedPair, quote: Quote?, points: [HistoryPoint], error: LocalizedMessage?)]
    private let page: Int
    private let pageCount: Int
    private let message: LocalizedMessage?
    private let language: AppLanguage

    init(family: WidgetFamily) throws {
        let size: WidgetPageSize = family == .systemLarge ? .large : .medium
        let snapshot = try SharedStore().readSnapshot(widgetSize: size)
        let count = snapshot.settings.pairs.count
        page = snapshot.pages.page(for: size, pairCount: count)
        pageCount = size.pageCount(for: count)
        language = snapshot.settings.language
        message = snapshot.cache.message
        let pairs = snapshot.pages.visiblePairs(snapshot.settings.pairs, size: size)
        rows = pairs.map { pair in
            let id = pair.id.uuidString
            let points = snapshot.catalog?.route(for: pair)?.history(from: snapshot.history.markets) ?? []
            return (pair, snapshot.cache.quotes[id], points, snapshot.cache.errors[id])
        }
    }

    func entry(at now: Date) -> PriceEntry {
        let visible = rows.map { row in
            WidgetRow(pair: row.pair, quote: row.quote,
                      history: PriceHistory(points: row.points, quote: row.quote, now: now), error: row.error)
        }
        return PriceEntry(date: now, rows: visible, page: page, pageCount: pageCount, error: message, language: language)
    }
}

private struct PriceProvider: TimelineProvider {
    func placeholder(in context: Context) -> PriceEntry { .preview }

    func getSnapshot(in context: Context, completion: @escaping (PriceEntry) -> Void) {
        completion(context.isPreview ? .preview : readEntry(family: context.family))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PriceEntry>) -> Void) {
        do {
            let page = try WidgetPage(family: context.family)
            let now = Date()
            let entry = page.entry(at: now)
            let expirationDates = Set(entry.rows.flatMap { $0.history.cacheExpirationDates })
            let expiredEntries = expirationDates.filter { $0 > now }.sorted().map {
                page.entry(at: $0)
            }
            completion(Timeline(entries: [entry] + expiredEntries, policy: .never))
        } catch {
            completion(Timeline(entries: [errorEntry(error)], policy: .after(Date().addingTimeInterval(900))))
        }
    }

    private func readEntry(family: WidgetFamily) -> PriceEntry {
        do {
            return try WidgetPage(family: family).entry(at: Date())
        } catch {
            return errorEntry(error)
        }
    }

    private func errorEntry(_ error: Error) -> PriceEntry {
        PriceEntry(date: Date(), rows: [], page: 0, pageCount: 1,
                   error: PriceError.message(for: error), language: SharedStore.preferredLanguage)
    }
}

private struct MarketWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    let entry: PriceEntry
    private let l10n: Translations

    init(entry: PriceEntry) {
        self.entry = entry
        l10n = Translations(entry.language)
    }

    private var pageSize: WidgetPageSize { family == .systemLarge ? .large : .medium }
    private var pageCount: Int { entry.pageCount }
    private var page: Int { entry.page }
    private var rows: [WidgetRow] { entry.rows }
    private var foreground: Color { renderingMode == .fullColor ? .white : .primary }

    var body: some View {
        VStack(spacing: family == .systemLarge ? 10 : 4) {
            if rows.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "chart.xyaxis.line").font(.title)
                    Text(entry.error == nil ? l10n.text("widget.addQuotes") : l10n.text("widget.dataUnavailable")).font(.headline)
                    Text(entry.error?.text(in: l10n) ?? l10n.text("widget.choosePairs"))
                        .font(.caption).lineLimit(3)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else if family == .systemLarge, let first = rows.first {
                hero(first)
                Divider().overlay(foreground.opacity(0.15))
                ForEach(Array(rows.dropFirst())) { row in compactRow(row) }
                Spacer(minLength: 0)
            } else {
                ForEach(rows) { row in compactRow(row) }
                Spacer(minLength: 0)
            }
            footer
        }
        .foregroundStyle(foreground)
        .environment(\.locale, l10n.locale)
        .containerBackground(for: .widget) { MarketBackdrop() }
        .widgetURL(URL(string: "cryptopairsmac://pair/\(rows.first?.id.uuidString ?? "")"))
    }

    private func priceColor(_ row: WidgetRow) -> Color {
        renderingMode == .fullColor ? row.quote?.movement.weatherColor ?? .white : .primary
    }

    private func hero(_ row: WidgetRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.pair.symbol).font(.system(size: 17, weight: .semibold, design: .rounded))
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text((row.quote?.isCalculated == true ? "≈ " : "") + row.value(locale: l10n.locale))
                            .font(.system(size: 38, weight: .light, design: .rounded))
                            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
                            .foregroundStyle(priceColor(row))
                        Text(row.pair.quote).font(.caption).opacity(0.65)
                    }
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 5) {
                    Image(systemName: row.quote?.movement.symbol ?? "chart.xyaxis.line")
                        .font(.title2).foregroundStyle(priceColor(row))
                    Text(row.history.changeText(locale: l10n.locale).map { l10n.text("widget.dayChange", $0) }
                         ?? (row.pair.isYahooMarket ? "Xetra" : l10n.text("chart.period")))
                        .font(.caption2).opacity(0.75)
                }
            }
            if row.history.points.count > 1 {
                PriceSparkline(history: row.history)
                    .frame(height: 58)
                    .environment(\.colorScheme, .dark)
            } else {
                Text(row.pair.isYahooMarket ? l10n.text("widget.marketPrice") : l10n.text("widget.historyPending"))
                    .font(.caption).opacity(0.6).frame(height: 32)
            }
            if let error = row.error {
                Label(row.quote == nil ? l10n.text("quote.unavailable") : l10n.text("quote.cached"), systemImage: "exclamationmark.circle")
                    .font(.caption2).foregroundStyle(.orange).help(error.text(in: l10n))
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func compactRow(_ row: WidgetRow) -> some View {
        Link(destination: URL(string: "cryptopairsmac://pair/\(row.id.uuidString)")!) {
            HStack(spacing: 10) {
                Text(row.pair.symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 78, alignment: .leading)
                    .lineLimit(1).minimumScaleFactor(0.7)
                if row.history.points.count > 1 {
                    PriceSparkline(history: row.history)
                        .environment(\.colorScheme, .dark)
                        .frame(maxWidth: .infinity).frame(height: 23)
                } else {
                    Text(row.pair.isYahooMarket ? "Xetra" : "—")
                        .font(.caption2).opacity(0.5).frame(maxWidth: .infinity)
                }
                HStack(spacing: 3) {
                    if row.error != nil { Image(systemName: "exclamationmark.circle").foregroundStyle(.orange) }
                    else { Image(systemName: row.quote?.movement.symbol ?? "minus").opacity(0.7) }
                    Text((row.quote?.isCalculated == true ? "≈ " : "") + row.value(locale: l10n.locale))
                        .font(.system(size: 14, weight: .medium, design: .rounded)).monospacedDigit()
                }
                .font(.system(size: 9))
                .foregroundStyle(priceColor(row))
                .frame(minWidth: 98, alignment: .trailing)
                .lineLimit(1).minimumScaleFactor(0.65)
            }
            .padding(.vertical, 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(row.pair.symbol), \(row.value(locale: l10n.locale)) \(row.pair.quote)")
        .accessibilityHint(row.error?.text(in: l10n) ?? "")
        .help(row.error?.text(in: l10n) ?? "")
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if pageCount > 1 {
                Button(intent: ChangeWidgetPageIntent(delta: -1, size: pageSize)) { Image(systemName: "chevron.left") }
                    .accessibilityLabel(l10n.text("widget.previous"))
                Text("\(page + 1)/\(pageCount)").monospacedDigit()
                Button(intent: ChangeWidgetPageIntent(delta: 1, size: pageSize)) { Image(systemName: "chevron.right") }
                    .accessibilityLabel(l10n.text("widget.next"))
            } else {
                Text("Kraken · Yahoo").opacity(0.55)
            }
            Spacer(minLength: 0)
            if let date = rows.compactMap({ $0.quote?.receivedAt }).min() {
                Text(date.formatted(.dateTime.day(.twoDigits).month(.twoDigits).hour().minute().locale(l10n.locale)))
                    .monospacedDigit().opacity(0.7)
                    .help(l10n.text("widget.oldestCheck", date.formatted(l10n.language.dateStyle)))
            } else { Text(l10n.text("widget.noPrice")).opacity(0.6).help(entry.error?.text(in: l10n) ?? "") }
            Button(intent: RefreshPricesIntent()) {
                Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .semibold))
                    .frame(width: 22, height: 22)
            }
            .accessibilityLabel(l10n.text("action.refresh"))
        }
        .font(.system(size: 10))
        .buttonStyle(.plain)
    }
}

@main
struct CryptoPairsWidget: Widget {
    var body: some WidgetConfiguration {
        let l10n = Translations(SharedStore.preferredLanguage)
        return StaticConfiguration(kind: AppIdentity.widgetKind, provider: PriceProvider()) { entry in
            MarketWidgetView(entry: entry)
        }
        .configurationDisplayName("Crypto Pairs Mac")
        .description(l10n.text("widget.description"))
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}
