import SwiftUI

enum MeetingStyle {
    static let ink = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.40, green: 0.85, blue: 0.76, alpha: 1)
            : NSColor(srgbRed: 0.04, green: 0.40, blue: 0.35, alpha: 1)
    }
    static let accent = Color(nsColor: ink)
    static let sidebar = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.14, green: 0.15, blue: 0.15, alpha: 1)
            : NSColor(srgbRed: 0.957, green: 0.964, blue: 0.961, alpha: 1)
    })
    static let selection = accent.opacity(0.12)
    static let record = Color(red: 0.83, green: 0.20, blue: 0.17)
}

struct QuietButton: ButtonStyle {
    var selected = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        Content(configuration: configuration, selected: selected)
            .opacity(enabled ? 1 : 0.45)
    }

    private struct Content: View {
        let configuration: Configuration
        let selected: Bool
        @State private var hovered = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 7).frame(minWidth: 28, minHeight: 28)
                .foregroundStyle(selected ? MeetingStyle.accent : Color.primary.opacity(0.78))
                .background {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(selected ? MeetingStyle.selection : Color.primary.opacity(hovered ? 0.07 : 0))
                }
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
                .opacity(configuration.isPressed ? 0.6 : 1)
        }
    }
}
