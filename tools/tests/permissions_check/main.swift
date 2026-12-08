import Foundation

// Checks Permissions.swift without the app: states, pages, buttons and the info text.
// Argument: a Localizable.strings file (none: English keys).
private let localization = ProcessInfo.processInfo.arguments.dropFirst().first.flatMap { path in
    NSDictionary(contentsOfFile: path) as? [String: String]
} ?? [:]

func L(_ key: String) -> String { localization[key] ?? key }

func expect(_ ok: Bool, _ what: String) {
    if !ok { print("FAIL: " + what); exit(1) }
}

expect(PermissionState.calendar("full") == .allowed && PermissionState.calendar("denied") == .denied
       && PermissionState.calendar("restricted") == .denied && PermissionState.calendar("notDetermined") == .notAsked
       && PermissionState.calendar("writeOnly") == .other(L("Add only")), "calendar states map")
expect(PermissionState.mail("allowed") == .allowed && PermissionState.mail("denied") == .denied
       && PermissionState.mail("notDetermined") == .notAsked && PermissionState.mail("notRunning") == .other(L("Mail closed")),
       "Mail states map")
expect(PermissionState.fullDisk("allowed") == .allowed && PermissionState.fullDisk("denied") == .denied
       && PermissionState.fullDisk("missing") == .other(L("No history")) && PermissionState.fullDisk("error") == .other(L("Can't check")),
       "Full Disk Access states map")
expect(PermissionState.contacts("allowed") == .allowed && PermissionState.contacts("denied") == .denied
       && PermissionState.contacts("not_determined") == .notAsked, "Contacts states map")
expect(PermissionState.microphone(.authorized) == .allowed && PermissionState.microphone(.denied) == .denied
       && PermissionState.microphone(.restricted) == .denied && PermissionState.microphone(.notDetermined) == .notAsked,
       "Microphone states map")
expect([PermissionState.calendar(""), .mail(""), .fullDisk(""), .contacts("")].allSatisfy { $0 == .other("…") },
       "a state not read yet shows as …")

let anchors: [Permission: String] = [.screen: "Privacy_ScreenCapture", .accessibility: "Privacy_Accessibility", .systemAudio: "Privacy_AudioCapture",
    .microphone: "Privacy_Microphone", .calendar: "Privacy_Calendars", .mail: "Privacy_Automation",
    .files: "Privacy_FilesAndFolders", .fullDisk: "Privacy_AllFiles", .contacts: "Privacy_Contacts"]
expect(Permission.allCases.allSatisfy { $0.pane(macOS: 27) == "com.apple.preference.security?" + anchors[$0]! },
       "each row opens its own Privacy & Security page")
expect(Permission.systemAudio.pane(macOS: 14) == "com.apple.preference.security?Privacy_ScreenCapture",
       "before macOS 15 system audio is under Screen Recording")
expect(Permissions.everything == "com.apple.preference.security?Privacy", "All permissions opens the top of the page")
expect(Permission.systemAudio.place(macOS: 27) == L("Privacy & Security › Screen & System Audio Recording › System Audio Recording Only")
       && Permission.screen.place(macOS: 14) == L("Privacy & Security › Screen Recording"), "pages go by their macOS names")

expect(Permission.allCases.allSatisfy { !$0.asks(.allowed) }, "an allowed permission opens Settings")
expect([Permission.calendar, .mail, .contacts].allSatisfy { $0.asks(.notAsked) && !$0.asks(.denied) },
       "an unanswered permission is asked for; a refused one opens Settings, since macOS will not ask again")
expect(Permission.screen.asks(.denied) && Permission.accessibility.asks(.denied),
       "Screen recording and Accessibility read only as allowed or not: Allow… asks and opens the page")
expect([Permission.systemAudio, .microphone, .files, .fullDisk].allSatisfy { !$0.asks(.notAsked) && !$0.asks(.other("")) },
       "Full Disk Access cannot be asked for, and only AI Face Listener asks for audio")

expect(Permission.allCases.allSatisfy { p in
    !p.features.isEmpty && p.features.allSatisfy { p.info.contains("• \($0.name) — \($0.use)") }
        && p.info.hasPrefix(p.allows) && p.info.contains(p.place())
}, "each permission's info says what it allows, the features that use it, and where to turn it off")
expect(Permission.screen.features.map(\.name) == [L("Screen"), L("Mirroring")]
       && Permission.screen.info.contains(L("After a change, quit and reopen AI Face.")),
       "Screen recording lists Screen, and says to restart")
expect(Set(Permission.allCases.map(\.title)).count == Permission.allCases.count, "row titles differ")
print("permissions checks: OK")
