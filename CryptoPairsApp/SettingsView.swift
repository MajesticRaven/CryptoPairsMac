import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var prices: PriceStore
    @Environment(\.translations) private var l10n
    @State private var customInterval = "10"
    @State private var error: LocalizedMessage?
    @State private var languageError: LocalizedMessage?

    var body: some View {
        Form {
            Section(l10n.text("settings.general")) {
                Picker(l10n.text("settings.language"), selection: Binding(
                    get: { prices.settings.language },
                    set: { languageError = prices.setLanguage($0) }
                )) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(verbatim: language.name).tag(language)
                    }
                }
                if let languageError { Text(languageError.text(in: l10n)).foregroundStyle(.red) }
            }
            Section(l10n.text("settings.refresh")) {
                Picker(l10n.text("settings.interval"), selection: Binding(get: { prices.settings.refreshInterval }, set: { save($0) })) {
                    Text(l10n.text("settings.manual")).tag(0)
                    ForEach([5, 10, 15, 30, 60], id: \.self) { value in
                        Text(intervalText(value)).tag(value).disabled(value < prices.minimumInterval)
                    }
                    if ![0, 5, 10, 15, 30, 60].contains(prices.settings.refreshInterval) {
                        Text(intervalText(prices.settings.refreshInterval)).tag(prices.settings.refreshInterval)
                    }
                }
                HStack {
                    TextField(l10n.text("settings.customInterval"), text: $customInterval)
                    Button(l10n.text("action.apply")) {
                        if let value = Int(customInterval) { save(value) }
                    }
                    .disabled(Int(customInterval) == nil)
                }
                LabeledContent(l10n.text("settings.minimumInterval"), value: intervalText(prices.minimumInterval))
                LabeledContent(l10n.text("settings.effectiveInterval"), value: intervalText(prices.effectiveInterval))
                if prices.isLowPowerMode {
                    Label(l10n.text("settings.lowPower"), systemImage: "battery.25percent")
                }
                Text(l10n.text("settings.refreshHint"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(l10n.text("settings.widget")) {
                Text(l10n.text("widget.desktopHint"))
                LabeledContent(l10n.text("widget.medium"), value: l10n.text("widget.mediumHint"))
                LabeledContent(l10n.text("widget.large"), value: l10n.text("widget.largeHint"))
                Text(l10n.text("widget.controlsHint"))
                    .font(.caption).foregroundStyle(.secondary)
                Text(l10n.text("widget.dataHint"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(l10n.text("settings.sources")) {
                LabeledContent(l10n.text("market.crypto"), value: l10n.text("settings.krakenSource"))
                LabeledContent("VWCE/EUR", value: l10n.text("settings.yahooSource"))
                Text(l10n.text("settings.sourceHint"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error { Text(error.text(in: l10n)).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .frame(width: 530, height: 650)
        .disabled(!prices.isReady)
        .onChange(of: prices.settings.refreshInterval, initial: true) { _, interval in
            customInterval = String(max(prices.minimumInterval, interval))
        }
    }

    private func save(_ value: Int) {
        error = prices.setRefreshInterval(value)
    }

    private func intervalText(_ seconds: Int) -> String {
        guard seconds > 0 else { return l10n.text("settings.manual") }
        return Duration.seconds(seconds).formatted(.units(allowed: [.seconds], width: .wide).locale(l10n.locale))
    }
}
