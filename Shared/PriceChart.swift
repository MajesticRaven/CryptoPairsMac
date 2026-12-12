import SwiftUI

extension PriceMovement {
    func color(in scheme: ColorScheme) -> Color {
        switch self {
        case .up:
            scheme == .dark ? .green : Color(red: 0.06, green: 0.43, blue: 0.25)
        case .down:
            scheme == .dark ? .red : Color(red: 0.76, green: 0.12, blue: 0.18)
        case .unchanged, .unknown:
            .primary
        }
    }
}

struct PriceHistory {
    let points: [HistoryPoint]
    let referenceDate: Date
    let isComplete: Bool
    let minimum: Decimal?
    let maximum: Decimal?

    init(points: [HistoryPoint], quote: Quote?, now: Date = Date()) {
        referenceDate = now
        let start = now.addingTimeInterval(-86_400)
        var samples = points.filter { $0.date <= now && !$0.value.isNaN && $0.value > 0 }
        if zip(samples, samples.dropFirst()).contains(where: { $0.date > $1.date }) {
            samples.sort { $0.date < $1.date }
        }
        if let quote, !quote.value.isNaN, quote.value > 0, let last = samples.last, quote.receivedAt > last.date,
           quote.receivedAt.timeIntervalSince(last.date) <= MarketHistory.candleInterval, quote.receivedAt <= now {
            samples.append(HistoryPoint(date: quote.receivedAt, value: quote.value))
        }
        let preceding = samples.last { $0.date <= start }
        var visible = samples.filter { $0.date >= start }
        var coversStart = visible.first?.date == start
        if let preceding, let first = visible.first, preceding.date < start, first.date > start,
           first.date.timeIntervalSince(preceding.date) <= MarketHistory.candleInterval {
            let elapsed = start.timeIntervalSince(preceding.date)
            let duration = first.date.timeIntervalSince(preceding.date)
            let value = preceding.value + (first.value - preceding.value) * Decimal(elapsed / duration)
            visible.insert(HistoryPoint(date: start, value: value), at: 0)
            coversStart = true
        }
        let coversEnd = visible.last.map { now.timeIntervalSince($0.date) <= MarketHistory.candleInterval } ?? false
        let hasGap = zip(visible, visible.dropFirst()).contains { earlier, later in
            later.date.timeIntervalSince(earlier.date) > MarketHistory.candleInterval
        }
        isComplete = coversStart && coversEnd && !hasGap
        self.points = visible
        minimum = visible.lazy.map(\.value).min()
        maximum = visible.lazy.map(\.value).max()
    }

    var isPositive: Bool {
        guard let first = points.first, let last = points.last else { return true }
        return last.value >= first.value
    }

    var changePercent: Decimal? {
        guard isComplete, points.count > 1,
              let first = points.first, let last = points.last, first.value > 0 else { return nil }
        return (last.value / first.value - 1) * 100
    }

    func changeText(locale: Locale) -> String? {
        changePercent.map {
            ($0 / 100).formatted(.percent.locale(locale)
                .precision(.fractionLength(0...2)).sign(strategy: .always()))
        }
    }

    var cacheExpirationDates: [Date] {
        guard points.count > 1, let last = points.last else { return [] }
        let chartExpiration = last.date.addingTimeInterval(86_401)
        guard isComplete else { return [chartExpiration] }
        return [last.date.addingTimeInterval(MarketHistory.candleInterval + 1), chartExpiration]
    }
}

struct PriceSparkline: View {
    @Environment(\.colorScheme) private var colorScheme
    let history: PriceHistory

    private var color: Color {
        (history.isPositive ? PriceMovement.up : .down).color(in: colorScheme)
    }

    var body: some View {
        GeometryReader { geometry in
            let points = history.points
            if points.count > 1, let low = history.minimum, let high = history.maximum {
                Path { path in
                    let start = history.referenceDate.addingTimeInterval(-86_400)
                    let spread = NSDecimalNumber(decimal: high - low).doubleValue
                    for (index, point) in points.enumerated() {
                        let x = point.date.timeIntervalSince(start) / 86_400
                        let fraction = spread == 0 ? 0.5 : NSDecimalNumber(decimal: point.value - low).doubleValue / spread
                        let position = CGPoint(
                            x: min(1, max(0, x)) * geometry.size.width,
                            y: 2 + (1 - fraction) * max(0, geometry.size.height - 4)
                        )
                        if index == 0 || point.date.timeIntervalSince(points[index - 1].date) > MarketHistory.candleInterval { path.move(to: position) }
                        else { path.addLine(to: position) }
                    }
                }
                .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }
        .accessibilityHidden(true)
    }
}

extension PriceMovement {
    var weatherColor: Color {
        switch self {
        case .up: Color(red: 0.45, green: 0.95, blue: 0.77)
        case .down: Color(red: 1, green: 0.48, blue: 0.52)
        case .unchanged, .unknown: .white
        }
    }

    var symbol: String {
        switch self {
        case .up: "arrow.up.right"
        case .down: "arrow.down.right"
        case .unchanged: "equal"
        case .unknown: "minus"
        }
    }
}

struct MarketBackdrop: View {
    var body: some View {
        LinearGradient(
            colors: [Color(red: 0.08, green: 0.25, blue: 0.37), Color(red: 0.06, green: 0.15, blue: 0.26), Color(red: 0.04, green: 0.10, blue: 0.18)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        .overlay {
            RadialGradient(colors: [.teal.opacity(0.18), .clear], center: .topTrailing, startRadius: 0, endRadius: 550)
        }
        .ignoresSafeArea()
    }
}

struct WeatherPanel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 20))
            .overlay {
                RoundedRectangle(cornerRadius: 20).strokeBorder(.white.opacity(0.10), lineWidth: 0.5)
            }
    }
}
