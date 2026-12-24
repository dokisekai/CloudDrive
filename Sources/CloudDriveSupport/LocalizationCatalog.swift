import Foundation

/// A persisted BCP-47 language identifier; new languages are discovered from the
/// resource bundle, not declared as enum cases.
public struct AppLanguage: RawRepresentable, Hashable, Identifiable, Sendable, CaseIterable {
    public let rawValue: String

    public init?(rawValue: String) {
        let normalized = rawValue.replacingOccurrences(of: "_", with: "-")
        // Persist canonical BCP-47-style identifiers, including legacy aliases
        // (iw→he, in→id, no→nb), rather than treating case as a new language.
        func validIdentifier(_ value: String) -> Bool {
            !value.isEmpty && !value.split(separator: "-", omittingEmptySubsequences: false).contains(where: \.isEmpty) &&
            value.unicodeScalars.allSatisfy { scalar in
                let v = scalar.value
                return (65...90).contains(v) || (97...122).contains(v) || (48...57).contains(v) || v == 45
            }
        }
        guard validIdentifier(normalized) else { return nil }
        let canonical = Locale.canonicalLanguageIdentifier(from: normalized)
        guard validIdentifier(canonical) else { return nil }
        self.rawValue = canonical
    }

    public var id: String { rawValue }
    public var locale: Locale { Locale(identifier: rawValue) }
    public var isRightToLeft: Bool { Locale.Language(identifier: rawValue).characterDirection == .rightToLeft }

    public static let system = AppLanguage(rawValue: "system")!
    public static let english = AppLanguage(rawValue: "en")!
    // Compatibility for previously saved settings and translations of historic diagnostics.
    public static let chinese = AppLanguage(rawValue: "zh-Hans")!
    public static var allCases: [AppLanguage] { [.system] + LocalizationCatalog.shared.availableLanguages }

    /// Resolve an explicit preference only within the requested language family.
    /// Returning nil lets the system preference list try another language first.
    public static func matchingLanguage(_ preference: String, available: [AppLanguage]) -> AppLanguage? {
        guard let requested = AppLanguage(rawValue: preference), requested != .system else { return nil }
        let available = available.filter { $0 != .system }
        if let exact = available.first(where: { $0.rawValue.caseInsensitiveCompare(requested.rawValue) == .orderedSame }) { return exact }
        guard let base = requested.rawValue.lowercased().split(separator: "-").first else { return nil }
        let candidates = available.filter { $0.rawValue.lowercased().split(separator: "-").first == base }
        guard !candidates.isEmpty else { return nil }
        let preferred = Bundle.preferredLocalizations(from: candidates.map(\.rawValue), forPreferences: [requested.rawValue])
        return preferred.first.flatMap { first in candidates.first { $0.rawValue.caseInsensitiveCompare(first) == .orderedSame } }
    }

    public static func effectiveSystemLanguage(_ preferences: [String], available: [AppLanguage]) -> AppLanguage {
        let available = available.filter { $0 != .system }
        let fallback = available.first(where: { $0.rawValue.lowercased() == "en" }) ?? available.first ?? .english
        for preference in preferences {
            if let match = matchingLanguage(preference, available: available) { return match }
        }
        return fallback
    }
}

/// Shared Foundation-only resource lookup, usable in the app and extensions.
/// English is the diagnostic and missing-translation fallback.
public final class LocalizationCatalog: @unchecked Sendable {
    public static let shared = LocalizationCatalog(bundle: defaultBundle)
    private static var defaultBundle: Bundle {
        #if SWIFT_PACKAGE
        return .module
        #else
        return .main
        #endif
    }
    private let bundles: [String: Bundle]
    public let availableLanguages: [AppLanguage]

    public init(bundle: Bundle) {
        var found: [String: Bundle] = [:]
        for language in bundle.localizations where language != "Base" && language != "system" {
            guard let url = bundle.resourceURL?.appendingPathComponent("\(language).lproj", isDirectory: true),
                  FileManager.default.fileExists(atPath: url.appendingPathComponent("Localizable.strings").path),
                  let localization = Bundle(url: url),
                  let identifier = AppLanguage(rawValue: language) else { continue }
            found[identifier.rawValue] = localization
        }
        bundles = found
        availableLanguages = found.keys.compactMap(AppLanguage.init(rawValue:)).sorted {
            if $0 == .english { return $1 != .english }
            if $1 == .english { return false }
            return $0.rawValue < $1.rawValue
        }
    }

    public func integer(_ value: Int, language: AppLanguage) -> String {
        value.formatted(.number.locale(language.locale))
    }
    public func decimal(_ value: Double, digits: Int, language: AppLanguage) -> String {
        value.formatted(.number.precision(.fractionLength(digits)).locale(language.locale))
    }
    public func percent(_ fraction: Double, digits: Int, language: AppLanguage) -> String {
        fraction.formatted(.percent.precision(.fractionLength(digits)).locale(language.locale))
    }
    public func dateTime(_ value: Date, language: AppLanguage, includeTime: Bool = true) -> String {
        formattedDate(value, language: language, dateStyle: .medium, timeStyle: includeTime ? .medium : .none)
    }
    public func formattedDate(_ value: Date, language: AppLanguage, dateStyle: DateFormatter.Style, timeStyle: DateFormatter.Style) -> String {
        let formatter = DateFormatter()
        formatter.locale = language.locale
        formatter.dateStyle = dateStyle
        formatter.timeStyle = timeStyle
        return formatter.string(from: value)
    }
    public func fileSize(_ value: Int64, language: AppLanguage, allowedUnits: ByteCountFormatStyle.Units = .all) -> String {
        value.formatted(.byteCount(style: .file, allowedUnits: allowedUnits, spellsOutZero: false, includesActualByteCount: false).locale(language.locale))
    }
    public func time(_ value: Date, language: AppLanguage) -> String {
        let formatter = DateFormatter()
        formatter.locale = language.locale
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        return formatter.string(from: value)
    }

    /// Display arbitrary names within a confirmation without permitting embedded bidi
    /// overrides to conceal their identity. Only the presentation is escaped.
    public static func isolatedConfirmationName(_ value: String) -> String {
        var escaped = ""
        for scalar in value.unicodeScalars {
            let code = scalar.value
            if (0x202A...0x202E).contains(code) || (0x2066...0x2069).contains(code) || code == 0x200E || code == 0x200F || code == 0x061C {
                escaped += String(format: "\\u{%04X}", code)
            } else { escaped.unicodeScalars.append(scalar) }
        }
        return "\u{2068}" + escaped + "\u{2069}"
    }

    public func systemLanguage(_ preferences: [String] = Locale.preferredLanguages) -> AppLanguage {
        AppLanguage.effectiveSystemLanguage(preferences, available: availableLanguages)
    }

    public func text(_ key: String, language: AppLanguage, arguments: [CVarArg] = []) -> String {
        let actual = language == .system ? systemLanguage() : (bundles[language.rawValue] != nil ? language :
            (AppLanguage.matchingLanguage(language.rawValue, available: availableLanguages) ?? .english))
        let missing = "__CLOUDDRIVE_MISSING_TRANSLATION__"
        func lookup(_ value: AppLanguage) -> String? {
            guard let localizedBundle = bundles[value.rawValue] else { return nil }
            let result = localizedBundle.localizedString(forKey: key, value: missing, table: "Localizable")
            return result == missing || result.isEmpty ? nil : result
        }
        let format = lookup(actual) ?? lookup(.english) ?? key
        // Avoid interpreting an untranslated key as a format string.
        guard format != key, !arguments.isEmpty else { return format }
        return String(format: format, locale: Locale(identifier: actual.rawValue), arguments: arguments)
    }
}
