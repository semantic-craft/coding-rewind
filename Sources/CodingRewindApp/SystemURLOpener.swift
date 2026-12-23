// SPDX-License-Identifier: MIT

import AppKit
import Foundation

public enum SystemURLOpener {
    /// macOS 13–27+ ExtensionKit Privacy & Security Accessibility pane first
    /// (displayed as "System & App Protection Override" / "系统与App保护覆盖" on macOS 27.3+),
    /// with legacy `com.apple.preference.security` fallback.
    public static let accessibilitySettingsURLs: [URL] = [
        URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")!,
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
    ]

    @MainActor
    public static func open(_ url: URL) -> Bool {
        NSWorkspace.shared.open(url)
    }

    @MainActor
    public static func openAccessibilitySettings(
        opener: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) },
        activateSystemSettings: @MainActor () -> Void = {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first {
                app.activate()
            }
        }
    ) -> Bool {
        for url in accessibilitySettingsURLs {
            if opener(url) {
                activateSystemSettings()
                return true
            }
        }
        return false
    }
}
