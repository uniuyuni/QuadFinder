import Foundation

enum AppLanguage: String, CaseIterable, Sendable {
    case japanese = "ja"
    case english = "en"

    static func resolve(preferredLanguages: [String] = Locale.preferredLanguages) -> AppLanguage {
        guard let identifier = preferredLanguages.first else { return .english }
        return Locale(identifier: identifier).language.languageCode?.identifier == "ja" ? .japanese : .english
    }
}

enum L10n {
    static var language: AppLanguage { AppLanguage.resolve() }

    /// SwiftPM executables use `Bundle.module`, while the signed `.app`
    /// package keeps the generated resource bundle in Contents/Resources so
    /// it remains a valid macOS bundle. Prefer that packaged location.
    static let resources: Bundle = {
        if let url = Bundle.main.resourceURL?.appendingPathComponent("QuadFinder_QuadFinder.bundle"),
           let bundle = Bundle(url: url) {
            return bundle
        }
        // Never fall through to Bundle.module from an app: its accessor then looks in the
        // build machine's .build folder and stops the app with fatalError when that is gone.
        // Without the bundle the app still runs, showing the Japanese source strings.
        if Bundle.main.bundleURL.pathExtension == "app" { return Bundle.main }
        return Bundle.module
    }()

    static func tr(_ key: String, language: AppLanguage? = nil) -> String {
        let selected = language ?? self.language
        guard let path = resources.path(forResource: selected.rawValue, ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            return key
        }
        return bundle.localizedString(forKey: key, value: key, table: nil)
    }

    static func format(_ key: String, _ arguments: CVarArg..., language: AppLanguage? = nil) -> String {
        String(format: tr(key, language: language), locale: Locale.current, arguments: arguments)
    }
}
