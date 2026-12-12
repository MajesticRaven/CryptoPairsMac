import SwiftUI
import Charts

struct PairDetailView: View {
    @EnvironmentObject private var prices: PriceStore
    @Environment(\.translations) private var l10n
    let pair: TrackedPair
    let edit: () -> Void

    private var quote: Quote? { prices.cache.quotes[pair.id.uuidString] }
    private var history: PriceHistory {
        let points = prices.catalog?.route(for: pair)?.history(from: prices.history.markets) ?? []
        return PriceHistory(points: points, quote: quote)
    }
    private var historyError: LocalizedMessage? {
        prices.catalog?.route(for: pair)?.marketIDs.compactMap { prices.history.markets[$0]?.error }.first
    }

    var body: some View {
        let data = history
        ScrollView {
            VStack(spacing: 20) {
                header(history: data)
                if let error = prices.cache.errors[pair.id.uuidString] {
                    let message = error.text(in: l10n)
                    Label(quote == nil ? message : l10n.text("quote.withSavedPrice", message), systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if pair.isYahooMarket { etfPanel } else { chartPanel(data: data) }
                HStack(alignment: .top, spacing: 16) {
                    PairCalculator(pair: pair, quote: quote)
                    information
                }
                widgetHint
            }
            .padding(28)
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(.white)
        .task(id: pair) {
            await prices.selectPair(pair)
        }
    }

    private func header(history: PriceHistory) -> some View {
        VStack(spacing: 10) {
            HStack {
                Label(pair.isYahooMarket ? "Vanguard FTSE All-World" : l10n.text("market.cryptoKraken"), systemImage: pair.isYahooMarket ? "chart.bar.xaxis" : "globe")
                    .font(.caption).foregroundStyle(.white.opacity(0.65))
                Spacer()
                Button(action: edit) { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).help(l10n.text("action.editPair"))
            }
            .padding(.bottom, 14)
            Text(pair.symbol).font(.system(size: 30, weight: .medium, design: .rounded))
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(quote.map { ($0.isCalculated ? "≈ " : "") + formatPrice($0.value) } ?? "—")
                    .font(.system(size: 68, weight: .light, design: .rounded))
                    .foregroundStyle(quote?.movement.weatherColor ?? .white)
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.4)
                Text(pair.quote).font(.title2).foregroundStyle(.white.opacity(0.6))
            }
            if let change = history.changeText(locale: l10n.locale), !pair.isYahooMarket {
                Label(l10n.text("chart.dayChange", change), systemImage: history.isPositive ? "arrow.up.right" : "arrow.down.right")
                    .font(.callout.weight(.medium))
                    .foregroundStyle((history.isPositive ? PriceMovement.up : .down).weatherColor)
            } else {
                Text(pair.isYahooMarket ? l10n.text("quote.etfPrice") : l10n.text("quote.unitPrice", pair.base))
                    .font(.callout).foregroundStyle(.white.opacity(0.65))
            }
            HStack(spacing: 10) {
                Text(quote.map { l10n.text("quote.checkedAt", $0.receivedAt.formatted(l10n.language.dateStyle)) }
                     ?? l10n.text("quote.waiting"))
                    .font(.caption).foregroundStyle(.white.opacity(0.55))
                Button {
                    prices.requestRefresh()
                } label: {
                    if prices.isRefreshing { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.clockwise") }
                }
                .buttonStyle(.borderless)
                .disabled(prices.isRefreshing)
                .help(l10n.text("action.refreshShortcut"))
                .accessibilityLabel(l10n.text("action.refresh"))
            }
        }
        .padding(.bottom, 6)
    }

    private func chartPanel(data: PriceHistory) -> some View {
        WeatherPanel {
            VStack(alignment: .leading, spacing: 16) {
                if data.points.count > 1 {
                    MarketDayChart(history: data, currency: pair.quote)
                    HStack {
                        Text(l10n.text("chart.minimum", data.minimum.map(formatPrice) ?? "—"))
                        Spacer()
                        Text(l10n.text("chart.maximum", data.maximum.map(formatPrice) ?? "—"))
                    }
                    .font(.caption).foregroundStyle(.white.opacity(0.65)).monospacedDigit()
                    if !data.isComplete {
                        Text(l10n.text("chart.partial"))
                            .font(.caption).foregroundStyle(.white.opacity(0.6))
                    }
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "chart.xyaxis.line").font(.largeTitle)
                        Text(l10n.text("chart.loading"))
                        Text(l10n.text("chart.independent")).font(.caption)
                    }
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, minHeight: 160)
                }
                if let historyError {
                    Label(historyError.text(in: l10n), systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }

    private var etfPanel: some View {
        WeatherPanel {
            VStack(alignment: .leading, spacing: 14) {
                Label(l10n.text("quote.marketHeading"), systemImage: "building.columns")
                    .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.6))
                Text("Vanguard FTSE All-World").font(.title2.weight(.medium))
                Text("VWCE.DE · Xetra · EUR").foregroundStyle(.white.opacity(0.7))
                Divider().overlay(.white.opacity(0.12))
                LabeledContent(l10n.text("quote.marketTime"), value: quote?.marketAt?.formatted(l10n.language.dateStyle) ?? "—")
                LabeledContent(l10n.text("quote.nextCheck"), value: prices.yahooNextRequestAt > Date()
                               ? prices.yahooNextRequestAt.formatted(l10n.language.dateStyle)
                               : l10n.text("quote.availableNow"))
                Text(l10n.text("quote.yahooHint"))
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
            }
        }
    }

    private var information: some View {
        WeatherPanel {
            VStack(alignment: .leading, spacing: 14) {
                Label(l10n.text("quote.about"), systemImage: "info.circle")
                    .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.6))
                Text(pair.isYahooMarket ? "Yahoo · Xetra" : "Kraken").font(.title3.weight(.medium))
                Text(quote?.isCalculated == true ? l10n.text("quote.calculated") : l10n.text("quote.lastMarket"))
                    .font(.callout)
                Text(l10n.text("quote.colorHint"))
                    .font(.caption).foregroundStyle(.white.opacity(0.55))
            }
        }
    }

    private var widgetHint: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.on.rectangle")
            Text(l10n.text("widget.desktopHint"))
            Spacer(minLength: 0)
        }
        .font(.caption).foregroundStyle(.white.opacity(0.45))
    }

    private func formatPrice(_ price: Decimal) -> String {
        PriceFormat.value(price, locale: l10n.locale)
    }
}

private struct PairCalculator: View {
    @Environment(\.translations) private var l10n
    let pair: TrackedPair
    let quote: Quote?
    @State private var amount = "1"
    @State private var reverse = false

    var body: some View {
        WeatherPanel {
            VStack(alignment: .leading, spacing: 14) {
                Label(l10n.text("calculator.title"), systemImage: "equal.circle")
                    .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.6))
                HStack {
                    TextField(l10n.text("calculator.amount"), text: $amount)
                        .textFieldStyle(.plain).font(.title2).accessibilityLabel(l10n.text("calculator.amountAccessibility"))
                    Text(reverse ? pair.quote : pair.base).foregroundStyle(.secondary)
                    Button { reverse.toggle() } label: { Image(systemName: "arrow.up.arrow.down") }
                        .buttonStyle(.borderless).help(l10n.text("calculator.reverse"))
                }
                Divider().overlay(.white.opacity(0.12))
                if let result = quote?.convertedValue(amount: amount, reversed: reverse) {
                    Text("≈ \(PriceFormat.value(result, locale: l10n.locale)) \(reverse ? pair.base : pair.quote)")
                        .font(.title3.weight(.medium)).monospacedDigit().textSelection(.enabled)
                } else {
                    Text(quote == nil ? l10n.text("calculator.requiresQuote") : l10n.text("calculator.invalidAmount"))
                        .foregroundStyle(.secondary)
                }
                Text(l10n.text("calculator.hint")).font(.caption).foregroundStyle(.white.opacity(0.55))
            }
        }
    }

}

private struct MarketDayChart: View {
    @Environment(\.translations) private var l10n
    let history: PriceHistory
    let currency: String
    private let samples: [(index: Int, date: Date, value: Double, segment: Int)]
    private let range: ClosedRange<Double>
    @State private var selectedDate: Date?

    init(history: PriceHistory, currency: String) {
        self.history = history
        self.currency = currency
        var segment = 0
        samples = history.points.enumerated().map { index, point in
            if index > 0 && point.date.timeIntervalSince(history.points[index - 1].date) > MarketHistory.candleInterval { segment += 1 }
            return (index, point.date, NSDecimalNumber(decimal: point.value).doubleValue, segment)
        }
        let low = NSDecimalNumber(decimal: history.minimum ?? 0).doubleValue
        let high = NSDecimalNumber(decimal: history.maximum ?? 1).doubleValue
        let padding = max((high - low) * 0.15, max(abs(high) * 0.0001, 1e-15))
        range = (low - padding)...(high + padding)
    }

    var body: some View {
        let color = (history.isPositive ? PriceMovement.up : .down).weatherColor
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label(l10n.text("chart.heading"), systemImage: "chart.xyaxis.line")
                    .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.6))
                Spacer()
                if let selectedDate, let selected = history.points.min(by: {
                    abs($0.date.timeIntervalSince(selectedDate)) < abs($1.date.timeIntervalSince(selectedDate))
                }) {
                    let time = selected.date.formatted(.dateTime.hour().minute().locale(l10n.locale))
                    Text("\(time) · \(PriceFormat.value(selected.value, locale: l10n.locale)) \(currency)")
                        .font(.caption).monospacedDigit()
                }
            }
            let timeLabel = l10n.text("chart.time")
            let priceLabel = l10n.text("chart.price")
            let segmentLabel = l10n.text("chart.segment")
            Chart {
                ForEach(samples, id: \.index) { sample in
                    LineMark(x: .value(timeLabel, sample.date), y: .value(priceLabel, sample.value), series: .value(segmentLabel, sample.segment))
                        .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 2))
                }
                if let selectedDate {
                    RuleMark(x: .value(l10n.text("chart.selected"), selectedDate)).foregroundStyle(.white.opacity(0.4))
                }
            }
            .chartYScale(domain: range)
            .chartXScale(domain: history.referenceDate.addingTimeInterval(-86_400)...history.referenceDate)
            .chartXSelection(value: $selectedDate)
            .chartLegend(.hidden)
            .chartXAxis { AxisMarks(values: .stride(by: .hour, count: 6)) { _ in
                AxisGridLine().foregroundStyle(.white.opacity(0.07))
                AxisValueLabel(format: .dateTime.hour().locale(l10n.locale)).foregroundStyle(.white.opacity(0.5))
            } }
            .chartYAxis { AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine().foregroundStyle(.white.opacity(0.07))
                AxisValueLabel {
                    if let number = value.as(Double.self) { Text(PriceFormat.value(Decimal(number), locale: l10n.locale)) }
                }.foregroundStyle(.white.opacity(0.5))
            } }
            .frame(height: 180)
            .accessibilityLabel(l10n.text("chart.accessibility"))
        }
    }
}
