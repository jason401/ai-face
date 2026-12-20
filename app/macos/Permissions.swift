// The macOS permissions AI Face uses, gathered for the Permissions card in General settings (the
// same card as Cats in Menubar's). AI Face never turns one off itself: each row asks for a permission
// nobody has answered yet, or opens the System Settings page where it is turned on or off.
// Calendar, Mail and Messages states come from the server's status checks (SettingsStore), the same
// values the AI tab shows; Screen Recording and Microphone are read here, without asking.
import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics

/// Where a permission stands, read without asking the user.
enum PermissionState: Equatable {
    case allowed, denied, notAsked
    /// Not one of the three: a short status word (Mail closed, add-only, cannot be read).
    case other(String)

    var title: String {
        switch self {
        case .allowed: return L("Allowed")
        case .denied: return L("Not allowed")
        case .notAsked: return L("Not asked")
        case .other(let text): return text
        }
    }

    /// The server's calendar status (CalendarAccess.status, through calendar/status).
    static func calendar(_ access: String) -> PermissionState {
        switch access {
        case "full": return .allowed
        case "denied", "restricted": return .denied
        case "notDetermined": return .notAsked
        case "writeOnly": return .other(L("Add only"))
        case "": return .other("…")
        default: return .other(L("Can't check"))
        }
    }

    /// The server's Mail automation status (MailAccess.status, through mail/status).
    static func mail(_ access: String) -> PermissionState {
        switch access {
        case "allowed": return .allowed
        case "denied": return .denied
        case "notDetermined": return .notAsked
        case "notRunning": return .other(L("Mail closed"))
        case "": return .other("…")
        default: return .other(L("Can't check"))
        }
    }

    /// The server's Full Disk Access check, which opens the Messages history (through messages/status).
    static func fullDisk(_ access: String) -> PermissionState {
        switch access {
        case "allowed": return .allowed
        case "denied": return .denied
        case "missing": return .other(L("No history"))
        case "": return .other("…")
        default: return .other(L("Can't check"))
        }
    }

    /// The Contacts status the Messages check reports (allowed / denied / not_determined).
    static func contacts(_ access: String) -> PermissionState {
        switch access {
        case "allowed": return .allowed
        case "denied": return .denied
        case "not_determined": return .notAsked
        case "": return .other("…")
        default: return .other(L("Can't check"))
        }
    }

    static func microphone(_ status: AVAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: return .allowed
        case .denied, .restricted: return .denied
        case .notDetermined: return .notAsked
        @unknown default: return .other(L("Can't check"))
        }
    }
}

enum Permission: CaseIterable {
    case screen, accessibility, systemAudio, microphone, calendar, mail, contacts, files, fullDisk

    var title: String {
        switch self {
        case .screen: return L("Screen recording")
        case .accessibility: return L("Accessibility")
        case .systemAudio: return L("System audio")
        case .microphone: return L("Microphone")
        case .calendar: return L("Calendar")
        case .mail: return L("Mail control")
        case .files: return L("Files & Folders")
        case .fullDisk: return L("Full Disk Access")
        case .contacts: return L("Contacts")
        }
    }

    /// The Privacy & Security page, by the anchors System Settings has (checked on macOS 27).
    func pane(macOS major: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> String {
        switch self {
        case .screen: return Permissions.privacy + "?Privacy_ScreenCapture"
        case .accessibility: return Permissions.privacy + "?Privacy_Accessibility"
        // System Audio Recording Only is its own list from macOS 15; before, only Screen Recording.
        case .systemAudio: return Permissions.privacy + (major >= 15 ? "?Privacy_AudioCapture" : "?Privacy_ScreenCapture")
        case .microphone: return Permissions.privacy + "?Privacy_Microphone"
        case .calendar: return Permissions.privacy + "?Privacy_Calendars"
        case .mail: return Permissions.privacy + "?Privacy_Automation"
        case .files: return Permissions.privacy + "?Privacy_FilesAndFolders"
        case .fullDisk: return Permissions.privacy + "?Privacy_AllFiles"
        case .contacts: return Permissions.privacy + "?Privacy_Contacts"
        }
    }

    /// The page's name as System Settings shows it.
    func place(macOS major: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> String {
        switch self {
        case .screen:
            return major >= 15 ? L("Privacy & Security › Screen & System Audio Recording")
                               : L("Privacy & Security › Screen Recording")
        case .systemAudio:
            return major >= 15 ? L("Privacy & Security › Screen & System Audio Recording › System Audio Recording Only")
                               : L("Privacy & Security › Screen Recording")
        case .accessibility: return L("Privacy & Security › Accessibility")
        case .microphone: return L("Privacy & Security › Microphone")
        case .calendar: return L("Privacy & Security › Calendars")
        case .mail: return L("Privacy & Security › Automation › AI Face › Mail")
        case .files: return L("Privacy & Security › Files & Folders")
        case .fullDisk: return L("Privacy & Security › Full Disk Access")
        case .contacts: return L("Privacy & Security › Contacts")
        }
    }

    /// What macOS lets AI Face do once this is on.
    var allows: String {
        switch self {
        case .screen: return L("Lets AI Face capture the screen and send frames to the board without saving them.")
        case .accessibility: return L("Lets AI Face read what KakaoTalk shows on screen and, while you use the mirror, click and type in KakaoTalk's windows. AI Face uses it for nothing else.")
        case .systemAudio: return L("Lets AI Face Listener hear the sound this Mac plays. Only text is kept, never audio. macOS does not tell apps whether this is on, so its state shows only in System Settings.")
        case .microphone: return L("Lets AI Face Listener capture microphone audio for transcription. It saves only text. macOS asks the first time you start Transcribe.")
        case .calendar: return L("Lets AI Face read your calendars, and add or change events in the calendars you let the AIs write to.")
        case .mail: return L("Lets AI Face send commands to the Mail app (Apple Events). Reading changes nothing; writing and organizing only happen when you turn them on.")
        case .files: return L("Lets AI Face access protected locations such as Documents, Desktop, Downloads and iCloud Drive. Check each location separately in System Settings.")
        case .fullDisk: return L("Allows access to protected data from other apps. AI Face uses it to read Messages history and checks whether that history can be opened. Add AI Face in System Settings to grant access.")
        case .contacts: return L("Lets AI Face read contact names. Phone numbers and email addresses never reach the AIs.")
        }
    }

    /// Each feature of AI Face that needs it, and what for.
    var features: [(name: String, use: String)] {
        switch self {
        case .screen: return [(L("Screen"), L("show the part of the screen around the pointer on the board")),
                              (L("Mirroring"), L("send KakaoTalk's windows to your other Mac"))]
        case .accessibility: return [
            (L("AI access") + " › " + L("KakaoTalk"), L("let the AIs you allow read KakaoTalk chats")),
            (L("Mirroring"), L("show KakaoTalk on your other Mac and pass on its clicks and typing")),
        ]
        case .systemAudio: return [(L("Transcribe"), L("write down what this Mac plays"))]
        case .microphone: return [(L("Transcribe"), L("write down what you say"))]
        case .calendar: return [(L("AI access") + " › " + L("Calendar"), L("let the AIs you allow see and plan your schedule"))]
        case .mail: return [(L("AI access") + " › " + L("Mail"), L("let the AIs you allow read your mail"))]
        case .files: return [
            (L("Shared folders"), L("read the protected folders you share with AIs")),
            (L("Transcribe"), L("save transcripts to your chosen folder if it is protected")),
            (L("Update firmware"), L("read the sketch if the project is in Documents or another protected location")),
            (L("iCloud Drive sync"), L("sync your board expression history across Macs")),
        ]
        case .fullDisk: return [(L("AI access") + " › " + L("Messages"), L("let the AIs you allow read your messages"))]
        case .contacts: return [(L("AI access") + " › " + L("Messages"), L("show who wrote a message by name instead of number"))]
        }
    }

    /// Screen recording takes effect only after AI Face starts again.
    var restart: Bool { self == .screen }

    /// The row's button: a permission nobody has answered yet is asked for here; any other is turned
    /// on or off in System Settings, which the button opens at the right page. Screen Recording reads
    /// only as allowed or not, so until it is on, Allow… both asks and opens the page. Full Disk
    /// Access cannot be asked for, and audio is asked only by AI Face Listener.
    func asks(_ state: PermissionState) -> Bool {
        switch self {
        case .screen, .accessibility: return state != .allowed
        case .calendar, .mail, .contacts: return state == .notAsked
        case .systemAudio, .microphone, .files, .fullDisk: return false
        }
    }

    var info: String {
        allows + (restart ? " " + L("After a change, quit and reopen AI Face.") : "")
            + "\n\n" + L("Features") + "\n" + features.map { "• \($0.name) — \($0.use)" }.joined(separator: "\n")
            + "\n\n" + String(format: L("Turn it on or off in %@."), place())
    }
}

/// The permissions AI Face reads itself (the rest live in SettingsStore). Reading never asks.
final class Permissions: ObservableObject {
    static let shared = Permissions()
    /// The Privacy & Security page; `?Privacy` brings it back to the top even when a subpage is showing.
    static let privacy = "com.apple.preference.security"
    static let everything = privacy + "?Privacy"

    @Published var screen = PermissionState.other("…")
    @Published var accessibility = PermissionState.other("…")
    @Published var microphone = PermissionState.other("…")
    /// Preview renders set fixed states and must not read this Mac's.
    var fixed = false

    func refresh() {
        let screen: PermissionState = CGPreflightScreenCaptureAccess() ? .allowed : .denied
        let microphone = PermissionState.microphone(AVCaptureDevice.authorizationStatus(for: .audio))
        let accessibility: PermissionState = AXIsProcessTrusted() ? .allowed : .denied
        if self.screen != screen { self.screen = screen }
        if self.accessibility != accessibility { self.accessibility = accessibility }
        if self.microphone != microphone { self.microphone = microphone }
    }

    /// Screen Recording: the system prompt shows once; the page opens too, since later asks show nothing.
    func askScreen() {
        _ = CGRequestScreenCaptureAccess()
        open(Permission.screen.pane())
    }

    /// Accessibility: like Screen Recording, macOS's prompt shows once and the page opens too.
    func askAccessibility() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        open(Permission.accessibility.pane())
    }

    func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:" + pane) { NSWorkspace.shared.open(url) }
    }
}
