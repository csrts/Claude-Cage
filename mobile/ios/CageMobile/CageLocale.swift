import Foundation

enum CageLocale {
    /// The web workspace picks its language from the user agent: Chinese stays the
    /// default contract ("CageMobile/1"); any other resolved app language asks for English.
    static var userAgentApplicationName: String {
        let language = Bundle.main.preferredLocalizations.first ?? "zh-Hans"
        return language.lowercased().hasPrefix("zh") ? "CageMobile/1" : "CageMobile/1 CageLocale/en"
    }

    /// Simulator-only screenshot hook: CAGE_TEST_ARGS="-lang-en" / "-lang-zh" / "-lang-system".
    /// AppleLanguages is read at process start, so the change applies from the next launch.
    static func applyTestOverrides() {
        #if targetEnvironment(simulator)
        let args = (ProcessInfo.processInfo.environment["CAGE_TEST_ARGS"] ?? "").split(separator: " ")
        if args.contains("-lang-en") {UserDefaults.standard.set(["en"], forKey: "AppleLanguages")}
        else if args.contains("-lang-zh") {UserDefaults.standard.set(["zh-Hans"], forKey: "AppleLanguages")}
        else if args.contains("-lang-system") {UserDefaults.standard.removeObject(forKey: "AppleLanguages")}
        #endif
    }
}
