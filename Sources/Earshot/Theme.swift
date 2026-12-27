import SwiftUI

/// One set of sizes, colors and button styles for every window.
enum Theme {
    static let edge: CGFloat = 16
    static let control: CGFloat = 7
    static let box: CGFloat = 10
    static let accent = Color(red: 0.30, green: 0.62, blue: 1)
    static let fill = Color.white.opacity(0.08)
    static let fillHover = Color.white.opacity(0.15)
    static let line = Color.white.opacity(0.10)
    static let warning = Color(red: 1, green: 0.76, blue: 0.35)
    static let recording = Color(red: 0.86, green: 0.25, blue: 0.25)
    /// Secondary text. Bright enough to read over whatever is behind the panel.
    static let quiet = Color.white.opacity(0.66)

    static let title = Font.system(size: 15, weight: .semibold)
    static let lead = Font.system(size: 15)
    static let body = Font.system(size: 13)
    static let small = Font.system(size: 11)
}

/// Fill steps up on hover, and the button gives slightly when pressed.
struct FillButton: ButtonStyle {
    enum Kind { case plain, primary, stop }
    var kind = Kind.plain
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var still

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium)).lineLimit(1)
            .foregroundStyle(kind == .primary ? Color.black.opacity(0.88) : .white)
            .padding(.horizontal, 10).frame(height: 28)
            .background(fill, in: .rect(cornerRadius: Theme.control))
            .overlay { if hovering, kind != .plain { RoundedRectangle(cornerRadius: Theme.control).fill(.white.opacity(0.14)) } }
            .contentShape(.rect(cornerRadius: Theme.control))
            .scaleEffect(configuration.isPressed && !still ? 0.97 : 1)
            .opacity(enabled ? 1 : 0.5)
            .animation(.easeOut(duration: 0.12), value: hovering)
            .animation(.easeOut(duration: 0.09), value: configuration.isPressed)
            .onHover { hovering = $0 && enabled }
    }

    private var fill: Color {
        switch kind {
        case .plain: hovering ? Theme.fillHover : Theme.fill
        case .primary: Theme.accent
        case .stop: Theme.recording
        }
    }
}

struct IconButton: ButtonStyle {
    var size: CGFloat = 28
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: size > 24 ? 13 : 11))
            .foregroundStyle(hovering ? Color.white : Theme.quiet)
            .frame(width: size, height: size)
            .background(hovering ? Theme.fillHover : .clear, in: .rect(cornerRadius: Theme.control))
            .contentShape(.rect).opacity(enabled ? configuration.isPressed ? 0.7 : 1 : 0.4)
            .animation(.easeOut(duration: 0.12), value: hovering)
            .onHover { hovering = $0 && enabled }
    }
}

struct LinkButton: ButtonStyle {
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.foregroundStyle(Theme.accent).underline(hovering).contentShape(.rect)
            .opacity(configuration.isPressed ? 0.7 : 1).onHover { hovering = $0 }
    }
}

/// The round send arrow, shared by the overlay and the context chat.
struct SendButton: View {
    let enabled: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "arrow.up").fontWeight(.semibold) }
            .buttonStyle(FillButton(kind: enabled ? .primary : .plain)).disabled(!enabled).accessibilityLabel("Send")
    }
}

struct Notice: View {
    let text: String
    let dismiss: (() -> Void)?
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning).accessibilityHidden(true)
            Text(text).textSelection(.enabled).lineLimit(4).fixedSize(horizontal: false, vertical: true).help(text)
            Spacer(minLength: 0)
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(IconButton(size: 20)).accessibilityLabel("Dismiss")
            }
        }
        .font(Theme.body).padding(.horizontal, Theme.edge).padding(.vertical, 10)
        .background(Theme.warning.opacity(0.12))
    }
}
