import SwiftUI

struct PairEditorView: View {
    @EnvironmentObject private var prices: PriceStore
    @Environment(\.translations) private var l10n
    @Environment(\.dismiss) private var dismiss
    @State private var base: String
    @State private var quote: String
    @State private var isETF: Bool
    @State private var error: LocalizedMessage?
    @State private var pickingBase = false
    @State private var pickingQuote = false
    private let id: UUID
    private let isNew: Bool

    init(pair: TrackedPair?) {
        id = pair?.id ?? UUID()
        isNew = pair == nil
        _base = State(initialValue: pair?.isYahooMarket == true ? "ETH" : pair?.base ?? "ETH")
        _quote = State(initialValue: pair?.isYahooMarket == true ? "USD" : pair?.quote ?? "USD")
        _isETF = State(initialValue: pair?.isYahooMarket ?? false)
    }

    private var draft: TrackedPair {
        isETF ? TrackedPair(id: id, base: "VWCE", quote: "EUR", source: .yahooMarket)
              : TrackedPair(id: id, base: base, quote: quote)
    }

    private var validationMessage: LocalizedMessage? {
        if let error { return error }
        if !isETF, prices.catalog == nil, let catalogError = prices.catalogError { return catalogError }
        return prices.validationMessage(for: draft)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text(isNew ? l10n.text("editor.new") : l10n.text("editor.edit")).font(.title2.bold())
            Picker(l10n.text("editor.type"), selection: $isETF) {
                Text(l10n.text("market.crypto")).tag(false)
                Text("ETF · VWCE").tag(true)
            }
            .pickerStyle(.segmented)
            Text(draft.symbol).font(.system(size: 34, weight: .medium, design: .rounded))
                .frame(maxWidth: .infinity)
            if isETF {
                Text(l10n.text("editor.etfDescription"))
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    VStack(alignment: .leading) {
                        Text(l10n.text("editor.base")).font(.caption).foregroundStyle(.secondary)
                        Button(base) { pickingBase = true }.frame(maxWidth: .infinity, alignment: .leading)
                            .popover(isPresented: $pickingBase) {
                                CurrencyPicker(assets: prices.catalog?.assets ?? [], selection: $base)
                            }
                    }
                    Button { swap(&base, &quote) } label: { Image(systemName: "arrow.left.arrow.right") }
                        .help(l10n.text("editor.swap"))
                    VStack(alignment: .leading) {
                        Text(l10n.text("editor.quote")).font(.caption).foregroundStyle(.secondary)
                        Button(quote) { pickingQuote = true }.frame(maxWidth: .infinity, alignment: .leading)
                            .popover(isPresented: $pickingQuote) {
                                CurrencyPicker(assets: prices.catalog?.assets ?? [], selection: $quote)
                            }
                    }
                }
                .controlSize(.large)
                Text(l10n.text("editor.routes"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !isETF, prices.catalog == nil, prices.isRefreshing {
                ProgressView(l10n.text("editor.loadingCatalog")).controlSize(.small)
            } else if let message = validationMessage {
                Label(message.text(in: l10n), systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    .font(.callout)
            }
            HStack {
                Button(l10n.text("action.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                if !isETF, prices.catalog == nil {
                    Button(l10n.text("editor.loadCatalog")) { Task { await prices.prepareCatalog() } }
                        .disabled(prices.isRefreshing)
                }
                Spacer()
                Button(l10n.text("action.save")) {
                    if let message = prices.savePair(draft) { error = message }
                    else { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(prices.validationMessage(for: draft) != nil)
            }
        }
        .padding(28)
        .frame(width: 440)
        .task(id: isETF) {
            if !isETF { await prices.prepareCatalog() }
        }
    }
}

private struct CurrencyPicker: View {
    @Environment(\.translations) private var l10n
    @Environment(\.dismiss) private var dismiss
    let assets: [String]
    @Binding var selection: String
    @State private var search = ""
    @State private var picked: String?

    private var results: [String] {
        let common = ["BTC", "ETH", "NEAR", "SOL", "USD", "EUR", "USDT", "USDC"]
        let matching = search.isEmpty ? assets : assets.filter { $0.localizedCaseInsensitiveContains(search) }
        let popular = Set(common)
        return common.filter { matching.contains($0) } + matching.filter { !popular.contains($0) }
    }

    var body: some View {
        let visible = results
        VStack(spacing: 0) {
            TextField(l10n.text("editor.searchCurrency"), text: $search)
                .textFieldStyle(.roundedBorder).padding(12)
            List(visible, id: \.self, selection: $picked) { asset in
                HStack {
                    Text(asset)
                    Spacer()
                    if asset == selection { Image(systemName: "checkmark") }
                }
                .contentShape(Rectangle())
                .tag(asset)
            }
            .onChange(of: picked) { _, asset in
                guard let asset else { return }
                selection = asset
                dismiss()
            }
            .overlay { if visible.isEmpty { Text(l10n.text("editor.noResults")).foregroundStyle(.secondary) } }
        }
        .frame(width: 250, height: 330)
    }
}
