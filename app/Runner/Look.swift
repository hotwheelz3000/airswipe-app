import SwiftUI

/// The colors, for light and dark. web/index.html has the same ones. Those of the disk are in Orb.swift.
enum Look {
    private static func color(_ light: UInt32, _ dark: UInt32) -> Color {
        func ui(_ v: UInt32) -> UIColor { UIColor(red: CGFloat(v >> 16) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1) }
        return Color(UIColor { ui($0.userInterfaceStyle == .dark ? dark : light) })
    }
    static let ground = color(0xEDF2F2, 0x0B1417)
    static let surface = color(0xFFFFFF, 0x17262B)
    static let track = color(0xDBE4E5, 0x17262B)
    static let picked = color(0xFFFFFF, 0x34484F)
    static let line = color(0xDCE4E5, 0x2A3B41)
    static let ink = color(0x0D1B20, 0xEAF1F1)
    static let soft = color(0x4A5A60, 0xA3B4B9)
    /// On ink.
    static let onInk = color(0xFFFFFF, 0x0B1417)
    static let softOnInk = color(0xC9D5D8, 0x43545A)
    /// On the disk, which is the same in light and dark.
    static let onDisk = color(0x0D1B20, 0x0D1B20)
    /// Something to tap in a text or a row.
    static let work = color(0x1F4BD8, 0x7598FF)
    /// A switch that is off.
    static let off = color(0x7C8C91, 0x71848A)
    static let danger = color(0xB8300B, 0xFF8D69)

    /// The titles of pages, which iOS draws.
    @MainActor static func titles() {
        let size = UIFont.preferredFont(forTextStyle: .largeTitle).pointSize
        UINavigationBar.appearance().largeTitleTextAttributes = [.font: UIFont.systemFont(ofSize: size, weight: .semibold), .kern: -0.8, .foregroundColor: UIColor(ink)]
    }
}

struct Filled: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.headline).multilineTextAlignment(.center).foregroundStyle(Look.onInk).frame(maxWidth: .infinity, minHeight: 58)
            .background(Look.ink, in: .capsule).contentShape(.capsule).opacity(!enabled ? 0.4 : c.isPressed ? 0.75 : 1)
            // What lies behind must not shine through.
            .background(Look.ground, in: .capsule)
    }
}

struct Outlined: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.headline).multilineTextAlignment(.center).foregroundStyle(Look.ink).frame(maxWidth: .infinity, minHeight: 58)
            .overlay { Capsule().strokeBorder(Look.ink, lineWidth: 1.5) }.contentShape(.capsule).opacity(!enabled ? 0.4 : c.isPressed ? 0.6 : 1)
    }
}

/// One of a few, side by side.
struct Segments<T: Hashable>: View {
    let label: String
    let all: [(T, String)]
    @Binding var picked: T
    var body: some View {
        HStack(spacing: 4) {
            ForEach(all, id: \.0) { value, name in
                Button { picked = value } label: {
                    Text(name).font(.callout.weight(.semibold)).foregroundStyle(Look.ink).frame(maxWidth: .infinity, minHeight: 48)
                        .background(picked == value ? Look.picked : .clear, in: .capsule).contentShape(.capsule)
                }
                .buttonStyle(.plain).accessibilityAddTraits(picked == value ? .isSelected : [])
            }
        }
        .padding(4).background(Look.track, in: .capsule).accessibilityElement(children: .contain).accessibilityLabel(label)
    }
}

/// A field with an outline.
struct Outline: ViewModifier {
    func body(content: Content) -> some View {
        content.foregroundStyle(Look.ink).padding(.horizontal, 20).frame(minHeight: 58)
            .background(Look.surface, in: .rect(cornerRadius: 18)).overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(Look.ink, lineWidth: 1.5) }
    }
}

/// A switch in ink. The system's has a white knob, which can't be seen on the light ink of dark mode.
struct Switch: ToggleStyle {
    func makeBody(configuration c: Configuration) -> some View {
        Button { withAnimation(.snappy(duration: 0.2)) { c.isOn.toggle() } } label: {
            HStack(spacing: 12) {
                c.label
                Spacer(minLength: 0)
                Circle().fill(Look.surface).padding(3).frame(width: 52, height: 32, alignment: c.isOn ? .trailing : .leading).background(c.isOn ? Look.ink : Look.off, in: .capsule)
            }
            .foregroundStyle(Look.ink).contentShape(.rect)
        }
        .buttonStyle(.plain).sensoryFeedback(.selection, trigger: c.isOn)
        .accessibilityRepresentation { Toggle(isOn: c.$isOn) { c.label } }
    }
}

/// Above a group of rows.
struct Head: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(Look.ink).textCase(nil) }
}

/// Below a group of rows.
struct Foot: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).foregroundStyle(Look.soft) }
}
