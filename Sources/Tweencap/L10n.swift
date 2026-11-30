import Foundation

/// UI language: Korean when the user's first preferred language is Korean, English otherwise.
/// Follows the AppleLanguages setting, so `-AppleLanguages '(en)'` on the command line switches it for a test run.
enum L10n {
    static let korean: Bool = Locale.preferredLanguages.first?.lowercased().hasPrefix("ko") ?? false
}

/// Picks the English or Korean text for the current UI language.
@inline(__always) func loc(_ en: String, _ ko: String) -> String { L10n.korean ? ko : en }
