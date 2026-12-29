// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import CryptoKit
import Observation

public enum AppPreferences {
    public static func preferencesSuite(environment: [String: String], dataDirectory: URL) -> String? {
        guard environment["CODING_REWIND_QA"] == "1" else { return nil }
        if let suite = environment["CODING_REWIND_SHORTCUTS_SUITE"],
           suite.hasPrefix("dev.codingrewind.qa."),
           suite.count > 20 {
            return suite
        }
        let digest = SHA256.hash(data: Data(dataDirectory.standardizedFileURL.path.utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(16)
        return "dev.codingrewind.qa.shortcuts.\(digest)"
    }

    public static func userDefaults(environment: [String: String], dataDirectory: URL) -> UserDefaults {
        if let suite = preferencesSuite(environment: environment, dataDirectory: dataDirectory) {
            guard let defaults = UserDefaults(suiteName: suite) else {
                preconditionFailure("Invalid QA preferences suite")
            }
            return defaults
        }
        return .standard
    }
}

public enum SelectionPopupScope: String, CaseIterable, Identifiable, Sendable {
    case recommendedApps
    case allApps

    public var id: Self { self }
}

@MainActor
protocol LanguageConsumer: AnyObject {
    var language: AppLanguage { get set }
}

@MainActor
@Observable
public final class AppAppearancePreferences {
    public private(set) var showsDockIcon: Bool
    public private(set) var showsSelectionPopup: Bool
    public private(set) var selectionPopupScope: SelectionPopupScope
    public private(set) var capturesChatGPTWebBacklink: Bool
    public private(set) var showsRecentTrayClips: Bool
    public private(set) var captureDefaults: CapturePreferences
    public private(set) var languagePreference: AppLanguagePreference
    public private(set) var effectiveLanguage: AppLanguage
    public private(set) var errorMessage: String?
    @ObservationIgnored public var onEffectiveLanguageChange: ((AppLanguage) -> Void)?

    private let defaults: UserDefaults
    private let applyPolicy: (NSApplication.ActivationPolicy) -> Bool
    private let preferredLanguagesProvider: () -> [String]
    private var hasDockPolicyError = false
    @ObservationIgnored private var localeObserver: NSObjectProtocol?

    private static let dockKey = "showsDockIcon"
    private static let recentTrayClipsKey = "showsRecentTrayClips"
    private static let selectionPopupKey = "showsSelectionPopup"
    private static let selectionPopupScopeKey = "selectionPopupScope"
    private static let capturesChatGPTWebBacklinkKey = "capturesChatGPTWebBacklink"
    private static let captureDefaultsKey = "captureDefaults"
    private static let languagePreferenceKey = "languagePreference"

    public init(
        defaults: UserDefaults,
        applyPolicy: @escaping (NSApplication.ActivationPolicy) -> Bool = { policy in
            NSApplication.shared.activationPolicy() == policy || NSApplication.shared.setActivationPolicy(policy)
        },
        preferredLanguagesProvider: @escaping () -> [String] = { Locale.preferredLanguages }
    ) {
        self.defaults = defaults
        self.preferredLanguagesProvider = preferredLanguagesProvider
        self.applyPolicy = applyPolicy
        self.showsDockIcon = defaults.object(forKey: Self.dockKey) as? Bool ?? true
        self.showsSelectionPopup = defaults.object(forKey: Self.selectionPopupKey) as? Bool ?? true
        let rawScope = defaults.string(forKey: Self.selectionPopupScopeKey)
        self.selectionPopupScope = rawScope.flatMap(SelectionPopupScope.init(rawValue:)) ?? .recommendedApps
        self.capturesChatGPTWebBacklink = defaults.object(forKey: Self.capturesChatGPTWebBacklinkKey) as? Bool ?? false
        self.showsRecentTrayClips = defaults.object(forKey: Self.recentTrayClipsKey) as? Bool ?? true
        let capture = defaults.dictionary(forKey: Self.captureDefaultsKey)
        self.captureDefaults = CapturePreferences(
            defaultPlace: (capture?["place"] as? String).flatMap(PlaceRef.init(tag:)),
            defaultTags: capture?["tags"] as? [String] ?? [],
            includeContext: capture?["includeContext"] as? Bool ?? true,
            enrichWithAI: capture?["enrichWithAI"] as? Bool ?? true
        )
        let rawPref = defaults.string(forKey: Self.languagePreferenceKey)
        let pref = rawPref.flatMap(AppLanguagePreference.init(rawValue:)) ?? .system
        self.languagePreference = pref
        self.effectiveLanguage = pref.resolved(preferredLanguages: preferredLanguagesProvider())

        self.localeObserver = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshSystemLanguageIfNeeded()
            }
        }
    }

    isolated deinit {
        if let localeObserver {
            NotificationCenter.default.removeObserver(localeObserver)
        }
    }

    /// A popup may retain the preferences that drive it. Keep the reverse bindings weak.
    func bindLanguage(to consumers: [any LanguageConsumer], didChange: @escaping (AppLanguage) -> Void) {
        let updates = consumers.map { consumer in
            { [weak consumer] (language: AppLanguage) in consumer?.language = language }
        }
        onEffectiveLanguageChange = { language in
            for update in updates { update(language) }
            didChange(language)
        }
    }

    public func apply() {
        setShowsDockIcon(showsDockIcon)
    }

    public func setShowsDockIcon(_ visible: Bool) {
        guard applyPolicy(visible ? .regular : .accessory) else {
            hasDockPolicyError = true
            errorMessage = AppStrings.dockIconError(in: effectiveLanguage)
            return
        }
        showsDockIcon = visible
        defaults.set(visible, forKey: Self.dockKey)
        hasDockPolicyError = false
        errorMessage = nil
    }

    public func setShowsSelectionPopup(_ enabled: Bool) {
        showsSelectionPopup = enabled
        defaults.set(enabled, forKey: Self.selectionPopupKey)
    }

    public func setSelectionPopupScope(_ scope: SelectionPopupScope) {
        selectionPopupScope = scope
        defaults.set(scope.rawValue, forKey: Self.selectionPopupScopeKey)
    }

    public func setCapturesChatGPTWebBacklink(_ enabled: Bool) {
        capturesChatGPTWebBacklink = enabled
        defaults.set(enabled, forKey: Self.capturesChatGPTWebBacklinkKey)
    }

    public func setShowsRecentTrayClips(_ enabled: Bool) {
        showsRecentTrayClips = enabled
        defaults.set(enabled, forKey: Self.recentTrayClipsKey)
    }

    public func setCaptureDefaults(_ preferences: CapturePreferences) {
        captureDefaults = preferences
        var stored: [String: Any] = [
            "tags": preferences.defaultTags,
            "includeContext": preferences.includeContext,
            "enrichWithAI": preferences.enrichWithAI
        ]
        if let place = preferences.defaultPlace {
            stored["place"] = place.tag
        }
        defaults.set(stored, forKey: Self.captureDefaultsKey)
    }

    public func setLanguagePreference(_ preference: AppLanguagePreference) {
        languagePreference = preference
        defaults.set(preference.rawValue, forKey: Self.languagePreferenceKey)
        updateEffectiveLanguage(preference.resolved(preferredLanguages: preferredLanguagesProvider()))
    }

    public func refreshSystemLanguageIfNeeded() {
        guard languagePreference == .system else { return }
        updateEffectiveLanguage(languagePreference.resolved(preferredLanguages: preferredLanguagesProvider()))
    }

    private func updateEffectiveLanguage(_ resolved: AppLanguage) {
        let changed = (effectiveLanguage != resolved)
        effectiveLanguage = resolved
        if hasDockPolicyError {
            errorMessage = AppStrings.dockIconError(in: resolved)
        }
        if changed {
            onEffectiveLanguageChange?(resolved)
        }
    }
}
