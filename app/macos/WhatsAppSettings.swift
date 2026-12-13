import AppKit
import SwiftUI

final class WhatsAppStore: ObservableObject {
    static let shared = WhatsAppStore()

    struct Chat: Decodable, Identifiable {
        let chat: Int64
        let name: String
        let group: Bool
        var id: Int64 { chat }
    }

    private struct RecentChats: Decodable {
        let chats: [Chat]
    }

    @Published var on = false
    @Published private(set) var access = ""
    @Published private(set) var state = ""
    @Published private(set) var hideCodes = true
    @Published private(set) var showGroups = true
    @Published private(set) var hidden: [Int64] = []
    @Published private(set) var last = ""
    @Published private(set) var chats: [Chat] = []
    @Published private(set) var loadingChats = false
    @Published private(set) var chatsFailed = false
    @Published private(set) var notice = ""

    private var generation = 0
    private var pending: [[String: Any]] = []

    var accessText: String {
        switch access {
        case "allowed": return L("Allowed")
        case "denied": return L("Full Disk Access needed")
        case "missing": return stateText ?? L("Unavailable")
        default: return L("Unavailable")
        }
    }

    var stateText: String? {
        switch state {
        case "not_installed": return L("WhatsApp is not installed.")
        case "logged_out": return L("Open WhatsApp and link your account.")
        case "app_closed": return L("WhatsApp is closed. Recent messages may be missing.")
        case "schema_changed": return L("The WhatsApp history format changed. Check for an AI Face update.")
        default: return nil
        }
    }

    var summary: (String, Bool) {
        if access != "allowed" { return (accessText, false) }
        if !on { return (L("Off"), false) }
        if let stateText { return (stateText, state == "app_closed") }
        if chats.isEmpty { return (L("Allowed"), true) }
        let shown = chats.filter(isShown).count
        return (String(format: L("%d of %d chats"), shown, chats.count), shown > 0)
    }

    func isShown(_ chat: Chat) -> Bool {
        !hidden.contains(chat.id) && (showGroups || !chat.group)
    }

    func setShown(_ chat: Chat, _ shown: Bool) {
        var next = hidden.filter { $0 != chat.id }
        if !shown { next.append(chat.id) }
        set(["hidden": next])
    }

    func load() {
        guard pending.isEmpty else { return }
        generation += 1
        let current = generation
        API.shared.getJSON("whatsapp/status", timeout: 15) { [weak self] json in
            guard let self, self.generation == current else { return }
            guard let status = json as? [String: Any] else {
                self.access = "unavailable"
                self.state = ""
                self.chats = []
                self.loadingChats = false
                return
            }
            self.access = status["access"] as? String ?? "unavailable"
            self.state = status["state"] as? String ?? ""
            self.on = status["on"] as? Bool ?? false
            self.hideCodes = status["hide_codes"] as? Bool ?? true
            self.showGroups = status["show_groups"] as? Bool ?? true
            self.hidden = (status["hidden"] as? [NSNumber] ?? []).map(\.int64Value)
            self.last = status["last"] as? String ?? ""
            self.chatsFailed = false
            if self.on && self.access == "allowed" && ["ready", "app_closed"].contains(self.state) {
                self.loadChats(current)
            } else {
                self.chats = []
                self.loadingChats = false
            }
        }
    }

    private func loadChats(_ current: Int) {
        guard let path = Bundle.main.executablePath else { return }
        let options: [String: Any] = ["hide_short": hideCodes, "limit": 30]
        guard let data = try? JSONSerialization.data(withJSONObject: options) else { return }
        loadingChats = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: path)
            task.arguments = ["--whatsapp", "chats", "60"]
            let input = Pipe(), output = Pipe()
            task.standardInput = input
            task.standardOutput = output
            task.standardError = FileHandle.nullDevice
            var found: RecentChats?
            if (try? task.run()) != nil {
                let timer = DispatchWorkItem { if task.isRunning { task.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: timer)
                try? input.fileHandleForWriting.write(contentsOf: data)
                try? input.fileHandleForWriting.close()
                let result = output.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                timer.cancel()
                found = try? JSONDecoder().decode(RecentChats.self, from: result)
            }
            let chats = found?.chats
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == current else { return }
                self.chats = chats ?? []
                self.chatsFailed = chats == nil
                self.loadingChats = false
            }
        }
    }

    func set(_ changes: [String: Any]) {
        if let value = changes["on"] as? Bool { on = value }
        if let value = changes["hide_codes"] as? Bool { hideCodes = value }
        if let value = changes["show_groups"] as? Bool { showGroups = value }
        if let value = changes["hidden"] as? [Int64] { hidden = value }
        generation += 1
        pending.append(changes)
        if pending.count == 1 { writeNext() }
    }

    private func writeNext() {
        guard let changes = pending.first else {
            load()
            return
        }
        API.shared.call("whatsapp_settings", ["changes": changes]) { [weak self] ok, reply in
            guard let self else { return }
            self.notice = ok ? "" : (reply["message"] as? String ?? L("Unavailable"))
            self.pending.removeFirst()
            self.writeNext()
        }
    }
}

struct WhatsAppDetailView: View {
    @ObservedObject var model = WhatsAppStore.shared

    var body: some View {
        SettingsPage {
            SettingsCard(title: L("AI access")) {
                accessStatusRow(model.accessText, ok: model.access == "allowed",
                                button: model.access == "denied" ? L("Open System Settings") : nil,
                                title: L("Full Disk Access")) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                        NSWorkspace.shared.open(url)
                    }
                }
                if model.access == "allowed", let state = model.stateText {
                    SettingsNote(text: state, lines: 2)
                }
                Divider()
                SettingsRow(title: L("AI access")) {
                    SettingsSwitch(title: L("AI access"), isOn: Binding(get: { model.on }, set: { model.set(["on": $0]) }))
                        .help(L("Off: no AI can read messages. Your choices below are kept for when you turn it back on."))
                }
                if model.on {
                    Divider()
                    SettingsRow(title: L("Codes")) {
                        Toggle(L("Hide codes and links"),
                               isOn: Binding(get: { model.hideCodes }, set: { model.set(["hide_codes": $0]) }))
                            .toggleStyle(.checkbox)
                    }
                    Divider()
                    SettingsRow(title: L("Group chats")) {
                        Toggle(L("Include group chats"),
                               isOn: Binding(get: { model.showGroups }, set: { model.set(["show_groups": $0]) }))
                            .toggleStyle(.checkbox)
                    }
                    if !model.last.isEmpty {
                        Divider()
                        SettingsRow(title: L("Last read")) {
                            Text(model.last).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                if !model.notice.isEmpty {
                    SettingsNote(text: model.notice, lines: 2)
                }
                SettingsNote(text: L("Full Disk Access applies to AI Face and everything it runs. Read only: never sends, deletes or marks messages read."), lines: 3)
            }
            if model.on && model.access == "allowed" && ["ready", "app_closed"].contains(model.state) {
                SettingsCard(title: L("Recent chats")) {
                    if model.loadingChats && model.chats.isEmpty {
                        ProgressView().controlSize(.small).padding(8)
                    } else if model.chatsFailed {
                        SettingsNote(text: L("Could not load WhatsApp chats."), lines: 2)
                    } else if model.chats.isEmpty {
                        SettingsNote(text: L("No chats in the last 60 days."), lines: 2).padding(.top, 8)
                    } else {
                        HStack(spacing: 0) {
                            Spacer()
                            Text(L("Read")).frame(width: 48)
                        }
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 4)
                        Divider()
                        ForEach(model.chats) { chat in
                            HStack(spacing: 0) {
                                nameLabel(chat.name, chat.group ? L("Group chat") : "")
                                Toggle(L("Read"), isOn: Binding(get: { model.isShown(chat) }, set: { model.setShown(chat, $0) }))
                                    .labelsHidden().toggleStyle(.checkbox).frame(width: 48)
                                    .disabled(chat.group && !model.showGroups)
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: 32)
                            if chat.id != model.chats.last?.id { Divider() }
                        }
                    }
                }
            }
        }
        .onAppear { model.load() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.load()
        }
    }
}
