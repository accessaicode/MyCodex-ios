import UIKit

/// The app's brand and semantic colours, shared with Android's theme (`Color.kt`). Everything else
/// uses UIKit's semantic colours. The brand blue itself lives in the asset catalogue's
/// `AccentColor`, so UIKit also tints its own controls, menus and alerts with it.
enum AppColors {
    /// Android `primary`: #245EA8, dark #A8C8FF.
    static let accent = UIColor(resource: .accent)
    /// Text and symbols on a button filled with `accent` (Android `onPrimary`).
    static let onAccent = dynamic(light: 0xFFFFFF, dark: 0x003061)
    /// The user's own messages and other emphasised areas (Android `primaryContainer`).
    static let accentContainer = dynamic(light: 0xD7E3FF, dark: 0x0D477F)
    static let onAccentContainer = dynamic(light: 0x001B3F, dark: 0xD7E3FF)
    /// Secondary text that must stay readable as body text (Android `onSurfaceVariant`): it keeps
    /// 4.5:1 on the plain and grouped backgrounds, which `secondaryLabel` does not.
    static let mutedText = dynamic(light: 0x5E6573, dark: 0xB8BECA)
    /// The edge of an input or a choice (Android `outline`), at least 3:1 on the backgrounds.
    static let outline = dynamic(light: 0x767D8A, dark: 0x8D93A0)
    /// Errors and destructive actions: `systemRed` deepened (lightened in dark appearance) to keep
    /// 4.5:1 for body text.
    static let error = UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 1, green: 0.47, blue: 0.44, alpha: 1)
            : UIColor(red: 0.74, green: 0.09, blue: 0.09, alpha: 1)
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> UIColor {
        func color(_ hex: UInt32) -> UIColor {
            UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        return UIColor { $0.userInterfaceStyle == .dark ? color(dark) : color(light) }
    }
}

extension UIButton.Configuration {
    /// The page's main action: filled with the brand colour, with text that stays readable on it
    /// in both appearances.
    static func accentFilled() -> UIButton.Configuration {
        var configuration = UIButton.Configuration.borderedProminent()
        configuration.baseBackgroundColor = AppColors.accent
        configuration.baseForegroundColor = AppColors.onAccent
        return configuration
    }
}
