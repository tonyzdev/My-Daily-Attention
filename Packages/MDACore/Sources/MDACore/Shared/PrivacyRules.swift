/// Privacy: apps whose window titles are never recorded (and, in M4, never screenshotted).
public enum PrivacyRules {
    public static let sensitiveBundles: Set<String> = [
        "com.1password.1password", "com.agilebits.onepassword7", "com.agilebits.onepassword-osx",
        "com.apple.Passwords", "com.apple.keychainaccess", "com.bitwarden.desktop", "com.lastpass.LastPass",
        "in.sinew.Enpass-Desktop", "com.dashlane.dashlanephonefinal",
    ]
    public static func isSensitive(_ bundleID: String?) -> Bool { bundleID.map(sensitiveBundles.contains) ?? false }
}
