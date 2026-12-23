import SwiftUI
import UIKit

/// Cobalt = actions and the thread between people. Lemon = invitations and first meeting. Green = "you are visible" only.
extension Color {
    static let ground = pair(0xF5F2FF, 0x120E2B), card = pair(0xFFFFFF, 0x1F1942), soft = pair(0xE9E4FB, 0x30285E)
    static let ink = pair(0x1A1440, 0xF3F0FF), quiet = pair(0x5E577F, 0xB0A8D6), hairline = pair(0xE2DCF5, 0x3A3170)
    static let accent = pair(0x2B3FE0, 0x9AA6FF), onAccent = pair(0xFFFFFF, 0x120E2B), live = pair(0x0E7A55, 0x5FD3A2), danger = pair(0xC0202F, 0xFF8D94)
    static let pop = pair(0xFFE14A, 0x33289A), popRoad = pair(0xFFEE94, 0x4338B0), popRiver = pair(0xF6CF1F, 0x281F7C)
    static let onPop = pair(0x1A1440, 0xF3F0FF), popThread = pair(0x2B3FE0, 0xFFE14A)
    /// The drawn city on the page about the path.
    static let land = pair(0xF2EFFD, 0x17122F), block = pair(0xE2DCF7, 0x221B47), road = pair(0xFFFFFF, 0x3A3170), mainRoad = pair(0xFFE680, 0x6B5E2E)
    static let water = pair(0x86C8FF, 0x1C4B80), park = pair(0x9FE0AC, 0x1F5144)
    static let accentSoft = pair(0xE1E5FF, 0x2C2768)
    /// The same in both themes: the logo, the Premium mark, the dark label on pictures.
    static let lemon = Color(hex: 0xFFE14A), night = Color(hex: 0x1A1440)
    /// My own colour, the same in both themes.
    static let mine = Color(hex: 0x2B3FE0)

    init(hex: UInt32) { self.init(UIColor(hex: hex)) }

    private static func pair(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(UIColor { UIColor(hex: $0.userInterfaceStyle == .dark ? dark : light) })
    }

    /// Everyone keeps one colour for good: it comes from their id.
    static func person(_ id: String) -> Color {
        let all: [UInt32] = [0xD92E68, 0x0B7F75, 0xBF5600, 0x6C4BE0, 0xA2338E, 0x1674BC]
        return Color(hex: all[(Int(id.prefix(4), radix: 16) ?? 0) % all.count])
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}

extension Font {
    static func display(_ size: CGFloat, _ style: TextStyle = .title) -> Font { .custom("Geologica-SemiBold", size: size, relativeTo: style) }
}

extension View {
    /// Controls floating above the map: Liquid Glass on iOS 26, ordinary blur before it.
    @ViewBuilder func floating(_ shape: some Shape) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular.interactive(), in: shape)
        } else {
            background(.regularMaterial, in: shape).shadow(color: Color(hex: 0x1A1440).opacity(0.18), radius: 11, y: 6)
        }
    }

    /// Panel over the map. The shadow belongs to the panel only: on the whole view every button inside would get its own.
    func panel(_ color: Color) -> some View {
        background(color.shadow(.drop(color: Color(hex: 0x1A1440).opacity(0.2), radius: 15, y: 4)), in: .rect(cornerRadius: 40))
    }

    func title(_ size: CGFloat = 32) -> some View {
        font(.display(size, size > 26 ? .largeTitle : .title2)).tracking(-size * 0.033).accessibilityAddTraits(.isHeader)
    }
}

/// Everything that can be pressed answers the finger at once.
struct Pressable: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var calm
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1).scaleEffect(configuration.isPressed && !calm ? 0.97 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == Pressable { static var press: Pressable { .init() } }

struct MainButton: ButtonStyle {
    enum Kind { case main, soft, dark, outline, text, danger }
    var kind = Kind.main
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var calm

    func makeBody(configuration: Configuration) -> some View {
        let (back, front): (Color, Color) = switch kind {
        case .main: (.accent, .onAccent)
        case .soft: (.soft, .ink)
        case .dark: (.ink, .ground)
        case .outline: (.card, .ink)
        case .text: (.clear, .quiet)
        case .danger: (.clear, .danger)
        }
        configuration.label
            .font(.headline).multilineTextAlignment(.center)
            .padding(.horizontal, 20).padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: kind == .text || kind == .danger ? 46 : 54)
            .foregroundStyle(front).background(back, in: .rect(cornerRadius: 27))
            .overlay { if kind == .outline { RoundedRectangle(cornerRadius: 27).strokeBorder(Color.hairline, lineWidth: 1.5) } }
            .contentShape(.rect)
            .opacity(configuration.isPressed ? 0.8 : enabled ? 1 : 0.5).scaleEffect(configuration.isPressed && !calm ? 0.98 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == MainButton {
    static var main: MainButton { .init() }
    static func main(_ kind: MainButton.Kind) -> MainButton { .init(kind: kind) }
}
