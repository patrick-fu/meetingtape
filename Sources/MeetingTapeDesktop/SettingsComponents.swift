import AppKit
import MeetingTapeTranscription
import SwiftUI

enum SettingsTextSize: String, CaseIterable, Identifiable {
    case standard, large, extraLarge

    var id: Self { self }
    var title: String { switch self { case .standard: "标准"; case .large: "大号"; case .extraLarge: "特大" } }
    var increase: CGFloat { switch self { case .standard: 0; case .large: 2; case .extraLarge: 4 } }
    static let bodyKey = "readingTextSize"
    static let captionsKey = "captionTextSize"
}

enum SettingsExportDefaults {
    static let versionsKey = "exportIncludesVersions"
    static let termsKey = "exportIncludesConfirmedTerms"
    static let statisticsKey = "exportIncludesStatistics"

    static func options(defaults: UserDefaults = .standard) -> MeetingMarkdownOptions {
        var options = MeetingMarkdownOptions()
        options.includeOtherMinutes = defaults.bool(forKey: versionsKey)
        options.includeConfirmedTerms = defaults.bool(forKey: termsKey)
        options.includeStatistics = defaults.bool(forKey: statisticsKey)
        return options
    }
}

struct SettingsGroup<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0, content: content)
                .padding(.horizontal, 16)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 11))
                .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(Color.primary.opacity(0.09)) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsRow<Control: View>: View {
    let title: String
    let detail: String?
    let symbol: String?
    @ViewBuilder var control: () -> Control

    init(_ title: String, detail: String? = nil, symbol: String? = nil, @ViewBuilder control: @escaping () -> Control) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.control = control
    }

    var body: some View {
        HStack(spacing: 12) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(.secondary)
                    .frame(width: 22).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.medium))
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            Spacer(minLength: 4)
            control()
        }.padding(.vertical, 11)
    }
}

struct SettingsStatusLabel: View {
    let status: MeetingSetupStatus

    var body: some View {
        HStack(spacing: 5) {
            if status.usable { Circle().fill(.green).frame(width: 5, height: 5).accessibilityHidden(true) }
            Text(status.label).font(.caption).foregroundStyle(status.usable ? Color.green : .secondary)
        }
    }
}

struct SettingsSampleBackground: View {
    var body: some View {
        LinearGradient(colors: [.blue.opacity(0.2), .indigo.opacity(0.24)], startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay(alignment: .topTrailing) {
                Ellipse().fill(.indigo.opacity(0.12)).rotationEffect(.degrees(-16)).scaleEffect(1.35).offset(x: 36, y: 24)
            }
            .clipShape(.rect(cornerRadius: 14))
            .accessibilityHidden(true)
    }
}
