import UIKit
import XCTest
@testable import MyCodex

/// The shared colours keep WCAG contrast on the backgrounds they are used on, in both appearances.
@MainActor
final class AppColorsTests: XCTestCase {
    private let appearances: [UIUserInterfaceStyle] = [.light, .dark]

    func testTheAccentIsTheBrandBlueEverywhere() throws {
        for (style, hex) in [(UIUserInterfaceStyle.light, "245EA8"), (.dark, "A8C8FF")] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            XCTAssertEqual(Self.hex(AppColors.accent, traits), hex)
            // UIKit's own controls take the asset catalogue's accent colour.
            XCTAssertEqual(Self.hex(try XCTUnwrap(UIColor(named: "AccentColor", in: Bundle.main, compatibleWith: traits)), traits), hex)
        }
    }

    func testTextKeepsReadableContrast() {
        let pages: [(String, UIColor)] = [("page", .systemBackground), ("panel", .secondarySystemBackground), ("grouped page", .systemGroupedBackground),
                                          ("grouped row", .secondarySystemGroupedBackground)]
        var pairs: [(String, UIColor, UIColor)] = [
            ("text on an accent button", AppColors.onAccent, AppColors.accent),
            ("user message", AppColors.onAccentContainer, AppColors.accentContainer),
            ("user message footer", AppColors.accent, AppColors.accentContainer),
        ]
        for (name, background) in pages {
            pairs += [("accent on " + name, AppColors.accent, background), ("muted text on " + name, AppColors.mutedText, background),
                      ("error on " + name, AppColors.error, background)]
        }
        for (name, text, background) in pairs { check(name, text, background, atLeast: 4.5) }
    }

    func testTheInputBorderIsVisible() {
        for background in [UIColor.systemBackground, .secondarySystemBackground] { check("outline", AppColors.outline, background, atLeast: 3) }
    }

    private func check(_ name: String, _ text: UIColor, _ background: UIColor, atLeast minimum: CGFloat) {
        for style in appearances {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let ratio = Self.contrast(text.resolvedColor(with: traits), background.resolvedColor(with: traits))
            XCTAssertGreaterThanOrEqual(ratio, minimum, "\(name), \(style == .dark ? "dark" : "light")")
        }
    }
    private static func components(_ color: UIColor) -> [CGFloat] {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return [red, green, blue]
    }
    private static func hex(_ color: UIColor, _ traits: UITraitCollection) -> String {
        components(color.resolvedColor(with: traits)).map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
    }
    private static func contrast(_ first: UIColor, _ second: UIColor) -> CGFloat {
        func luminance(_ color: UIColor) -> CGFloat {
            let linear = components(color).map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        let (a, b) = (luminance(first), luminance(second))
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}
