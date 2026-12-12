import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var prices: PriceStore
    @Environment(\.translations) private var l10n
    @State private var selection: UUID?
    @State private var pendingSelection: UUID?
    @State private var showingEditor = false
    @State private var editingPair: TrackedPair?
    @State private var search = ""

    private var selectedPair: TrackedPair? {
        prices.settings.pairs.first { $0.id == selection } ?? prices.settings.pairs.first
    }

    private var filteredPairs: [TrackedPair] {
        prices.settings.pairs.filter { search.isEmpty || $0.symbol.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(l10n.text("sidebar.quotes")).font(.title2.bold())
                        Text("Kraken · Yahoo").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(action: addPair) { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .disabled(!prices.isReady)
                    .help(l10n.text("action.addPair"))
                    .accessibilityLabel(l10n.text("action.addPair"))
                }
                .padding(.horizontal, 18)
                .padding(.top, 28)
                .padding(.bottom, 18)

                List(selection: $selection) {
                    ForEach(filteredPairs) { pair in
                        sidebarRow(pair)
                            .tag(pair.id)
                            .contextMenu {
                                Button(l10n.text("action.edit")) { edit(pair) }
                                Button(l10n.text("action.moveUp")) { move(pair, offset: -1) }
                                    .disabled(prices.settings.pairs.first?.id == pair.id)
                                Button(l10n.text("action.moveDown")) { move(pair, offset: 1) }
                                    .disabled(prices.settings.pairs.last?.id == pair.id)
                                Divider()
                                Button(l10n.text("action.delete"), role: .destructive) {
                                    if let index = prices.settings.pairs.firstIndex(of: pair) {
                                        prices.deletePairs(at: IndexSet(integer: index))
                                    }
                                }
                            }
                    }
                    .onMove { source, destination in
                        if search.isEmpty { prices.movePairs(from: source, to: destination) }
                    }
                }
                .listStyle(.sidebar)
                .searchable(text: $search, placement: .sidebar, prompt: l10n.text("sidebar.search"))

                HStack {
                    SettingsLink {
                        Image(systemName: "slider.horizontal.3")
                        Text(l10n.text("settings.title"))
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                    Text("\(prices.settings.pairs.count)").foregroundStyle(.secondary)
                }
                .font(.caption)
                .padding(18)
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 300)
        } detail: {
            ZStack {
                MarketBackdrop()
                if !prices.isReady && prices.storageError == nil {
                    ProgressView()
                } else if !prices.isReady {
                    ContentUnavailableView {
                        Label(l10n.text("error.storageUnavailable"), systemImage: "externaldrive.badge.exclamationmark")
                    } description: {
                        Text(prices.storageError?.text(in: l10n) ?? l10n.text("error.cacheUnavailable"))
                    } actions: {
                        Button(l10n.text("action.retry")) { prices.retryStorage() }
                    }
                } else if let pair = selectedPair {
                    PairDetailView(pair: pair, edit: { edit(pair) })
                        .id(pair.id)
                } else {
                    ContentUnavailableView {
                        Label(l10n.text("sidebar.emptyTitle"), systemImage: "chart.xyaxis.line")
                    } description: {
                        Text(l10n.text("sidebar.emptyHint"))
                    } actions: {
                        Button(l10n.text("action.addQuote"), action: addPair)
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
        .frame(minWidth: 820, minHeight: 640)
        .sheet(isPresented: $showingEditor) {
            PairEditorView(pair: editingPair)
                .environmentObject(prices)
        }
        .onOpenURL { url in
            guard url.scheme == "cryptopairsmac", url.host == "pair", let id = UUID(uuidString: url.lastPathComponent),
                  !prices.isReady || prices.settings.pairs.contains(where: { $0.id == id }) else { return }
            search = ""
            if prices.isReady { selection = id }
            else { pendingSelection = id }
        }
        .onChange(of: prices.isReady) { _, ready in
            guard ready, let pendingSelection else { return }
            if prices.settings.pairs.contains(where: { $0.id == pendingSelection }) { selection = pendingSelection }
            self.pendingSelection = nil
        }
        .onChange(of: prices.settings.pairs, initial: true) { _, pairs in
            if !pairs.contains(where: { $0.id == selection }) { selection = pairs.first?.id }
        }
        .alert(l10n.text("error.saveFailed"), isPresented: Binding(
            get: { prices.isReady && prices.storageError != nil }, set: { _ in }
        )) {
            Button(l10n.text("action.retry")) { prices.retryStorage() }
        } message: { Text(prices.storageError?.text(in: l10n) ?? "") }
    }

    private func sidebarRow(_ pair: TrackedPair) -> some View {
        let quote = prices.cache.quotes[pair.id.uuidString]
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(pair.base).font(.headline)
                Spacer()
                if let quote {
                    Image(systemName: quote.movement.symbol)
                        .foregroundStyle(quote.movement.weatherColor)
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(pair.quote).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(quote.map { PriceFormat.value($0.value, locale: l10n.locale) } ?? "—")
                    .font(.system(.body, design: .rounded).weight(.medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            if prices.cache.errors[pair.id.uuidString] != nil {
                Label(quote == nil ? l10n.text("quote.unavailable") : l10n.text("quote.cached"), systemImage: "exclamationmark.circle")
                    .font(.caption2).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }

    private func edit(_ pair: TrackedPair) {
        editingPair = pair
        showingEditor = true
    }

    private func addPair() {
        editingPair = nil
        showingEditor = true
    }

    private func move(_ pair: TrackedPair, offset: Int) {
        guard let index = prices.settings.pairs.firstIndex(of: pair) else { return }
        prices.movePairs(from: IndexSet(integer: index), to: offset < 0 ? index - 1 : index + 2)
    }
}
