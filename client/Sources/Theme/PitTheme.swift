import SwiftUI
import UIKit

// Pit Wall design tokens (Pit Wall DESIGN.md section 3). Dark only: the
// light theme was skipped. Screen files use these names, never raw hex.

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }
}

enum Pit {
    // MARK: Color
    static let canvas = Color(hex: 0x0B0B0C)
    static let surface1 = Color(hex: 0x141416)
    static let surface2 = Color(hex: 0x1C1C1F)
    static let surface3 = Color(hex: 0x26262A)
    static let surface4 = Color(hex: 0x313136)
    static let hairline = Color.white.opacity(0.08)
    static let hairline2 = Color.white.opacity(0.14)
    static let ink = Color(hex: 0xF4F4F2)
    static let ink2 = Color(hex: 0xA6A6AC)
    static let ink3 = Color(hex: 0x86868D)
    /// Signal red. Fills only; text and outlines use `redInk`.
    static let red = Color(hex: 0xE90325)
    static let redInk = Color(hex: 0xFF4A5D)
    static let redPress = Color(hex: 0xB8001C)
    static let redWash = Color(hex: 0xE90325, alpha: 0.14)
    static let onRed = Color.white
    static let go = Color(hex: 0x2FD27A)
    static let goInk = Color(hex: 0x55E39A)
    static let amber = Color(hex: 0xFFB224)
    static let amberInk = Color(hex: 0xFFC659)
    static let onAmber = Color(hex: 0x1A1200)
    static let idle = Color(hex: 0x77777E)
    static let glassTint = Color(hex: 0x161619, alpha: 0.56)

    // MARK: Spacing (4 pt grid)
    static let xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12, l: CGFloat = 16
    static let xl: CGFloat = 20, xxl: CGFloat = 24, x3: CGFloat = 32, x4: CGFloat = 40

    // MARK: Radius
    static let rContainer: CGFloat = 20, rControl: CGFloat = 14, rKey: CGFloat = 10, rSheet: CGFloat = 34

    /// 44 pt minimum everywhere; puck and rail buttons are larger.
    static let minTarget: CGFloat = 44
    static let puckButton: CGFloat = 52
    static let railButton: CGFloat = 48

    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    static var margin: CGFloat { isPad ? 20 : 16 }
}

// MARK: Type

extension Font {
    /// SF Pro Expanded display styles; scaled with Dynamic Type through the text style.
    static func pitDisplay(_ style: Font.TextStyle, _ weight: Font.Weight = .black) -> Font {
        .system(style, design: .default).weight(weight).width(.expanded)
    }
    static let pitDisplayXL = Font.system(.largeTitle).weight(.black).width(.expanded)
    static let pitTitleXL = Font.system(.title).weight(.black).width(.expanded)
    static let pitHeadline = Font.system(.title3).weight(.heavy).width(.expanded)
    static let pitSection = Font.system(.footnote).weight(.heavy).width(.expanded)
    static let pitLabel = Font.system(.caption2).weight(.bold).width(.expanded)
    static let pitTitle = Font.system(.headline).weight(.semibold)
    static let pitBody = Font.system(.body)
    static let pitSubhead = Font.system(.subheadline)
    static let pitFootnote = Font.system(.footnote)
    static let pitCaption = Font.system(.caption).weight(.medium)
    static let pitNumber = Font.system(.title2, design: .monospaced).weight(.semibold).monospacedDigit()
    static let pitNumberS = Font.system(.title3, design: .monospaced).weight(.semibold).monospacedDigit()
    static let pitMono = Font.system(.footnote, design: .monospaced).weight(.medium)
    static let pitCode = Font.system(.largeTitle, design: .monospaced).weight(.bold)
}

// MARK: Motion

enum Motion {
    static let snap = Animation.spring(response: 0.28, dampingFraction: 0.86)
    static let std = Animation.spring(response: 0.38, dampingFraction: 0.82)
    static let hero = Animation.spring(response: 0.52, dampingFraction: 0.86)
    static let morph = Animation.spring(response: 0.42, dampingFraction: 0.78)
    static let exit = Animation.easeIn(duration: 0.15)
    static let press: CGFloat = 0.96
}

// MARK: Shared styles

/// Scale 0.96 and a fill change on press, for every tappable surface.
struct PressStyle: ButtonStyle {
    var fill: Color = Pit.surface3
    var pressedFill: Color? = nil
    var foreground: Color = Pit.ink
    var radius: CGFloat = Pit.rControl

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(foreground)
            .background(configuration.isPressed ? (pressedFill ?? fill.opacity(0.7)) : fill,
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .scaleEffect(configuration.isPressed ? Motion.press : 1)
            .animation(Motion.snap, value: configuration.isPressed)
    }
}

/// The one red primary per screen.
struct RedButtonStyle: ButtonStyle {
    var radius: CGFloat = Pit.rControl
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.pitTitle)
            .foregroundStyle(Pit.onRed)
            .background(configuration.isPressed ? Pit.redPress : Pit.red,
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .shadow(color: Pit.red.opacity(0.55), radius: 11, y: 8)
            .scaleEffect(configuration.isPressed ? Motion.press : 1)
            .animation(Motion.snap, value: configuration.isPressed)
    }
}

/// A solid card: hairline border, no shadow (DESIGN.md 3.5 elevation).
struct CardBackground: ViewModifier {
    var radius: CGFloat = Pit.rContainer
    func body(content: Content) -> some View {
        content
            .background(Pit.surface1, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Pit.hairline))
    }
}

extension View {
    func pitCard(radius: CGFloat = Pit.rContainer) -> some View { modifier(CardBackground(radius: radius)) }

    /// Liquid Glass for chrome over the PC picture; solid surface1 with
    /// Reduce Transparency.
    func pitGlass<S: Shape>(_ shape: S, interactive: Bool = false, tint: Color? = nil) -> some View {
        modifier(PitGlass(shape: shape, interactive: interactive, tint: tint))
    }
}

struct PitGlass<S: Shape>: ViewModifier {
    let shape: S
    let interactive: Bool
    let tint: Color?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Pit.surface1.opacity(0.94), in: shape)
                .overlay(shape.stroke(Pit.hairline))
        } else {
            content.glassEffect(glass, in: shape)
        }
    }

    private var glass: Glass {
        var g = Glass.regular
        if let tint { g = g.tint(tint) }
        if interactive { g = g.interactive() }
        return g
    }
}

/// Section header in caps (`section` style).
struct SectionHeader: View {
    let title: String
    var dot: Color? = nil
    var trailing: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            if let dot { Circle().fill(dot).frame(width: 7, height: 7) }
            Text(title.uppercased())
                .font(.pitSection)
                .tracking(0.8)
                .foregroundStyle(dot == Pit.red ? Pit.redInk : Pit.ink2)
            Spacer()
            if let trailing {
                Text(trailing).font(.pitCaption).foregroundStyle(Pit.ink3)
            }
        }
        .accessibilityAddTraits(.isHeader)
    }
}

/// Status dot that always comes with words (color is never alone).
struct StatusDot: View {
    let color: Color
    var size: CGFloat = 8
    var body: some View { Circle().fill(color).frame(width: size, height: size).accessibilityHidden(true) }
}

enum Haptics {
    static func light() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func medium() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    static func heavy() { UIImpactFeedbackGenerator(style: .heavy).impactOccurred() }
    static func rigid() { UIImpactFeedbackGenerator(style: .rigid).impactOccurred() }
    static func selection() { UISelectionFeedbackGenerator().selectionChanged() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func warning() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
    static func error() { UINotificationFeedbackGenerator().notificationOccurred(.error) }
}
