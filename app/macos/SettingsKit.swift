import Cocoa
import SwiftUI

// Compact settings pages, the same look as AI Illuminati's Settings window: titled cards of
// one-line rows (label column + controls), small text, details in hover help instead of footers
// or, where a row explains itself at length, in an info badge beside its title.

struct SettingsPage<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) { content }
                .padding(12).frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct SettingsCard<Content: View>: View {
    let title: String
    /// What the whole card is about, behind an info badge beside the title.
    var info: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                if let info = info { InfoBadge(text: info) }
            }.padding(.horizontal, 2)
            VStack(spacing: 0) { content }
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.07)))
        }
    }
}

private struct SettingsLabelWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 96
}

extension EnvironmentValues {
    var settingsLabelWidth: CGFloat {
        get { self[SettingsLabelWidthKey.self] }
        set { self[SettingsLabelWidthKey.self] = newValue }
    }
}

struct SettingsRow<Content: View>: View {
    @Environment(\.settingsLabelWidth) private var labelWidth
    let title: String
    /// The setting's explanation, shown when the pointer rests on the badge beside the title.
    var info: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Text(title).fixedSize(horizontal: false, vertical: true)
                if let info = info { InfoBadge(text: info) }
            }.frame(width: labelWidth, alignment: .leading)
            HStack(spacing: 6) { content }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(minHeight: 32)
    }
}

/// Hover state for an info badge: the popover waits a moment, so passing over it shows nothing.
private final class InfoHover: ObservableObject {
    @Published var shown = false
    private var pending: DispatchWorkItem?

    func hover(_ inside: Bool) {
        pending?.cancel()
        guard inside else { shown = false; return }
        let show = DispatchWorkItem { [weak self] in self?.shown = true }
        pending = show
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: show)
    }
}

/// A small circled exclamation mark beside a title; resting the pointer on it shows the explanation
/// (the same badge as Cats in Menubar's settings).
struct InfoBadge: View {
    let text: String
    @StateObject private var hover = InfoHover()

    var body: some View {
        Image(systemName: "exclamationmark.circle")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(hover.shown ? Color.primary : Color.secondary)
            .contentShape(Rectangle())
            .onHover { hover.hover($0) }
            .popover(isPresented: Binding(get: { hover.shown }, set: { hover.shown = $0 }), arrowEdge: .bottom) {
                Text(text).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                    .frame(width: 240, alignment: .leading).padding(10)
            }
            .accessibilityLabel(text)
    }
}

/// A short gray line under a row (status or a one-line hint); the long version goes in `help`.
struct SettingsNote: View {
    let text: String
    var lines = 2

    var body: some View {
        Text(text).font(.system(size: 10)).foregroundStyle(.secondary)
            .lineLimit(lines).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.bottom, 7)
    }
}

struct SettingsAction: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).lineLimit(1).padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 24)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.07)))
        }.buttonStyle(.plain)
    }
}

// A popup filling the control column. Explicit labels; SwiftUI's Picker would size itself to
// its widest item and leave the buttons at different positions from row to row.
struct SettingsMenu<Value: Hashable>: View {
    let options: [(String, Value)]
    @Binding var selection: Value

    var body: some View {
        SettingsPopup(titles: options.map { $0.0 }, selection: Binding(
            get: { options.firstIndex { $0.1 == selection } ?? 0 },
            set: { if options.indices.contains($0) { selection = options[$0].1 } }))
            .frame(maxWidth: .infinity).frame(height: 24)
    }
}

struct SettingsPopup: NSViewRepresentable {
    let titles: [String]
    @Binding var selection: Int

    final class Coordinator: NSObject {
        var parent: SettingsPopup
        init(_ parent: SettingsPopup) { self.parent = parent }
        @objc func select(_ sender: NSPopUpButton) { parent.selection = sender.indexOfSelectedItem }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11)
        button.target = context.coordinator
        button.action = #selector(Coordinator.select(_:))
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return button
    }
    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.parent = self
        if button.itemTitles != titles {
            button.removeAllItems()
            button.addItems(withTitles: titles)
        }
        button.selectItem(at: selection)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 184, height: 24)
    }
}

/// A status word in the control column: green when things are fine, gray otherwise.
struct SettingsStatus: View {
    let text: String
    var ok = false

    var body: some View {
        Text(text).lineLimit(1).foregroundStyle(ok ? Color.green : Color.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// An on/off switch at the right end of its row.
struct SettingsSwitch: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        HStack {
            Spacer(minLength: 0)
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch)
        }
    }
}

struct SettingsSegments<Value: Hashable>: View {
    let options: [(String, Value)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { index in
                Button { selection = options[index].1 } label: {
                    Text(options[index].0).lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 22)
                        .foregroundStyle(selection == options[index].1 ? Color.white : Color.primary)
                        .background(RoundedRectangle(cornerRadius: 4).fill(selection == options[index].1 ? Color.accentColor : Color.clear))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(selection == options[index].1 ? [.isSelected] : [])
            }
        }
        .padding(2).background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
    }
}

/// The content of a popover opened from a row: a title and a scrolling list.
struct SettingsPopover<Content: View>: View {
    let title: String
    var listHeight: CGFloat = 200   // the list scrolls past this
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 12, weight: .semibold))
            ScrollView { VStack(spacing: 0) { content } }
                .frame(height: min(360, listHeight))
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .padding(12)
        .frame(width: 320)
    }
}
