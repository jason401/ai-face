// Settings → Mirroring: this Mac's role (Off, the default · Share · View), the apps to mirror
// (KakaoTalk, the first and only one so far), the link and, on the sharing Mac, the two
// permissions it needs. The role is saved in this Mac's settings.json only, so each Mac keeps its
// own; picking Share is the first time AI Face asks for Screen Recording and Accessibility.
import SwiftUI

struct MirrorTab: View {
    @ObservedObject var store: SettingsStore
    @ObservedObject var mirror = MirrorController.shared
    @ObservedObject var permissions = Permissions.shared

    private var config: MirrorConfig { store.mirrorConfig }

    var body: some View {
        SettingsPage {
            SettingsCard(title: L("This Mac's role")) {
                SettingsRow(title: L("Role")) {
                    SettingsSegments(options: [(L("Off"), MirrorConfig.Role.off), (L("Share"), .share), (L("View"), .view)],
                                     selection: Binding(get: { config.role }, set: { store.setMirrorRole($0) }))
                }
                SettingsNote(text: roleNote, lines: 3)
            }

            if config.role != .off {
                SettingsCard(title: L("Apps to mirror")) {
                    SettingsRow(title: L("KakaoTalk")) {
                        if config.role == .share {
                            Text(kakaoText).foregroundStyle(.secondary).lineLimit(1)
                        }
                        SettingsSwitch(title: L("KakaoTalk"), isOn: Binding(get: { config.kakao }, set: { store.setMirror(["apps": ["kakao": $0]]) }))
                    }
                }

                SettingsCard(title: L("Status")) {
                    if config.role == .share {
                        SettingsRow(title: L("Viewing Mac")) {
                            SettingsStatus(text: mirror.status.connected ? mirror.status.device : L("None"), ok: mirror.status.connected)
                        }
                        Divider()
                        SettingsRow(title: L("Screen")) {
                            SettingsStatus(text: KakaoState.shared.value == .locked ? L("Locked") : L("Unlocked"),
                                           ok: KakaoState.shared.value != .locked)
                        }
                        Divider()
                        SettingsRow(title: L("Virtual display")) {
                            SettingsStatus(text: mirror.status.virtualDisplay ? L("On") : L("Off"), ok: mirror.status.virtualDisplay)
                        }
                    } else {
                        SettingsRow(title: L("Sharing Mac")) {
                            SettingsStatus(text: viewerLink, ok: mirror.status.connected)
                        }
                        if mirror.status.peers.count > 1 {
                            Divider()
                            SettingsRow(title: L("Connect to")) {
                                SettingsMenu(options: mirror.status.peers.map { ($0, $0) },
                                             selection: Binding(get: { config.peer.isEmpty ? (mirror.status.peers.first ?? "") : config.peer },
                                                                set: { store.setMirror(["peer": $0]) }))
                            }
                        }
                        if mirror.status.connected {
                            Divider()
                            SettingsRow(title: L("KakaoTalk")) {
                                SettingsStatus(text: KakaoState.Value(reason: mirror.status.remoteKakao).text,
                                               ok: mirror.status.remoteKakao == "ready")
                            }
                        }
                    }
                    if !mirror.status.message.isEmpty {
                        SettingsNote(text: mirror.status.message, lines: 2)
                    }
                }

                if config.role == .share {
                    SettingsCard(title: L("Permissions")) {
                        permissionRow(.screen, permissions.screen) { permissions.askScreen() }
                        Divider()
                        permissionRow(.accessibility, permissions.accessibility) { permissions.askAccessibility() }
                    }
                    SettingsCard(title: L("While mirroring")) {
                        SettingsRow(title: L("Display")) {
                            Toggle(L("Keep the display on"), isOn: Binding(get: { config.keepDisplayOn }, set: { store.setMirror(["keep_display_on": $0]) }))
                                .toggleStyle(.checkbox)
                                .help(L("While a viewing Mac is connected, this Mac's display does not sleep. It is released when the link ends or AI Face quits."))
                        }
                    }
                } else {
                    SettingsCard(title: L("Notifications")) {
                        SettingsRow(title: L("New messages")) {
                            SettingsSwitch(title: L("New messages"), isOn: Binding(get: { config.notify }, set: { store.setMirror(["notify": $0]) }))
                        }
                        Divider()
                        SettingsRow(title: L("Show text")) {
                            SettingsSwitch(title: L("Show text"), isOn: Binding(get: { config.notifyPreview }, set: { store.setMirror(["notify_preview": $0]) }))
                                .disabled(!config.notify)
                        }
                        SettingsNote(text: L("The viewing Mac needs no permissions. The AIs' KakaoTalk reads follow the sharing Mac's settings."), lines: 3)
                    }
                }
            }
            SettingsNote(text: L("Only Macs signed in to your Tailscale account connect."), lines: 2)
        }
        .onAppear { if !permissions.fixed { permissions.refresh() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !permissions.fixed { permissions.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: KakaoState.changed)) { _ in store.objectWillChange.send() }
    }

    private var roleNote: String {
        switch config.role {
        case .off: return L("Off: this Mac neither shares nor views.")
        case .share: return L("Share: this Mac's KakaoTalk windows can be used from your other Mac.")
        case .view: return L("View: use the sharing Mac's KakaoTalk here. Do not sign in to KakaoTalk on this Mac too.")
        }
    }

    private var kakaoText: String {
        let state = KakaoState.shared.value
        return state == .off ? "" : state.text
    }

    private var viewerLink: String {
        guard mirror.status.connected else { return mirror.status.peers.isEmpty ? L("Searching…") : L("Not connected") }
        return mirror.status.device + (mirror.status.latencyMS.map { " · \($0) ms" } ?? "")
    }

    private func permissionRow(_ p: Permission, _ state: PermissionState, ask: @escaping () -> Void) -> some View {
        SettingsRow(title: p.title, info: p.info) {
            SettingsStatus(text: state.title, ok: state == .allowed)
            if state != .allowed {
                SettingsAction(title: L("Allow…"), action: ask).frame(width: 84)
            }
        }
    }
}
