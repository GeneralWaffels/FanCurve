import AppKit
import Carbon.HIToolbox

/// Earlier versions could take ⌘Space from Spotlight for the command palette. That option is gone:
/// on launch, if FanCurve had taken it, Spotlight's shortcut is switched back on and the palette
/// returns to its previous shortcut (⌥Space by default). Runs once; never touches a Mac where the
/// takeover wasn't used.
@MainActor
enum SpotlightRestore {
    private static let doneKey = "spotlightRestoreDone"
    private static let savedKey = "paletteShortcutBeforeSpotlight"
    private static let commandSpace = Shortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey), display: "⌘Space")

    /// True when Spotlight's ⌘Space shortcut (symbolic hotkey 64) is switched off.
    static var spotlightShortcutDisabled: Bool {
        let all = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, "com.apple.symbolichotkeys" as CFString) as? [String: Any]
        return (all?["64"] as? [String: Any])?["enabled"] as? Bool == false
    }

    static func restoreIfNeeded(palette: ShortcutSetting) {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        defaults.set(true, forKey: doneKey)
        let tookOver = palette.shortcut == commandSpace || defaults.object(forKey: savedKey) != nil
        guard tookOver else { return }

        let saved = defaults.data(forKey: savedKey).flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) }
        palette.shortcut = (saved != commandSpace ? saved : nil) ?? Shortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey), display: "⌥Space")
        defaults.removeObject(forKey: savedKey)
        if spotlightShortcutDisabled { enableSpotlightShortcut() }
    }

    /// Switches "Show Spotlight search" (⌘Space) back on and applies it without logging out.
    private static func enableSpotlightShortcut() {
        let plist = """
        <dict><key>enabled</key><true/><key>value</key><dict>\
        <key>parameters</key><array><integer>32</integer><integer>49</integer><integer>1048576</integer></array>\
        <key>type</key><string>standard</string></dict></dict>
        """
        run("/usr/bin/defaults", ["write", "com.apple.symbolichotkeys", "AppleSymbolicHotKeys", "-dict-add", "64", plist])
        run("/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings", ["-u"])
    }

    private static func run(_ tool: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try? p.run()
        p.waitUntilExit()
    }
}
