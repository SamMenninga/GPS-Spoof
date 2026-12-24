import SwiftUI

/// The whole app is drawn in ink on paper, plus grays between the two.
enum Theme {
    static let ink = Color.primary
    static let paper = Color(uiColor: .systemBackground)
    static let raised = Color(uiColor: .secondarySystemBackground)
    static let line = Color.primary.opacity(0.14)
    static let corner: CGFloat = 12
}

/// Font Awesome 6 Free, solid style.
enum Glyph: String {
    case bookmark = "\u{f02e}"
    case check = "\u{f00c}"
    case close = "\u{f00d}"
    case crosshairs = "\u{f601}"
    case external = "\u{f08e}"
    case gear = "\u{f013}"
    case importFile = "\u{f56f}"
    case link = "\u{f0c1}"
    case pin = "\u{f3c5}"
    case refresh = "\u{f021}"
    case search = "\u{f002}"
    case shield = "\u{f3ed}"
    case stop = "\u{f04d}"
    case user = "\u{f007}"
    case warning = "\u{f071}"
}

struct Icon: View {
    let glyph: Glyph
    var size: CGFloat = 17

    init(_ glyph: Glyph, size: CGFloat = 17) {
        self.glyph = glyph
        self.size = size
    }

    var body: some View {
        Text(verbatim: glyph.rawValue)
            .font(.custom("FontAwesome6Free-Solid", size: size, relativeTo: .body))
            .accessibilityHidden(true)
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(Theme.paper)
            .background(Theme.ink, in: .rect(cornerRadius: Theme.corner))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.35)
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(Theme.ink)
            .background(Theme.paper, in: .rect(cornerRadius: Theme.corner))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Theme.ink.opacity(0.5))
            }
            .contentShape(.rect)
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.35)
    }
}

/// Square icon button that sits on top of the map or in a row.
struct IconButton: View {
    let glyph: Glyph
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Icon(glyph)
                .frame(width: 48, height: 48)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct Card: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Theme.paper, in: .rect(cornerRadius: Theme.corner))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Theme.line)
            }
    }
}

extension View {
    func card() -> some View { modifier(Card()) }
}

struct ErrorNote: View {
    let message: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Icon(.warning, size: 14)
            Text(message)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct WorkingNote: View {
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().tint(Theme.ink)
            Text(text).font(.subheadline)
        }
    }
}
