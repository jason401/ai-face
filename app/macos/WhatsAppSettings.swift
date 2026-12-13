import SwiftUI

// CONTRACT (filled in by the WhatsApp reader work): the AI tab row and the detail window use only these.
final class WhatsAppStore: ObservableObject {
    static let shared = WhatsAppStore()
    @Published var on = false
    /// One line for the AI tab row and whether it is good (green).
    var summary: (String, Bool) { on ? (L("Allowed"), true) : (L("Off"), false) }
    func load() {}
    func set(_ changes: [String: Any]) {}
}

struct WhatsAppDetailView: View {
    @ObservedObject var model = WhatsAppStore.shared
    var body: some View {
        SettingsPage {
            SettingsCard(title: L("AI access")) {
                SettingsNote(text: L("Read only: never sends, deletes or marks messages read."), lines: 2)
            }
        }
    }
}
