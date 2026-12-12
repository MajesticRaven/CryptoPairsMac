import AppIntents
import WidgetKit

private struct WidgetActionError: LocalizedError {
    let errorDescription: String?

    init(_ error: Error) {
        errorDescription = PriceError.message(for: error).text(in: Translations(SharedStore.preferredLanguage))
    }
}

private func updateWidget(_ operation: (SharedStore) async throws -> Void) async throws {
    do {
        try await operation(SharedStore())
        WidgetCenter.shared.reloadTimelines(ofKind: AppIdentity.widgetKind)
    } catch is CancellationError {
        throw CancellationError()
    } catch {
        throw WidgetActionError(error)
    }
}

struct RefreshPricesIntent: AppIntent {
    static let title = LocalizedStringResource("action.refresh", defaultValue: "Refresh prices", table: "Translations")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult {
        try await updateWidget { store in
            try await PriceRefresh(store: store).refresh(.widget)
        }
        return .result()
    }
}

struct ChangeWidgetPageIntent: AppIntent {
    static let title = LocalizedStringResource("intent.changePage", defaultValue: "Change page", table: "Translations")
    static let openAppWhenRun = false

    @Parameter(title: LocalizedStringResource("intent.direction", defaultValue: "Direction", table: "Translations"))
    var delta: Int

    @Parameter(title: LocalizedStringResource("intent.rowsPerPage", defaultValue: "Pairs per page", table: "Translations"))
    var rowsPerPage: Int

    init() {
        delta = 1
        rowsPerPage = WidgetPageSize.medium.rawValue
    }

    init(delta: Int, size: WidgetPageSize) {
        self.delta = delta
        rowsPerPage = size.rawValue
    }

    func perform() async throws -> some IntentResult {
        let size = WidgetPageSize(rawValue: rowsPerPage) ?? .medium
        try await updateWidget { store in
            try store.movePage(delta: delta, size: size)
        }
        return .result()
    }
}
