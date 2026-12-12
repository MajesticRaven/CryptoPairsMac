import Foundation
import SwiftUI

enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case english = "en"
    case russian = "ru"

    var id: String { rawValue }
    var locale: Locale { Locale(identifier: self == .english ? "en_US" : "ru_RU") }

    var name: String {
        switch self {
        case .english: "English"
        case .russian: "Русский"
        }
    }

    var dateStyle: Date.FormatStyle {
        .init(locale: locale)
            .day(.twoDigits).month(.twoDigits).year(.twoDigits)
            .hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits)
    }
}

struct Translations: Sendable {
    let language: AppLanguage
    private let bundle: Bundle
    private let englishBundle: Bundle

    init(_ language: AppLanguage = .english, bundle: Bundle = .main) {
        self.language = language
        englishBundle = bundle.url(forResource: "en", withExtension: "lproj").flatMap(Bundle.init(url:)) ?? bundle
        self.bundle = bundle.url(forResource: language.rawValue, withExtension: "lproj")
            .flatMap(Bundle.init(url:)) ?? englishBundle
    }

    var locale: Locale { language.locale }

    func text(_ key: String, _ arguments: CVarArg...) -> String {
        text(key, arguments: arguments)
    }

    func text(_ key: String, arguments: [CVarArg]) -> String {
        let fallback = englishBundle.localizedString(forKey: key, value: nil, table: "Translations")
        let format = bundle.localizedString(forKey: key, value: fallback, table: "Translations")
        return arguments.isEmpty ? format : String(format: format, locale: locale, arguments: arguments)
    }
}

private struct TranslationsKey: EnvironmentKey {
    static let defaultValue = Translations()
}

extension EnvironmentValues {
    var translations: Translations {
        get { self[TranslationsKey.self] }
        set { self[TranslationsKey.self] = newValue }
    }
}

// Persist the key and its inputs so cached messages follow the current language.
struct LocalizedMessage: Codable, Equatable, Sendable {
    enum Argument: Codable, Equatable, Sendable {
        case text(String)
        case date(Date)
        case message(LocalizedMessage)
    }

    let key: String
    let arguments: [Argument]

    init(_ key: String, _ arguments: Argument...) {
        self.key = key
        self.arguments = arguments
    }

    init(from decoder: Decoder) throws {
        if (try? decoder.singleValueContainer().decode(String.self)) != nil {
            // Older caches saved already-rendered messages. Keep the warning state.
            self.init("error.previousUpdate")
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(key: try container.decode(String.self, forKey: .key),
                  arguments: try container.decode([Argument].self, forKey: .arguments))
    }

    private init(key: String, arguments: [Argument]) {
        self.key = key
        self.arguments = arguments
    }

    func text(in translations: Translations) -> String {
        let values: [CVarArg] = arguments.map {
            switch $0 {
            case .text(let text): text
            case .date(let date): date.formatted(translations.language.dateStyle)
            case .message(let message): message.text(in: translations)
            }
        }
        return translations.text(key, arguments: values)
    }
}
