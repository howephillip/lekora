import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Lekora design tokens. Change the look of the whole app here.
///
/// Liquid Glass follows Apple's guidance: glass is for the *control layer* that floats
/// above content (input bar, buttons, badges, toolbars). Content itself (message
/// bubbles, cards) uses solid surface tiers so it stays calm and legible.
public enum LK {

    // MARK: Colour

    /// Brand colours from the app icon (owner, 2026-12-24): the bird's teals and its apricot
    /// wing and beak, on the icon's ink navy. Matte, paper-cut, slightly muted: no neon.
    /// See docs/home-feed.md for the values.
    public enum Brand {
        public static let ink = Color(red: 0.10, green: 0.17, blue: 0.20)
        public static let tealLight = Color(red: 0.45, green: 0.79, blue: 0.79)
        public static let tealHead = Color(red: 0.39, green: 0.77, blue: 0.74)
        public static let tealMid = Color(red: 0.18, green: 0.64, blue: 0.69)
        public static let tealDeep = Color(red: 0.15, green: 0.57, blue: 0.63)
        public static let apricot = Color(red: 0.97, green: 0.67, blue: 0.35)
        public static let beak = Color(red: 0.98, green: 0.72, blue: 0.43)
        /// Text on the agents' colours (a touch darker than `ink`, for contrast).
        public static let inkText = Color(red: 0.06, green: 0.10, blue: 0.13)
    }

    public enum Palette {
        /// Brand tint: prominent buttons, the user's bubbles, highlights. The icon's teal: deeper
        /// in light mode (white text on it 5.2:1, as text on white 5.2:1), brighter in dark mode
        /// (as text on black 8.4:1; text on it is ink navy, 6.8:1).
        public static let accent = Color.lkAdaptive(light: (0.08, 0.47, 0.52), dark: (0.30, 0.70, 0.72))
        /// Text and symbols drawn on top of `accent`: white in light mode, ink navy in dark mode.
        public static let onAccent = Color.lkAdaptive(light: (1, 1, 1), dark: (0.05, 0.11, 0.14))
        /// The icon's apricot, for secondary highlights (not for text on white: decoration only).
        public static let warm = Color.lkAdaptive(light: (0.93, 0.58, 0.28), dark: (0.97, 0.67, 0.35))

        /// Small words on the page and its cards: the system's grey in dark mode; darker in light mode, where
        /// the system's is too pale for them (3.4:1 on a white card, this 5.7:1).
        #if canImport(UIKit)
        public static let quietText = Color(UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor.secondaryLabel.resolvedColor(with: traits)
                : UIColor(red: 0.40, green: 0.40, blue: 0.43, alpha: 1)
        })
        #else
        public static let quietText = Color.secondary
        #endif

        public static let success = Color.green
        public static let warning = Color.orange
        public static let danger = Color.red
    }

    /// Home and the agent page: the page and its soft cards. In dark mode a faint ink-navy cast
    /// (the icon's background) instead of pure grey.
    public enum Canvas {
        public static let page = Color.lkAdaptive(light: (0.949, 0.949, 0.969), dark: (0.035, 0.055, 0.067))
        public static let card = Color.lkAdaptive(light: (1, 1, 1), dark: (0.095, 0.125, 0.145))
    }

    /// Surface tiers for content, from the screen background upwards. All adapt to dark mode.
    public enum Surface {
        /// The screen itself (see `lkScreenBackground()`).
        public static let base = AnyShapeStyle(.background)
        /// Cards and grouped content sitting on the screen.
        public static let raised = AnyShapeStyle(.background.secondary)
        /// Agent message bubbles and inset fields.
        public static let inset = AnyShapeStyle(.fill.tertiary)
        /// The user's own message bubbles (solid, like iMessage).
        public static let accent = AnyShapeStyle(Palette.accent)
    }

    /// Motion: one family of springs, so the app moves the same way everywhere.
    public enum Motion {
        /// Things appearing (cards, messages).
        public static let appear = Animation.spring(duration: 0.42, bounce: 0.18)
        /// Taps and small state changes.
        public static let snap = Animation.spring(duration: 0.28, bounce: 0.15)
        /// Panels sliding in and out (the left menu).
        public static let panel = Animation.spring(duration: 0.4, bounce: 0.1)

        /// `animation`, or a short fade with Reduce Motion on.
        public static func respecting(_ reduceMotion: Bool, _ animation: Animation) -> Animation {
            reduceMotion ? .easeInOut(duration: 0.18) : animation
        }
    }

    /// Liquid Glass presets for controls.
    public enum Glass {
        /// Floating bars and badges.
        public static let bar = SwiftUI.Glass.regular
        /// Things you touch: the composer field, custom tappable chips.
        public static let control = SwiftUI.Glass.regular.interactive()
    }

    // MARK: Typography

    /// Semantic text styles. All scale with Dynamic Type.
    public enum Typography {
        public static let largeTitle = Font.largeTitle.weight(.bold)
        public static let title = Font.title2.weight(.semibold)
        public static let headline = Font.headline
        public static let body = Font.body
        public static let callout = Font.callout
        public static let subheadline = Font.subheadline
        public static let caption = Font.caption
        public static let captionStrong = Font.caption.weight(.semibold)
        public static let caption2Strong = Font.caption2.weight(.semibold)
        public static let footnote = Font.footnote
        /// Commands the user types on the Hermes machine.
        public static let code = Font.callout.monospaced()
    }

    // MARK: Layout

    public enum Spacing {
        public static let xxs: CGFloat = 2
        public static let xs: CGFloat = 4
        public static let sm: CGFloat = 8
        public static let md: CGFloat = 12
        public static let lg: CGFloat = 16
        public static let xl: CGFloat = 24
        public static let xxl: CGFloat = 32
    }

    public enum Radius {
        public static let small: CGFloat = 10
        public static let bubble: CGFloat = 20
        public static let card: CGFloat = 22
        public static let field: CGFloat = 22
    }

    public enum Size {
        /// Bubbles never span the full width, so the other side stays visibly "the other side".
        public static let bubbleSideMargin: CGFloat = 48
        public static let statusDot: CGFloat = 8
        public static let heroIcon: CGFloat = 44
    }
}

extension Color {
    /// One colour for light mode and another for dark mode (sRGB components).
    public static func lkAdaptive(light: (Double, Double, Double), dark: (Double, Double, Double)) -> Color {
        #if canImport(UIKit)
        return Color(UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
        #elseif canImport(AppKit)
        return Color(NSColor(name: nil) { appearance in
            let c = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        })
        #else
        return Color(red: light.0, green: light.1, blue: light.2)
        #endif
    }
}
