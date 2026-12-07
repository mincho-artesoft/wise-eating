import Foundation
import os

nonisolated enum AppLanguage {
    static let preferenceKey = "ayura.interfaceLanguage"
    static let supported = Bundle.main.localizations.filter { $0 != "Base" }.sorted {
        name(for: $0).localizedCaseInsensitiveCompare(name(for: $1)) == .orderedAscending
    }

    static func name(for identifier: String) -> String {
        let locale = Locale(identifier: identifier)
        return locale.localizedString(forIdentifier: identifier) ?? identifier
    }

    static func identifier(for preference: String) -> String {
        if supported.contains(preference) { return preference }
        return Bundle.main.preferredLocalizations.first ?? "en"
    }

    private static let selected = OSAllocatedUnfairLock(
        initialState: identifier(for: UserDefaults.standard.string(forKey: preferenceKey) ?? "")
    )

    static var current: String { selected.withLock { $0 } }

    static var formattingLocale: Locale {
        let preference = UserDefaults.standard.string(forKey: preferenceKey) ?? ""
        return preference.isEmpty ? .autoupdatingCurrent : Locale(identifier: current)
    }

    static func apply(_ preference: String) {
        let identifier = identifier(for: preference)
        selected.withLock { $0 = identifier }
    }

    static let strings = LanguageResource<Bundle> { language in
        Bundle.main.url(forResource: language, withExtension: "lproj").flatMap(Bundle.init(url:)) ?? .main
    }
}

/// Load each catalog lazily, retaining only the current language.
nonisolated final class LanguageResource<Value: Sendable>: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (language: "", value: Optional<Value>.none))
    private let load: @Sendable (String) -> Value

    init(_ load: @escaping @Sendable (String) -> Value) {
        self.load = load
    }

    var value: Value {
        get {
            let language = AppLanguage.current
            return state.withLock { entry in
                if entry.language == language, let cached = entry.value { return cached }
                let loaded = load(language)
                entry = (language, loaded)
                return loaded
            }
        }
        set {
            let language = AppLanguage.current
            state.withLock { $0 = (language, newValue) }
        }
    }
}

extension String {
    nonisolated init(localized key: String.LocalizationValue) {
        self.init(localized: key, bundle: AppLanguage.strings.value,
                  locale: Locale(identifier: AppLanguage.current))
    }
}

nonisolated func NSLocalizedString(_ key: String, comment: String) -> String {
    Foundation.NSLocalizedString(key, bundle: AppLanguage.strings.value, comment: comment)
}
