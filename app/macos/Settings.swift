// The settings window: toolbar tabs (General · Appearance · AI · Mirroring · History), compact cards like AI Illuminati's.
// This file holds the shared state; the tabs are in SettingsTabs.swift.
import Cocoa
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct Choice<T: Hashable>: Hashable {
    let value: T
    let label: String
}

let SAVER_TYPES: [Choice<String>] = [
    Choice(value: "sleep", label: L("Sleepy face → asleep")),
    Choice(value: "clock", label: L("Clock")),
    Choice(value: "photo", label: L("Photos")),
    Choice(value: "slideshow", label: L("Photo slideshow")),
    Choice(value: "fire", label: L("Pixel campfire")),
    Choice(value: "off", label: L("Off")),
]
// The board's clock designs, in the order of firmware/ESP32_Display/clock_faces.h.
let CLOCK_DESIGNS: [String] = [L("Classic"), L("Minimal"), L("Railway"), L("Roman numerals"), L("Numbers"),
                               L("Chronograph"), L("Rings"), L("Digital"), L("Radar"), L("Hangul words")]
let SLIDE_CHOICES: [Choice<Int>] = [
    Choice(value: 10, label: secondsText(10)), Choice(value: 30, label: secondsText(30)), Choice(value: 60, label: minutesText(1)),
    Choice(value: 300, label: minutesText(5)), Choice(value: 900, label: minutesText(15)),
]

func minutesText(_ m: Int) -> String {
    if m >= 60 && m % 60 == 0 { return String(format: L("%d h"), m / 60) }
    if m > 60 { return String(format: L("%d h %d min"), m / 60, m % 60) }
    return String(format: L("%d min"), m)
}

/// For the panel's small buttons: "5m", "25m", "1h".
func shortMinutesText(_ m: Int) -> String {
    return m >= 60 && m % 60 == 0 ? String(format: L("%dh"), m / 60) : String(format: L("%dm"), m)
}

func secondsText(_ s: Int) -> String {
    return String(format: L("%d s"), s)
}

struct OwnerStats: Equatable {
    var name = ""
    var count = 0
    var top: [String] = []            // "Happy ×3"
    var groups: [String: Int] = [:]   // emotion group -> count
}

struct TimelineEvent: Identifiable, Equatable {
    let id: Int
    let t: Double                     // seconds since 1970
    let app: String
    let name: String
}

/// One row of a week, month or year chart: a day (week, month) or a month (year).
struct PeriodRow: Identifiable, Equatable {
    let id: String                    // yyyy-MM-dd or yyyy-MM
    let label: String                 // weekday, day of the month or month
    var counts: [String: Int]         // app -> changes
    var events: [TimelineEvent] = []  // week only: that day's changes
    var start = Date()                // week only: that day's midnight
}

private let LEGACY_HISTORY_OWNERS = ["claude", "gpt", "other", "user"]
private let HISTORY_APP_ORDER = ["claude", "claude_code", "claude_legacy", "codex", "gpt", "illuminati"]
private let HISTORY_APP_NAMES = [
    "claude": L("Claude desktop"), "claude_code": "Claude Code", "claude_legacy": "Claude",
    "codex": "Codex", "gpt": "GPT", "illuminati": "AI Illuminati", "other": L("Other app"), "user": L("You"),
]

private func legacyHistoryApp(_ owner: String) -> String {
    owner == "claude" ? "claude_legacy" : owner
}

extension AppRingColors {
    func historyColor(for app: String) -> Color {
        switch app {
        case "claude_legacy": return Color(nsColor: ownerColor("claude"))
        case "gpt", "other": return Color(nsColor: ownerColor(app))
        case "user": return .gray
        default: return Color(nsColor: color(for: app))
        }
    }
}
// Emotion groups by id (from the server), with their names and colors.
let GROUP_ORDER = ["joy", "love", "wonder", "work", "stance", "oops", "rest", "sad", "tense", "angry", "body"]
let GROUP_LABEL: [String: String] = [
    "joy": L("Joy"), "love": L("Love & bond"), "wonder": L("Surprise & interest"), "work": L("Working"),
    "stance": L("Stance"), "oops": L("Oops"), "rest": L("Calm & rest"), "sad": L("Sadness"),
    "tense": L("Anxiety & tension"), "angry": L("Anger & dislike"), "body": L("Body"), "other": L("Other"),
]
let GROUP_COLOR: [String: Color] = [
    "joy": .yellow, "love": .pink, "wonder": .orange, "work": .blue, "oops": .brown, "rest": .mint,
    // Neutral silver: teal sat too close to mint ("rest"). Lighter on dark backgrounds, darker on light ones.
    "stance": Color(nsColor: NSColor(name: nil) { appearance in
        NSColor(white: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.80 : 0.45, alpha: 1)
    }),
    "sad": .indigo, "tense": .purple, "angry": .red, "body": .green,
]

struct CalendarItem: Identifiable, Hashable {
    let id: String
    let title: String
    let account: String
    var shown: Bool
    var canWrite = false   // the calendar itself accepts changes (not subscribed / read-only)
    var write = false      // the AIs may write to it
}

struct CalendarChange: Identifiable, Hashable {
    let n: Int
    let text: String
    let undone: Bool
    var id: Int { return n }
}

struct MailAccount: Identifiable, Hashable {
    let name: String
    var shown: Bool
    var send: Bool = false
    var organize: Bool = false
    var id: String { return name }
}

/// One organize call of an AI, or a draft copy AI Face moved to Trash (mail_organized.json, no text).
struct MailOrganized: Identifiable, Hashable {
    let id: String
    let at: Double
    let op: String       // mark / move / trash / cleanup
    let app: String
    let count: Int
    let target: String
    let subjects: [String]
    let undone: Bool
    let canUndo: Bool
}

/// One email an AI sent or opened as a draft (mail_sent.json, without the text).
struct MailWritten: Identifiable, Hashable {
    let id: String
    let at: Double
    let mode: String     // compose / send
    let app: String
    let to: [String]
    let subject: String
}

struct MessagesChat: Identifiable, Hashable {
    let id: String      // "c<chat ROWID>"
    let name: String
    let group: Bool
    var shown: Bool
    var rowid: Int? { return Int(id.dropFirst()) }
}

struct KakaoRoom: Identifiable, Hashable {
    let name: String    // as KakaoTalk lists it: rooms have no other id
    let group: Bool
    var shown: Bool
    var id: String { return name }
}

struct LibraryItem: Identifiable, Hashable {
    let name: String
    let mtime: Int
    var id: String { return "\(name)|\(mtime)" }
}

/// One connected AI app (connections.py): its own key, revoked by Disconnect. limitsKept: AI Face still applies
/// the per-AI limits of earlier versions to it, because its own tool rules could not be written and read back.
struct AIConnection: Identifiable, Hashable {
    let id: String
    let app: String
    let name: String
    var used: Double
    let limits: [String]
    let limitsKept: Bool

    static func featureName(_ f: String) -> String {
        switch f {
        case "calendar": return L("Calendar")
        case "calendar_write": return L("Calendar changes")
        case "mail": return L("Mail")
        case "messages": return L("Messages")
        case "whatsapp": return "WhatsApp"
        case "kakao": return L("KakaoTalk")
        case "folders": return L("Shared folders")
        case "transcripts": return L("Transcribe")
        case "awake": return L("Keep awake")
        default: return f
        }
    }
}

enum AIDetailSection: String, Equatable {
    case sharedFolders
    case calendar
    case mail
    case messages
    case whatsApp
    case kakaoTalk
    case keepAwake
    case transcribe

    var title: String {
        switch self {
        case .sharedFolders: return L("Shared folders")
        case .calendar: return L("Calendar")
        case .mail: return L("Mail")
        case .messages: return L("Messages")
        case .whatsApp: return "WhatsApp"
        case .kakaoTalk: return L("KakaoTalk")
        case .keepAwake: return L("Keep awake")
        case .transcribe: return L("Transcribe")
        }
    }
}


/// Four real updater stages; timing comes from /update, never from a simulated percentage.
struct UpdateProgress: Equatable {   // Equatable: the panel redraws only when it changes
    static var names: [String] { [L("Fetch"), L("Test"), L("Build"), L("Install")] }
    static let stages = ["fetch", "test", "build", "install"]
    let stage: Int
    let started: Double
    let stopped: Double?
    let expected: [String: Double]
    let failed: Bool
    let waiting: Bool
    let line: String
    let outputAt: Double
    let prepared: Bool
    let retryAt: Double?

    init?(_ json: [String: Any]) {
        guard let name = json["stage"] as? String, let index = Self.stages.firstIndex(of: name),
              let started = (json["started"] as? NSNumber)?.doubleValue else { return nil }
        stage = index
        self.started = started
        stopped = (json["stopped"] as? NSNumber)?.doubleValue
        expected = (json["expected"] as? [String: NSNumber] ?? [:]).mapValues { $0.doubleValue }
        failed = json["failed"] as? Bool ?? false
        waiting = json["waiting"] as? Bool ?? false
        prepared = json["prepared"] as? Bool ?? false
        retryAt = (json["retry_at"] as? NSNumber)?.doubleValue
        line = json["line"] as? String ?? ""
        outputAt = (json["output_at"] as? NSNumber)?.doubleValue ?? started
    }

    func elapsed(at now: Date) -> Double { max(0, (stopped ?? now.timeIntervalSince1970) - started) }
    func fraction(at now: Date) -> Double? {
        guard let total = expected[Self.stages[stage]], total > 0 else { return nil }
        return min(0.95, elapsed(at: now) / total)
    }
    func summary(at now: Date) -> String {
        if waiting && prepared {
            let seconds = max(0, Int(ceil((retryAt ?? now.timeIntervalSince1970) - now.timeIntervalSince1970)))
            return L("Ready · waiting to replace app") + " · " + String(format: L("checking again in %d s"), seconds)
        }
        var text = Self.names[stage] + " · " + String(format: L("%@ elapsed"), Self.duration(elapsed(at: now)))
        if failed { text += " · " + L("Failed") }
        else if waiting { text += " · " + L("Waiting") }
        else if let total = expected[Self.stages[stage]], total > elapsed(at: now) {
            text += " · " + String(format: L("about %@ left"), Self.duration(total - elapsed(at: now)))
        }
        return text
    }
    func quiet(at now: Date) -> Double? {
        let seconds = now.timeIntervalSince1970 - outputAt
        return !failed && !waiting && seconds >= 45 ? seconds : nil
    }
    static func duration(_ seconds: Double) -> String {
        let value = max(0, Int(seconds))
        return value >= 60 ? String(format: L("%d min %d s"), value / 60, value % 60)
            : String(format: L("%d s"), value)
    }
}

// MARK: - State shared by the tabs

final class SettingsStore: NSObject, ObservableObject {
    // Board
    @Published var connected = false
    @Published var port = ""
    @Published var touch = 0   // touch chip id the board reported (0: none)
    @Published var ports: [String] = []
    @Published var message = ""
    @Published var flashing = false
    @Published var firmwareBusy = false
    @Published var firmwareLog = ""
    @Published var photos: [Int] = []
    @Published var currentPhoto = -1
    @Published var boardThumbs: [Int: NSImage] = [:]
    // Screen saver (loaded once per window opening, then edited here)
    @Published var saverAfter = 10
    @Published var saverType = "sleep"
    @Published var saverClock = false
    @Published var saverSlide = 60
    @Published var clockStyle = 0   // board clock design (firmware clock_faces.h)
    // Board backlight (BLK): brightness %, off while the sleeping face shows, off at night from..to
    @Published var lightBright = 100
    @Published var lightOffSleeping = false
    @Published var lightNight = false
    @Published var lightFrom = 0
    @Published var lightTo = 7
    // Campfire weather. Draft date/hour are applied explicitly, not on each picker change.
    @Published var weatherEnabled = true
    @Published var weatherMode = "auto"
    @Published var weatherDate = Date()
    @Published var weatherHour = 20
    @Published var weatherLocation: [String: Any] = [:]
    @Published var weatherQuery = ""
    @Published var weatherLocations: [[String: Any]] = []
    @Published var weatherSearching = false
    @Published var weatherNotice = ""
    @Published var weatherDetail = ""
    var weatherLoaded = false
    // Photo library
    @Published var library: [LibraryItem] = []
    @Published var thumbs: [String: NSImage] = [:]
    @Published var sending = ""
    @Published var dropping = false   // a picture is dragged over the library
    @Published var notice = ""
    // AI apps
    @Published var claude = "off"
    @Published var codex = "off"
    @Published var codexAvailable = false
    @Published var claudeCode = "off"
    @Published var claudeCodeAvailable = false
    @Published var illuminati = "off"
    @Published var illuminatiAvailable = false
    @Published var serverPath = ""
    @Published var helperPath = ""
    @Published var connections: [AIConnection] = []
    @Published var calWrite = false   // "AI may change events": one switch, the same for every app
    // Calendar (read only): macOS permission, which AIs may read it, which calendars, details
    @Published var calAccess = ""
    @Published var calOn = true   // one switch for all AIs; the choices below are kept while off
    @Published var calendars: [CalendarItem] = []
    @Published var calClaude = true
    @Published var calGPT = false
    @Published var calDetails = false
    @Published var calWriteClaude = false
    @Published var calWriteGPT = false
    @Published var calConfirm = true
    @Published var calChanges: [CalendarChange] = []
    // Mail (read only): macOS permission, which AIs may read it, which accounts, links hidden
    @Published var mailAccess = ""
    @Published var mailOn = true
    @Published var mailAccounts: [MailAccount] = []
    @Published var mailClaude = true
    @Published var mailGPT = false
    @Published var mailHideLinks = true
    @Published var mailAll = false                // also the other mailboxes (Sent, Archive, Junk...)
    @Published var mailSend = "off"               // off / compose / send
    @Published var mailSendConnections: [String] = []
    @Published var mailSendConfirm = false
    @Published var mailWritten: [MailWritten] = []
    @Published var mailOrganize = false           // "AI may organize mail" (mark, move, trash)
    @Published var mailOrganizeConnections: [String] = []
    @Published var mailOrganized: [MailOrganized] = []
    @Published var mailAsking = false
    private var mailPermissionGeneration = 0
    // Messages (read only): Full Disk Access and Contacts, which AIs may read, which chats, codes and groups
    @Published var messagesAccess = ""
    @Published var messagesContacts = ""
    @Published var messagesOn = true
    @Published var messagesClaude = true
    @Published var messagesGPT = false
    @Published var messagesHideCodes = true
    @Published var messagesGroups = true
    @Published var messagesChats: [MessagesChat] = []
    @Published var messagesHidden: [Int] = []
    @Published var messagesLast = ""
    @Published var messagesAsking = false
    /// Newest Messages status request, and settings writes not answered yet: an older or
    /// in-between status reply would undo the checkboxes just changed.
    private var messagesGen = 0
    private var messagesWrites = 0
    // KakaoTalk (read only, through Accessibility): its state, which AIs, which rooms, codes, groups, opening rooms
    @Published var kakaoState = ""          // KakaoReader states ("ready", "kakao_not_running"...), "forwarded" on a viewing Mac
    @Published var kakaoVersion = ""
    @Published var kakaoOn = false
    @Published var kakaoClaude = true
    @Published var kakaoGPT = false
    @Published var kakaoHideCodes = true
    @Published var kakaoGroups = true
    @Published var kakaoOpenClosed = false
    @Published var kakaoRooms: [KakaoRoom] = []
    @Published var kakaoHidden: [String] = []       // new rooms on: every room but these
    @Published var kakaoShownList: [String] = []    // new rooms off: only these
    @Published var kakaoNewRooms = true
    @Published var kakaoLast = ""
    @Published var kakaoPeer = ""           // viewing Mac: the sharing Mac its calls go to
    @Published var kakaoPeerConnected = false
    @Published var kakaoPeerAIs: [String] = []
    private var kakaoGen = 0
    private var kakaoWrites = 0
    // Mirroring: this Mac's role and choices (settings.json "mirror", this Mac only)
    @Published var mirrorConfig = MirrorConfig.load()
    // Shared folders (read only): which folders, which AIs may read them
    @Published var folders: [SharedFolder] = []
    @Published var folderOn = true
    @Published var folderClaude = true
    @Published var folderGPT = false
    @Published var folderDropping = false
    @Published var folderNotice = ""
    // Transcribe (read only for AIs): which AIs may read saved transcripts
    @Published var transcriptOn = true
    @Published var transcriptClaude = true
    @Published var transcriptGPT = false
    @Published var transcriptCount = 0
    @Published var transcriptLast = ""
    @Published var transcriptBlocked = ""
    @Published var transcriptMissing = false
    var foldersChanged: ((String) -> Void)?   // the menu refreshes its list (and shows errors)
    var openBoard: (() -> Void)?        // opens the board details window
    @Published var face3dLook = Face3DLook.current.rawValue {   // the 3D face's character
        didSet {
            Face3DLook.current = Face3DLook(rawValue: face3dLook) ?? .round
            if let c = Face3DLook.current.vrm { VRMStore.fetch(c) }   // a VRM character comes down once
        }
    }
    @Published var face3dDownloads = 0   // a VRM character's download started or ended (Settings redraws)
    var openStream: (() -> Void)?       // opens the streaming test window
    var openAIDetail: ((AIDetailSection) -> Void)?   // opens the AI details auxiliary window
    @Published var activeAIDetail: AIDetailSection?
    @Published var folderShelfHover = FacePanel.showOnHover {
        didSet { if !API.preview { UserDefaults.standard.set(folderShelfHover, forKey: FacePanel.hoverKey) } }
    }
    @Published var hooks = "off"
    @Published var aiNotice = ""
    // General
    @Published var loginItem = false
    @Published var mono = false
    @Published var version = ""
    @Published var versionDetail = ""
    @Published var updateProgress: UpdateProgress?
    @Published var autoUpdate = true
    @Published var updateChannel = "stable"   // or "main": the beta channel (updater.py CHANNELS)
    @Published var updateRunning = false
    @Published var updateText = ""
    @Published var updateAvailable = false   // found by the automatic check, waits for "Update now"
    // Keep awake (lid closed)
    @Published var awakeSupported = false
    @Published var awakeReady = false
    @Published var awakeOn = false
    @Published var awakeAIOn = true        // master switch for AI keep-awake requests (MCP + Claude Code hooks)
    @Published var awakeLeft = 0
    @Published var awakeNotice = ""
    @Published var awakeCommand = false
    @Published var awakeClaude = true      // which AIs may keep the Mac awake (MCP keep_awake)
    @Published var awakeGPT = true
    // Expression history (History tab)
    @Published var historyKind = "day"   // day, week, month, year
    @Published var historyDay = Calendar.current.startOfDay(for: Date())   // any day in the period
    @Published var dayTotal = 0
    @Published var dayStats: [String: OwnerStats] = [:]
    var historyApps: [String] {
        let fixed = HISTORY_APP_ORDER + ["other", "user"]
        let manual = dayStats.keys.filter { !fixed.contains($0) }.sorted {
            let order = dayStats[$0]?.name.localizedStandardCompare(dayStats[$1]?.name ?? "") ?? .orderedSame
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }
        return (HISTORY_APP_ORDER + manual + ["other", "user"]).filter { (dayStats[$0]?.count ?? 0) > 0 }
    }
    @Published var timeline: [TimelineEvent] = []
    @Published var periodRows: [PeriodRow] = []
    @Published var historySyncOn = false
    @Published var historySyncState = "off"
    @Published var historySyncLast: Double = 0
    @Published var historyDevices: [[String: String]] = []
    @Published var historyDevice = "all"
    private var historyImported = false
    private var historyKey = ""

    private var saverLoaded = false
    private var timer: Timer?
    private var boardThumbKey = ""
    private var libraryKey = ""

    var afterChoices: [Int] {
        var list = [1, 2, 3, 5, 10, 15, 20, 30, 45, 60, 90, 120, 180]
        if !list.contains(saverAfter) { list.append(saverAfter); list.sort() }
        return list
    }

    var slideChoices: [Choice<Int>] {
        if SLIDE_CHOICES.contains(where: { $0.value == saverSlide }) { return SLIDE_CHOICES }
        return SLIDE_CHOICES + [Choice(value: saverSlide, label: secondsText(saverSlide))]
    }

    func start() {
        guard !API.preview else { return }
        saverLoaded = false
        weatherLoaded = false
        loginItem = LoginItem.enabled
        refresh()
        refreshAI()
        if timer == nil {
            let t = Timer(timeInterval: 2, target: self, selector: #selector(tickTimer), userInfo: nil, repeats: true)
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    @objc private func tickTimer() {
        refresh()
        refreshConnectionUsage()
    }

    func refresh() {
        loadWeather()
        loadHistory()
        API.shared.getJSON("status") { [weak self] json in
            guard let self = self, let s = json as? [String: Any] else { return }
            self.connected = (s["connected"] as? Bool) ?? false
            self.port = (s["port"] as? String) ?? ""
            self.touch = (s["touch"] as? NSNumber)?.intValue ?? 0
            self.ports = (s["ports"] as? [String]) ?? []
            self.message = (s["message"] as? String) ?? ""
            self.flashing = (s["flashing"] as? Bool) ?? false
            self.version = (s["version"] as? String) ?? ""
            if Bundle.main.object(forInfoDictionaryKey: "AISourceChannel") as? String == "main" {
                self.version += " Beta"   // built from main, not stable
            }
            if let revision = s["revision"] as? String, !revision.isEmpty {
                self.version += " (" + revision.prefix(7) + ")"
            }
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
            let revision = s["revision"] as? String ?? ""
            self.versionDetail = L("Build") + " " + build + (revision.isEmpty ? "" : " · " + revision)
            self.mono = (s["mono"] as? Bool) ?? false
            if let a = s["awake"] as? [String: Any] {
                self.awakeSupported = (a["supported"] as? Bool) ?? false
                self.awakeReady = (a["ready"] as? Bool) ?? false
                self.awakeOn = (a["on"] as? Bool) ?? false
                self.awakeAIOn = (a["ai_on"] as? Bool) ?? true
                self.awakeLeft = (a["left"] as? NSNumber)?.intValue ?? 0
                self.awakeCommand = (a["command"] as? Bool) ?? false
                if let apps = a["apps"] as? [String: Bool] {
                    self.awakeClaude = apps["claude"] ?? true
                    self.awakeGPT = apps["gpt"] ?? true
                }
            }
            let photos = ((s["photos"] as? [NSNumber]) ?? []).map { $0.intValue }
            let current = (s["current_photo"] as? NSNumber)?.intValue ?? -1
            if photos != self.photos { self.photos = photos }
            if current != self.currentPhoto { self.currentPhoto = current }
            if !self.saverLoaded, let saver = s["saver"] as? [String: Any] {
                self.saverLoaded = true
                self.saverAfter = (saver["after"] as? NSNumber)?.intValue ?? 10
                self.saverType = (saver["type"] as? String) ?? "sleep"
                self.saverClock = (saver["clock"] as? Bool) ?? false
                self.saverSlide = (saver["slide"] as? NSNumber)?.intValue ?? 60
                self.clockStyle = (s["clock_style"] as? NSNumber)?.intValue ?? 0
                if let l = s["light"] as? [String: Any] {
                    self.lightBright = (l["bright"] as? NSNumber)?.intValue ?? 100
                    self.lightOffSleeping = (l["off_sleeping"] as? Bool) ?? false
                    self.lightNight = (l["night"] as? Bool) ?? false
                    self.lightFrom = (l["night_from"] as? NSNumber)?.intValue ?? 0
                    self.lightTo = (l["night_to"] as? NSNumber)?.intValue ?? 7
                }
            }
            self.loadBoardThumbs()
        }
        API.shared.getJSON("update") { [weak self] json in
            guard let self = self, let u = json as? [String: Any] else { return }
            self.autoUpdate = (u["enabled"] as? Bool) ?? true
            self.updateChannel = (u["channel"] as? String) ?? "stable"
            self.updateRunning = (u["running"] as? Bool) ?? false
            self.updateText = SettingsStore.updateText(u)
            self.updateProgress = (u["progress"] as? [String: Any]).flatMap(UpdateProgress.init)
            self.updateAvailable = ["available", "failed", "waiting"].contains((u["result"] as? String) ?? "") && !self.updateRunning
        }
        API.shared.getJSON("library") { [weak self] json in
            guard let self = self, let list = json as? [[String: Any]] else { return }
            let items = list.compactMap { d -> LibraryItem? in
                guard let name = d["name"] as? String else { return nil }
                return LibraryItem(name: name, mtime: (d["mtime"] as? NSNumber)?.intValue ?? 0)
            }
            let key = items.map { $0.id }.joined(separator: "\n")
            if key != self.libraryKey {
                self.libraryKey = key
                self.library = items
                self.loadThumbs()
            }
        }
    }

    // MARK: History

    static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    var periodUnit: Calendar.Component {
        switch historyKind {
        case "week": return .weekOfYear
        case "month": return .month
        case "year": return .year
        default: return .day
        }
    }

    /// First and last day of the shown period (weeks run Monday to Sunday, as on the server).
    var periodBounds: (Date, Date) {
        var cal = Calendar(identifier: .gregorian)
        cal.firstWeekday = 2
        cal.minimumDaysInFirstWeek = 4
        let interval = cal.dateInterval(of: periodUnit == .day ? .day : periodUnit, for: historyDay)
        let start = interval?.start ?? historyDay
        let end = cal.date(byAdding: .day, value: -1, to: interval?.end ?? historyDay) ?? historyDay
        return (start, end)
    }

    var historyDayText: String {
        let f = DateFormatter()
        f.locale = APP_LOCALE
        let (start, end) = periodBounds
        switch historyKind {
        case "week":
            f.setLocalizedDateFormatFromTemplate("MMMd")
            return f.string(from: start) + " – " + f.string(from: end)
        case "month": f.setLocalizedDateFormatFromTemplate("yMMMM")
        case "year": f.setLocalizedDateFormatFromTemplate("y")
        default: f.setLocalizedDateFormatFromTemplate("MMMdE")
        }
        return f.string(from: start)
    }

    /// The shown period holds today (no "next" and no "Today" button).
    var isToday: Bool {
        let (start, end) = periodBounds
        let today = Calendar.current.startOfDay(for: Date())
        return start <= today && today <= end
    }

    func setHistoryKind(_ kind: String) {
        historyKind = kind
        historyKey = ""
        loadHistory()
    }

    func moveDay(_ steps: Int) {
        let next = Calendar.current.date(byAdding: periodUnit, value: steps, to: historyDay) ?? historyDay
        let (start, _) = periodBounds
        if steps > 0 && (Calendar.current.date(byAdding: periodUnit, value: steps, to: start) ?? next) > Date() { return }
        historyDay = Calendar.current.startOfDay(for: min(next, Date()))
        historyKey = ""
        loadHistory()
    }

    func clearHistory() {
        let alert = NSAlert()
        alert.messageText = L("Delete this Mac’s history?")
        alert.informativeText = L("This Mac’s records will be deleted locally and from iCloud when sync is on. Other devices’ records are kept. This cannot be undone.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("Delete"))
        alert.addButton(withTitle: L("Cancel"))
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        API.shared.call("history_clear") { [weak self] _, _ in
            guard let self = self else { return }
            self.historyKey = ""
            self.loadHistory()
        }
    }

    func goToday() {
        historyDay = Calendar.current.startOfDay(for: Date())
        historyKey = ""
        loadHistory()
    }

    var historySyncText: String {
        switch historySyncState {
        case "syncing": return L("Syncing…")
        case "waiting": return L("Waiting for iCloud. Saved records are still available.")
        case "ready":
            let date = Date(timeIntervalSince1970: historySyncLast)
            return L("Last checked: ") + DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .short)
        default: return L("Off")
        }
    }

    func setHistorySync(_ on: Bool) {
        var include = true
        if on && !historyImported {
            let alert = NSAlert()
            alert.messageText = L("Import existing history?")
            alert.informativeText = L("If old history was copied to several Macs before this feature, import it on only one Mac. On the other Macs, choose New records only.")
            alert.addButton(withTitle: L("Import existing"))
            alert.addButton(withTitle: L("New records only"))
            alert.addButton(withTitle: L("Cancel"))
            let result = alert.runModal()
            if result == .alertThirdButtonReturn { return }
            include = result == .alertFirstButtonReturn
        }
        API.shared.call("history_sync_settings", ["enabled": on, "import_existing": include]) { [weak self] ok, _ in
            if ok { self?.historyKey = "" }
            self?.loadHistory()
        }
    }

    func syncHistoryNow() {
        API.shared.call("history_sync_now") { [weak self] _, _ in self?.loadHistory() }
    }

    func setHistoryDevice(_ value: String) {
        historyDevice = value
        historyKey = ""
        loadHistory()
    }

    func loadHistory() {
        API.shared.getJSON("history/sync") { [weak self] json in
            guard let self = self, let s = json as? [String: Any] else { return }
            self.historySyncOn = s["enabled"] as? Bool ?? false
            self.historySyncState = s["state"] as? String ?? "off"
            self.historySyncLast = (s["last"] as? NSNumber)?.doubleValue ?? 0
            self.historyImported = s["imported"] as? Bool ?? false
            var devices = s["devices"] as? [[String: String]] ?? []
            var counts: [String: Int] = [:]
            for i in devices.indices {
                let name = devices[i]["name"] ?? "Mac"
                counts[name, default: 0] += 1
                if counts[name, default: 0] > 1 { devices[i]["name"] = name + " (\(counts[name]!))" }
            }
            self.historyDevices = devices
        }
        let day = SettingsStore.dayFormat.string(from: historyDay)
        API.shared.get("history/period?kind=" + historyKind + "&day=" + day + "&device=" + API.escape(historyDevice)) { [weak self] data in
            guard let self = self, let data = data else { return }
            let key = String(decoding: data, as: UTF8.self)
            if key == self.historyKey { return }
            self.historyKey = key
            guard let s = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any] else { return }
            self.applyHistory(s)
        }
    }

    /// Show a /history/period reply (also used by the settings preview renderer).
    func applyHistory(_ s: [String: Any]) {
        dayTotal = (s["total"] as? NSNumber)?.intValue ?? 0
        var stats: [String: OwnerStats] = [:]
        let apps = s["apps"] as? [String: Any]
            ?? Dictionary(uniqueKeysWithValues: ((s["owners"] as? [String: Any]) ?? [:]).map {
                (legacyHistoryApp($0.key), $0.value)
            })
        for (app, raw) in apps {
            let o = (raw as? [String: Any]) ?? [:]
            var st = OwnerStats()
            st.name = HISTORY_APP_NAMES[app] ?? (o["name"] as? String) ?? L("Other app")
            st.count = (o["count"] as? NSNumber)?.intValue ?? 0
            st.top = ((o["top"] as? [[String: Any]]) ?? []).map { item in
                "\((item["name"] as? String) ?? "") ×\((item["count"] as? NSNumber)?.intValue ?? 0)"
            }
            for (g, n) in (o["groups"] as? [String: Any]) ?? [:] {
                st.groups[g] = (n as? NSNumber)?.intValue ?? 0
            }
            stats[app] = st
        }
        dayStats = stats
        func events(_ list: [[String: Any]]) -> [TimelineEvent] {
            return list.enumerated().map { pair in
                let e = pair.element
                return TimelineEvent(id: pair.offset, t: (e["t"] as? NSNumber)?.doubleValue ?? 0,
                                     app: (e["app"] as? String) ?? legacyHistoryApp((e["owner"] as? String) ?? "user"),
                                     name: (e["name"] as? String) ?? "")
            }
        }
        timeline = events((s["timeline"] as? [[String: Any]]) ?? [])
        let label = DateFormatter()
        label.locale = APP_LOCALE
        let month = DateFormatter()
        month.dateFormat = "yyyy-MM"
        let kind = (s["kind"] as? String) ?? "day"
        label.setLocalizedDateFormatFromTemplate(kind == "week" ? "E" : kind == "year" ? "MMM" : "d")
        periodRows = ((s["rows"] as? [[String: Any]]) ?? []).map { r in
            let d = (r["day"] as? String) ?? ""
            let counts = (r["app_counts"] as? [String: Int]) ??
                Dictionary(uniqueKeysWithValues: LEGACY_HISTORY_OWNERS.map {
                    (legacyHistoryApp($0), (r[$0] as? NSNumber)?.intValue ?? 0)
                })
            let date = SettingsStore.dayFormat.date(from: d) ?? month.date(from: d)
            var row = PeriodRow(id: d, label: date.map { label.string(from: $0) } ?? d, counts: counts)
            if let list = r["timeline"] as? [[String: Any]] {
                row.events = events(list)
                row.counts = row.events.reduce(into: [:]) { $0[$1.app, default: 0] += 1 }
                row.start = date ?? Date()
            }
            return row
        }
    }

    // MARK: Screen saver

    func saveSaver() {
        let saver: [String: Any] = ["after": saverAfter, "type": saverType, "clock": saverClock, "slide": saverSlide]
        API.shared.call("saver", ["saver": saver]) { [weak self] ok, reply in
            if !ok { self?.notice = (reply["message"] as? String) ?? "" }
        }
    }

    var saverHint: String {
        switch saverType {
        case "sleep": return String(format: L("If the face does not change for %@, it gets sleepy; after %@ it falls asleep."),
                                    minutesText(saverAfter), minutesText(saverAfter * 2))
        case "clock": return L("If the board has never been connected to the Mac it does not know the time, so it shows the sleepy face instead.")
        case "photo": return L("Shows the selected photo. With no photos, the sleepy face is shown instead.")
        case "slideshow": return L("Shows the stored photos in turn.")
        case "fire": return L("A pixel-art campfire under the night sky, in the menu bar too.")
        default: return L("Keeps the last face.")
        }
    }

    // MARK: Photos

    private func loadThumbs() {
        for item in library where thumbs[item.id] == nil {
            API.shared.get("library/" + API.escape(item.name) + "?t=\(item.mtime)", timeout: 30) { [weak self] data in
                guard let data = data else { return }
                DispatchQueue.global(qos: .userInitiated).async {
                    let image = thumbnail(data)
                    DispatchQueue.main.async { if let image = image { self?.thumbs[item.id] = image } }
                }
            }
        }
    }

    private func loadBoardThumbs() {
        let key = photos.map { String($0) }.joined(separator: ",")
        if key == boardThumbKey { return }
        boardThumbKey = key
        for id in photos {
            API.shared.get("photo/\(id)?v=\(key.hashValue)", timeout: 10) { [weak self] data in
                guard let data = data, let text = String(data: data, encoding: .utf8),
                      let bytes = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
                      let image = imageFromBoardPhoto(bytes) else { return }
                self?.boardThumbs[id] = image
            }
        }
    }

    func forgetBoardThumbs() {
        boardThumbKey = ""
        boardThumbs = [:]
    }

    func addPictures(_ urls: [URL]) {
        let pictures = urls.filter { IMAGE_EXTENSIONS.contains($0.pathExtension.lowercased()) }
        if pictures.isEmpty {
            notice = L("Only picture files can be added.")
            return
        }
        notice = L("Adding to the library…")
        var left = pictures.count
        for url in pictures {
            guard let data = try? Data(contentsOf: url) else { left -= 1; continue }
            API.shared.addToLibrary(name: url.lastPathComponent, data: data) { [weak self] ok, message in
                guard let self = self else { return }
                left -= 1
                if !ok { self.notice = message }
                if left <= 0 {
                    if ok { self.notice = L("Added to the library. Click a photo to show it on the board.") }
                    self.refresh()
                }
            }
        }
    }

    func choosePictures() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType.image]
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { addPictures(panel.urls) }
    }

    func sendToBoard(_ item: LibraryItem) {
        guard connected else { notice = L("No board is connected. Plug one in and it connects by itself."); return }
        guard sending.isEmpty else { return }
        sending = item.id
        notice = L("Sending to the board… (takes a few seconds)")
        API.shared.get("library/" + API.escape(item.name), timeout: 30) { [weak self] data in
            guard let self = self else { return }
            guard let data = data else { self.sending = ""; self.notice = L("Could not read the photo from the library."); return }
            DispatchQueue.global(qos: .userInitiated).async {
                let photo = boardPhoto(data)
                DispatchQueue.main.async {
                    guard let photo = photo else {
                        self.sending = ""
                        self.notice = L("This picture format cannot be opened. Convert it to JPG or PNG.")
                        return
                    }
                    API.shared.call("photo", ["data": photo.base64EncodedString()], timeout: 120) { ok, reply in
                        self.sending = ""
                        self.notice = (reply["message"] as? String) ?? (ok ? L("Shown on the board.") : L("That didn't work."))
                        self.forgetBoardThumbs()
                        self.refresh()
                    }
                }
            }
        }
    }

    func showBoardPhoto(_ id: Int) {
        API.shared.call("photo_show", ["id": id]) { [weak self] _, reply in
            self?.notice = (reply["message"] as? String) ?? ""
            self?.refresh()
        }
    }

    func deleteBoardPhoto(_ id: Int) {
        API.shared.call("photo_delete", ["id": id]) { [weak self] _, reply in
            self?.notice = (reply["message"] as? String) ?? ""
            self?.forgetBoardThumbs()
            self?.refresh()
        }
    }

    func deleteFromLibrary(_ item: LibraryItem) {
        API.shared.call("library_delete", ["name": item.name]) { [weak self] _, reply in
            self?.notice = (reply["message"] as? String) ?? ""
            self?.refresh()
        }
    }

    func openLibraryFolder() {
        API.shared.call("library_open")
    }

    // MARK: AI apps

    func loadCalendar() {
        API.shared.getJSON("calendar/status") { [weak self] json in
            guard let self = self, let s = json as? [String: Any] else { return }
            self.calAccess = (s["access"] as? String) ?? ""
            self.calOn = (s["on"] as? Bool) ?? true
            let apps = (s["apps"] as? [String: Any]) ?? [:]
            self.calClaude = (apps["claude"] as? Bool) ?? true
            self.calGPT = (apps["gpt"] as? Bool) ?? false
            self.calDetails = (s["details"] as? Bool) ?? false
            let writers = (s["write_apps"] as? [String: Any]) ?? [:]
            self.calWriteClaude = (writers["claude"] as? Bool) ?? false
            self.calWriteGPT = (writers["gpt"] as? Bool) ?? false
            self.calConfirm = (s["confirm"] as? Bool) ?? true
            self.calWrite = (s["write"] as? Bool) ?? false
            self.calendars = ((s["calendars"] as? [[String: Any]]) ?? []).compactMap { c in
                guard let id = c["id"] as? String else { return nil }
                return CalendarItem(id: id, title: (c["title"] as? String) ?? id,
                                    account: (c["account"] as? String) ?? "", shown: (c["shown"] as? Bool) ?? true,
                                    canWrite: (c["writable"] as? Bool) ?? false, write: (c["write"] as? Bool) ?? false)
            }
            self.calChanges = ((s["changes"] as? [[String: Any]]) ?? []).compactMap { c in
                guard let n = (c["n"] as? NSNumber)?.intValue else { return nil }
                return CalendarChange(n: n, text: (c["text"] as? String) ?? "", undone: (c["undone"] as? Bool) ?? false)
            }
        }
    }

    func setCalendar(_ changes: [String: Any]) {
        API.shared.call("calendar_settings", ["changes": changes]) { [weak self] ok, reply in
            if !ok { self?.aiNotice = (reply["message"] as? String) ?? "" }
            else { self?.aiNotice = L("Saved. Quit that AI app (⌘Q) and open it again for the change to apply.") }
            self?.loadCalendar()
        }
    }

    func setCalendarShown(_ id: String, _ on: Bool) {
        let hidden = calendars.filter { $0.id == id ? !on : !$0.shown }.map { $0.id }
        setCalendar(["hidden": hidden])
    }

    func setCalendarWritable(_ id: String, _ on: Bool) {
        let list = calendars.filter { $0.canWrite && ($0.id == id ? on : $0.write) }.map { $0.id }
        setCalendar(["writable": list])
    }

    func undoCalendarChange(_ n: Int) {
        API.shared.call("calendar_undo", ["n": n]) { [weak self] ok, reply in
            self?.aiNotice = ok ? L("Undone.") : ((reply["message"] as? String) ?? "")
            self?.loadCalendar()
        }
    }

    func requestCalendarAccess() {
        if calAccess == "denied" || calAccess == "restricted" {
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
                NSWorkspace.shared.open(u)
            }
            return
        }
        CalendarAccess.request { [weak self] _ in
            self?.calAccess = CalendarAccess.status
            self?.loadCalendar()
        }
    }

    var calAccessText: String {
        switch calAccess {
        case "full": return L("Allowed")
        case "notDetermined": return L("Not allowed yet")
        case "denied", "restricted": return L("Denied in System Settings")
        case "writeOnly": return L("Add-only access (needs full access)")
        default: return L("Unavailable")
        }
    }

    func loadMail() {
        API.shared.getJSON("mail/status") { [weak self] json in
            guard let self = self, let s = json as? [String: Any] else { return }
            self.mailAccess = (s["access"] as? String) ?? ""
            let apps = (s["apps"] as? [String: Any]) ?? [:]
            self.mailClaude = (apps["claude"] as? Bool) ?? true
            self.mailGPT = (apps["gpt"] as? Bool) ?? false
            self.mailOn = (s["on"] as? Bool) ?? true
            self.mailHideLinks = (s["hide_links"] as? Bool) ?? true
            self.mailAccounts = ((s["accounts"] as? [[String: Any]]) ?? []).compactMap { a in
                guard let name = a["name"] as? String else { return nil }
                return MailAccount(name: name, shown: (a["shown"] as? Bool) ?? true, send: (a["send"] as? Bool) ?? false,
                                   organize: (a["organize"] as? Bool) ?? false)
            }
            self.mailAll = (s["all_mailboxes"] as? Bool) ?? false
            self.mailSend = (s["send"] as? String) ?? "off"
            self.mailSendConnections = (s["send_connections"] as? [String]) ?? []
            self.mailSendConfirm = (s["send_confirm"] as? Bool) ?? false
            self.mailWritten = ((s["sent"] as? [[String: Any]]) ?? []).compactMap { e in
                guard let id = e["id"] as? String else { return nil }
                return MailWritten(id: id, at: (e["at"] as? NSNumber)?.doubleValue ?? 0, mode: (e["mode"] as? String) ?? "",
                                   app: (e["app"] as? String) ?? "", to: (e["to"] as? [String]) ?? [],
                                   subject: (e["subject"] as? String) ?? "")
            }
            self.mailOrganize = (s["organize"] as? Bool) ?? false
            self.mailOrganizeConnections = (s["organize_connections"] as? [String]) ?? []
            self.mailOrganized = ((s["organized"] as? [[String: Any]]) ?? []).compactMap { e in
                guard let id = e["id"] as? String else { return nil }
                return MailOrganized(id: id, at: (e["at"] as? NSNumber)?.doubleValue ?? 0, op: (e["op"] as? String) ?? "",
                                     app: (e["app"] as? String) ?? "", count: (e["count"] as? NSNumber)?.intValue ?? 0,
                                     target: (e["target"] as? String) ?? "", subjects: (e["subjects"] as? [String]) ?? [],
                                     undone: (e["undone"] as? Bool) ?? false, canUndo: (e["can_undo"] as? Bool) ?? false)
            }
        }
    }

    func setMail(_ changes: [String: Any]) {
        API.shared.call("mail_settings", ["changes": changes]) { [weak self] ok, reply in
            if !ok { self?.aiNotice = (reply["message"] as? String) ?? "" }
            else { self?.aiNotice = L("Saved. Quit that AI app (⌘Q) and open it again for the change to apply.") }
            self?.loadMail()
        }
    }

    func setMailShown(_ name: String, _ on: Bool) {
        let hidden = mailAccounts.filter { $0.name == name ? !on : !$0.shown }.map { $0.name }
        setMail(["hidden": hidden])
    }

    func setMailSendAccount(_ name: String, _ on: Bool) {
        setMail(["send_accounts": mailAccounts.filter { $0.name == name ? on : $0.send }.map { $0.name }])
    }

    func setMailOrganizeAccount(_ name: String, _ on: Bool) {
        setMail(["organize_accounts": mailAccounts.filter { $0.name == name ? on : $0.organize }.map { $0.name }])
    }

    func setMailOrganizeConnection(_ id: String, _ on: Bool) {
        let known = Set(connections.map { $0.id })
        var ids = mailOrganizeConnections.filter { $0 != id && known.contains($0) }
        if on { ids.append(id) }
        setMail(["organize_connections": ids])
    }

    func undoMailChange(_ id: String) {
        aiNotice = L("Undoing…")
        API.shared.call("mail_undo", ["id": id]) { [weak self] ok, reply in
            self?.aiNotice = ok ? L("Undone.") : ((reply["message"] as? String) ?? "")
            self?.loadMail()
        }
    }

    func setMailSendConnection(_ id: String, _ on: Bool) {
        let known = Set(connections.map { $0.id })
        var ids = mailSendConnections.filter { $0 != id && known.contains($0) }
        if on { ids.append(id) }
        setMail(["send_connections": ids])
    }

    func requestMailAccess() {
        if mailAccess == "denied" {
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                NSWorkspace.shared.open(u)
            }
            return
        }
        mailAsking = true
        mailPermissionGeneration += 1
        MailAccess.request { [weak self] status in
            self?.mailAsking = false
            self?.mailAccess = status
            self?.loadMail()
        }
    }

    var mailAccessText: String {
        switch mailAccess {
        case "allowed": return L("Allowed")
        case "notDetermined": return L("Not allowed yet")
        case "denied": return L("Denied in System Settings")
        case "notRunning": return L("Open Mail to check")
        default: return L("Unavailable")
        }
    }

    // MARK: Messages (read only)

    func loadMessages() {
        messagesGen += 1
        let gen = messagesGen
        // The server checks Full Disk Access (up to 10 s); the chats are read here, below.
        API.shared.getJSON("messages/status", timeout: 15) { [weak self] json in
            guard let self = self, gen == self.messagesGen, self.messagesWrites == 0,
                  let s = json as? [String: Any] else { return }
            self.messagesAccess = (s["access"] as? String) ?? ""
            self.messagesContacts = (s["contacts"] as? String) ?? ""
            self.messagesOn = (s["on"] as? Bool) ?? true
            let apps = (s["apps"] as? [String: Any]) ?? [:]
            self.messagesClaude = (apps["claude"] as? Bool) ?? true
            self.messagesGPT = (apps["gpt"] as? Bool) ?? false
            self.messagesHideCodes = (s["hide_codes"] as? Bool) ?? true
            self.messagesGroups = (s["show_groups"] as? Bool) ?? true
            self.messagesHidden = ((s["hidden"] as? [Any]) ?? []).compactMap { ($0 as? NSNumber)?.intValue }
            self.messagesLast = (s["last"] as? String) ?? ""
            if self.messagesAccess == "allowed" { self.loadMessagesChats(gen) } else { self.messagesChats = [] }
        }
    }

    /// Refresh permission states without loading calendar lists, Mail accounts or chats.
    func loadPermissionStates() {
        calAccess = CalendarAccess.status
        if !mailAsking {
            mailPermissionGeneration += 1
            let generation = mailPermissionGeneration
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let status = MailAccess.running ? MailAccess.status() : "notRunning"
                DispatchQueue.main.async {
                    guard let self = self, generation == self.mailPermissionGeneration,
                          !self.mailAsking else { return }
                    self.mailAccess = status
                }
            }
        }
        loadMessagesAccess()
    }

    private func loadMessagesAccess() {
        let gen = messagesGen
        API.shared.getJSON("messages/status", timeout: 15) { [weak self] json in
            guard let self = self, gen == self.messagesGen, self.messagesWrites == 0 else { return }
            let s = json as? [String: Any]
            self.messagesAccess = (s?["access"] as? String) ?? "unavailable"
            self.messagesContacts = (s?["contacts"] as? String) ?? "unavailable"
        }
    }

    /// The recent chats for the hide checkboxes, read by this app itself (`AIFace --messages chats`,
    /// as the server would): the server, which any AI with the token can ask, never lists them.
    private func loadMessagesChats(_ gen: Int) {
        guard let exe = Bundle.main.executablePath else { return }
        let options: [String: Any] = ["hidden": [Int](), "hide_short": messagesHideCodes, "groups": true, "limit": 30]
        DispatchQueue.global(qos: .userInitiated).async {
            var found: [[String: Any]] = []
            let task = Process()
            task.executableURL = URL(fileURLWithPath: exe)
            task.arguments = ["--messages", "chats", "60"]
            let input = Pipe(), output = Pipe()
            task.standardInput = input
            task.standardOutput = output
            task.standardError = FileHandle.nullDevice
            if (try? task.run()) != nil {
                // SIGTERM lets a slow read remove its temporary copy of the history.
                let timer = DispatchWorkItem { if task.isRunning { task.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: timer)
                input.fileHandleForWriting.write((try? JSONSerialization.data(withJSONObject: options)) ?? Data())
                try? input.fileHandleForWriting.close()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                timer.cancel()
                found = ((try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]) ?? []
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, gen == self.messagesGen, self.messagesWrites == 0 else { return }
                self.messagesChats = found.compactMap { c in
                    guard let rowid = (c["chat"] as? NSNumber)?.intValue, let name = c["name"] as? String else { return nil }
                    let group = (c["group"] as? Bool) ?? false
                    let line = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    return MessagesChat(id: "c\(rowid)", name: String(line.prefix(80)), group: group,
                                        shown: !self.messagesHidden.contains(rowid) && (self.messagesGroups || !group))
                }
            }
        }
    }

    func setMessages(_ changes: [String: Any]) {
        if let on = changes["on"] as? Bool { messagesOn = on }
        if let apps = changes["apps"] as? [String: Bool] {
            if let v = apps["claude"] { messagesClaude = v }
            if let v = apps["gpt"] { messagesGPT = v }
        }
        if let v = changes["hide_codes"] as? Bool { messagesHideCodes = v }
        if let v = changes["show_groups"] as? Bool { messagesGroups = v }
        messagesGen += 1
        messagesWrites += 1
        API.shared.call("messages_settings", ["changes": changes]) { [weak self] ok, reply in
            guard let self = self else { return }
            self.messagesWrites -= 1
            if !ok { self.aiNotice = (reply["message"] as? String) ?? "" }
            else { self.aiNotice = L("Saved. Quit that AI app (⌘Q) and open it again for the change to apply.") }
            if self.messagesWrites == 0 { self.loadMessages() }
        }
    }

    /// Hidden chats are kept by ROWID, including ones no longer among the recent chats shown here.
    func setMessagesShown(_ chat: MessagesChat, _ on: Bool) {
        guard let rowid = chat.rowid else { return }
        var hidden = messagesHidden.filter { $0 != rowid }
        if !on { hidden.append(rowid) }
        messagesHidden = hidden
        if let i = messagesChats.firstIndex(where: { $0.id == chat.id }) { messagesChats[i].shown = on }
        setMessages(["hidden": hidden])
    }

    /// Full Disk Access cannot be asked for: open its pane; the status is read again when AI Face is active again.
    func openFullDiskAccess() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(u)
        }
    }

    func requestMessagesContacts() {
        if messagesContacts == "denied" {
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts") {
                NSWorkspace.shared.open(u)
            }
            return
        }
        messagesAsking = true
        MessagesAccess.requestContacts { [weak self] _ in
            self?.messagesAsking = false
            self?.loadMessages()
        }
    }

    var messagesAccessText: String {
        switch messagesAccess {
        case "allowed": return L("Allowed")
        case "denied": return L("Full Disk Access needed")
        case "missing": return L("No Messages history")
        default: return L("Unavailable")
        }
    }

    var messagesContactsText: String {
        switch messagesContacts {
        case "allowed": return L("Allowed")
        case "not_determined": return L("Not allowed yet")
        case "denied": return L("Denied in System Settings")
        default: return L("Unavailable")
        }
    }

    // MARK: KakaoTalk (read only)

    func loadKakao() {
        kakaoGen += 1
        let gen = kakaoGen
        // The server asks AIFace --kakao status (up to 10 s); the room names are read here, below.
        API.shared.getJSON("kakao/status", timeout: 15) { [weak self] json in
            guard let self = self, gen == self.kakaoGen, self.kakaoWrites == 0,
                  let s = json as? [String: Any] else { return }
            self.kakaoState = (s["state"] as? String) ?? ""
            self.kakaoVersion = (s["version"] as? String) ?? ""
            self.kakaoOn = (s["on"] as? Bool) ?? false
            let apps = (s["apps"] as? [String: Any]) ?? [:]
            self.kakaoClaude = (apps["claude"] as? Bool) ?? true
            self.kakaoGPT = (apps["gpt"] as? Bool) ?? false
            self.kakaoHideCodes = (s["hide_codes"] as? Bool) ?? true
            self.kakaoGroups = (s["show_groups"] as? Bool) ?? true
            self.kakaoOpenClosed = (s["open_closed"] as? Bool) ?? false
            self.kakaoNewRooms = (s["new_rooms"] as? Bool) ?? true
            self.kakaoHidden = Self.kakaoRoomList("hidden")
            self.kakaoShownList = Self.kakaoRoomList("shown")
            self.kakaoLast = (s["last"] as? String) ?? ""
            self.kakaoPeer = (s["peer"] as? String) ?? ""
            self.kakaoPeerConnected = (s["connected"] as? Bool) ?? false
            self.kakaoPeerAIs = ((s["allowed_ais"] as? [Any]) ?? []).compactMap { $0 as? String }
            if self.kakaoState == "ready" && self.kakaoOn { self.loadKakaoRooms(gen) } else { self.kakaoRooms = [] }
        }
    }

    /// Room names ("hidden" or "shown") straight from settings.json: /kakao/status, which any AI with
    /// the token can ask, does not list them.
    static func kakaoRoomList(_ key: String) -> [String] {
        guard !API.preview, let data = try? Data(contentsOf: MirrorConfig.settingsURL),
              let all = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kakao = all["kakao"] as? [String: Any] else { return [] }
        return (kakao[key] as? [Any] ?? []).compactMap { $0 as? String }
    }

    /// A room name as kakao_access.py _key keeps it: spaces folded, at most 200 characters.
    static func kakaoKey(_ name: String) -> String {
        return String(name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(200))
    }

    /// The user's choice for one room, as kakao_access.py _room_off decides it (group rooms aside).
    func kakaoRoomOn(_ name: String) -> Bool {
        let key = Self.kakaoKey(name)
        return kakaoNewRooms ? !kakaoHidden.contains(key) : kakaoShownList.contains(key)
    }

    /// The room names for the hide switches, read by this app itself (`AIFace --kakao rooms`, as the
    /// server would): the server, which any AI with the token can ask, never lists them.
    private func loadKakaoRooms(_ gen: Int) {
        guard let exe = Bundle.main.executablePath else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            var found: [[String: Any]] = []
            let task = Process()
            task.executableURL = URL(fileURLWithPath: exe)
            task.arguments = ["--kakao", "rooms"]
            let input = Pipe(), output = Pipe()
            task.standardInput = input
            task.standardOutput = output
            task.standardError = FileHandle.nullDevice
            if (try? task.run()) != nil {
                let timer = DispatchWorkItem { if task.isRunning { task.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: timer)
                input.fileHandleForWriting.write((try? JSONSerialization.data(withJSONObject: ["limit": 1000])) ?? Data())
                try? input.fileHandleForWriting.close()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                timer.cancel()
                let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                found = (reply?["rooms"] as? [[String: Any]]) ?? []
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, gen == self.kakaoGen, self.kakaoWrites == 0 else { return }
                var seen = Set<String>()
                self.kakaoRooms = found.compactMap { r in
                    guard let name = r["name"] as? String, !name.isEmpty, seen.insert(name).inserted else { return nil }
                    let group = (r["group"] as? Bool) ?? false
                    return KakaoRoom(name: String(name.prefix(200)), group: group,
                                     shown: self.kakaoRoomOn(name) && (self.kakaoGroups || !group))
                }
            }
        }
    }

    func setKakao(_ changes: [String: Any]) {
        if let on = changes["on"] as? Bool {
            kakaoOn = on
            // Accessibility is asked for the first time AI access is turned on, not before.
            if on && !AXIsProcessTrusted() && !API.preview { Permissions.shared.askAccessibility() }
        }
        if let apps = changes["apps"] as? [String: Bool] {
            if let v = apps["claude"] { kakaoClaude = v }
            if let v = apps["gpt"] { kakaoGPT = v }
        }
        if let v = changes["hide_codes"] as? Bool { kakaoHideCodes = v }
        if let v = changes["show_groups"] as? Bool { kakaoGroups = v }
        if let v = changes["open_closed"] as? Bool { kakaoOpenClosed = v }
        kakaoGen += 1
        kakaoWrites += 1
        API.shared.call("kakao_settings", ["changes": changes]) { [weak self] ok, reply in
            guard let self = self else { return }
            self.kakaoWrites -= 1
            if !ok { self.aiNotice = (reply["message"] as? String) ?? "" }
            else { self.aiNotice = L("Saved. Quit that AI app (⌘Q) and open it again for the change to apply.") }
            if self.kakaoWrites == 0 { self.loadKakao() }
        }
    }

    /// Rooms are kept by name, including ones no longer among the rooms shown here.
    func setKakaoShown(_ room: KakaoRoom, _ on: Bool) {
        setKakaoRooms([room.name], on)
    }

    /// Every room the switches below can change: with group chats off, group rooms stay as they are.
    func setKakaoAll(_ on: Bool) {
        setKakaoRooms(kakaoRooms.filter { kakaoGroups || !$0.group }.map { $0.name }, on)
    }

    /// Both lists follow every switch, so a room keeps its choice in either mode, also once it is no
    /// longer among the rooms listed here.
    private func setKakaoRooms(_ names: [String], _ on: Bool) {
        let set = Set(names)
        guard !set.isEmpty else { return }
        for i in kakaoRooms.indices where set.contains(kakaoRooms[i].name) { kakaoRooms[i].shown = on }
        let keys = names.map(Self.kakaoKey)
        let keySet = Set(keys)
        kakaoHidden = kakaoHidden.filter { !keySet.contains($0) } + (on ? [] : keys)
        kakaoShownList = kakaoShownList.filter { !keySet.contains($0) } + (on ? keys : [])
        setKakao(["hidden": kakaoHidden, "shown": kakaoShownList])
    }

    /// New rooms on: every room but the hidden ones. Off: only the rooms turned on. Switching keeps
    /// what each room is now; only rooms never switched and not listed here differ.
    func setKakaoNewRooms(_ on: Bool) {
        guard on != kakaoNewRooms else { return }
        let names = kakaoRooms.map { Self.kakaoKey($0.name) }
        let known = Set(names)
        if on {
            let shown = Set(kakaoShownList)
            kakaoHidden = kakaoHidden.filter { !known.contains($0) && !shown.contains($0) } + names.filter { !shown.contains($0) }
        } else {
            let hidden = Set(kakaoHidden)
            kakaoShownList = kakaoShownList.filter { !known.contains($0) && !hidden.contains($0) } + names.filter { !hidden.contains($0) }
        }
        kakaoNewRooms = on
        setKakao(["new_rooms": on, "hidden": kakaoHidden, "shown": kakaoShownList])
    }

    var kakaoStateText: String {
        switch kakaoState {
        case "ready": return L("Running") + (kakaoVersion.isEmpty ? "" : " · " + kakaoVersion)
        case "forwarded": return kakaoPeerConnected ? String(format: L("Passed on to %@"), kakaoPeer) : L("Not linked to the sharing Mac")
        case "kakao_not_installed": return L("KakaoTalk is not installed")
        case "kakao_not_running": return L("KakaoTalk is not running")
        case "kakao_locked": return L("The Mac is locked")
        case "kakao_no_permission": return L("No Accessibility permission")
        case "kakao_logged_out": return L("KakaoTalk is logged out")
        case "kakao_no_window": return L("KakaoTalk's window is closed")
        case "kakao_unresponsive": return L("KakaoTalk is not responding")
        case "": return "…"
        default: return L("Unavailable")
        }
    }

    // MARK: Mirroring

    /// Share asks for Screen Recording and Accessibility the first time it is picked; View and
    /// Off ask for nothing.
    func setMirrorRole(_ role: MirrorConfig.Role) {
        if role == .share && !API.preview {
            if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
            if !AXIsProcessTrusted() {
                let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
            }
        }
        setMirror(["role": role.rawValue])
    }

    func setMirror(_ changes: [String: Any]) {
        var next = mirrorConfig
        if let r = changes["role"] as? String, let role = MirrorConfig.Role(rawValue: r) { next.role = role }
        if let apps = changes["apps"] as? [String: Bool], let k = apps["kakao"] { next.kakao = k }
        if let v = changes["keep_display_on"] as? Bool { next.keepDisplayOn = v }
        if let v = changes["notify"] as? Bool { next.notify = v }
        if let v = changes["notify_preview"] as? Bool { next.notifyPreview = v }
        if let v = changes["peer"] as? String { next.peer = v }
        let before = mirrorConfig
        mirrorConfig = next
        API.shared.call("mirror_settings", ["changes": changes]) { [weak self] ok, reply in
            guard let self = self else { return }
            if ok {
                MirrorController.shared.apply(next)
            } else {
                self.mirrorConfig = before
                self.notice = (reply["message"] as? String) ?? ""
            }
        }
    }

    // MARK: Shared folders

    func applyFolders(_ s: [String: Any]) {
        folderOn = (s["on"] as? Bool) ?? true
        let apps = (s["apps"] as? [String: Any]) ?? [:]
        folderClaude = (apps["claude"] as? Bool) ?? true
        folderGPT = (apps["gpt"] as? Bool) ?? false
        folders = ((s["folders"] as? [[String: Any]]) ?? []).compactMap(SharedFolder.init)
    }

    func loadFolders() {
        API.shared.getJSON("folders/status") { [weak self] json in
            guard let self = self, let s = json as? [String: Any] else { return }
            self.applyFolders(s)
            FolderBookmarks.relocateMoved(self.folders) { [weak self] in self?.loadFolders() }
        }
    }

    private func postFolders(_ body: [String: Any], done: (([String: Any]) -> Void)? = nil) {
        API.shared.post("folders", body) { [weak self] ok, reply in
            guard let self = self else { return }
            if let s = reply["status"] as? [String: Any] { self.applyFolders(s) }
            self.folderNotice = ok ? "" : ((reply["message"] as? String) ?? L("That didn't work."))
            if ok { done?(reply) }
            self.foldersChanged?(self.folderNotice)
        }
    }

    func chooseFolders() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = L("Share")
        panel.message = L("Choose folders the AIs may read.")
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { addFolders(panel.urls) }
    }

    /// One at a time, so a big folder can ask before the next one is added.
    func addFolders(_ urls: [URL], force: Bool = false) {
        guard let url = urls.first else { return }
        var dir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &dir), dir.boolValue else {
            folderNotice = L("Only folders can be shared.")
            addFolders(Array(urls.dropFirst()))
            return
        }
        var body: [String: Any] = ["op": "add", "path": url.path, "force": force]
        if let bookmark = FolderBookmarks.make(url) { body["bookmark"] = bookmark }
        postFolders(body) { [weak self] reply in
            guard let self = self else { return }
            if let n = (reply["confirm"] as? NSNumber)?.intValue {
                let alert = NSAlert()
                alert.messageText = String(format: L("“%@” has more than %ld files"), url.lastPathComponent, n - 1)
                alert.informativeText = L("The AIs can list and search all of them. A smaller folder inside it is usually better.")
                alert.addButton(withTitle: L("Share anyway"))
                alert.addButton(withTitle: L("Cancel"))
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertFirstButtonReturn {
                    self.addFolders([url] + urls.dropFirst(), force: true)
                } else {
                    self.addFolders(Array(urls.dropFirst()))
                }
                return
            }
            if let merged = reply["merged"] as? [String], !merged.isEmpty {
                self.folderNotice = String(format: L("Now included in “%@”: %@"), (reply["added"] as? String) ?? "", merged.joined(separator: ", "))
            }
            self.addFolders(Array(urls.dropFirst()))
        }
    }

    func setFolderOn(_ folder: SharedFolder, _ on: Bool) { postFolders(["op": "on", "id": folder.id, "on": on]) }
    func removeFolder(_ folder: SharedFolder) { postFolders(["op": "remove", "id": folder.id]) }
    func setFolderAccess(_ on: Bool) {
        postFolders(["op": "all", "on": on]) { [weak self] _ in
            self?.aiNotice = L("Saved. Quit that AI app (⌘Q) and open it again for the change to apply.")
        }
    }
    func setFolderApps(_ ai: String, _ on: Bool) {
        postFolders(["op": "apps", "apps": [ai: on]]) { [weak self] _ in
            self?.aiNotice = L("Saved. Quit that AI app (⌘Q) and open it again for the change to apply.")
        }
    }

    func locateFolder(_ folder: SharedFolder) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = L("Choose")
        panel.message = String(format: L("Where is “%@” now?"), folder.name)
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var body: [String: Any] = ["op": "relocate", "id": folder.id, "path": url.path]
        if let bookmark = FolderBookmarks.make(url) { body["bookmark"] = bookmark }
        postFolders(body)
    }

    // MARK: Transcripts (read only for AIs)

    /// The Listener writes where this app's setting says; the server lets AIs read where its own
    /// setting says. If they differ (a change made while the server was not answering, a reset of
    /// either), this app's setting wins. `done(true)` after a change was saved.
    static func syncTranscriptFolder(_ status: [String: Any], done: ((Bool) -> Void)? = nil) {
        let local = UserDefaults.standard.string(forKey: Transcriber.outputFolderKey) ?? ""
        let want = Transcriber.outputFolder(for: local).resolvingSymlinksInPath().standardizedFileURL.path
        let have = URL(fileURLWithPath: (status["folder"] as? String) ?? "").resolvingSymlinksInPath().standardizedFileURL.path
        guard want != have else { done?(false); return }
        API.shared.call("transcript_settings", ["changes": ["folder": local]]) { ok, _ in done?(ok) }
    }

    func loadTranscripts(sync: Bool = true) {
        API.shared.getJSON("transcripts/status") { [weak self] json in
            guard let self = self, let s = json as? [String: Any] else { return }
            self.transcriptOn = (s["on"] as? Bool) ?? true
            let apps = (s["apps"] as? [String: Any]) ?? [:]
            self.transcriptClaude = (apps["claude"] as? Bool) ?? true
            self.transcriptGPT = (apps["gpt"] as? Bool) ?? false
            self.transcriptCount = (s["count"] as? NSNumber)?.intValue ?? 0
            self.transcriptLast = (s["last"] as? String) ?? ""
            self.transcriptBlocked = (s["blocked"] as? String) ?? ""
            self.transcriptMissing = (s["missing"] as? Bool) ?? false
            if sync {   // once: a folder the server cannot take must not make this loop
                Self.syncTranscriptFolder(s) { changed in if changed { self.loadTranscripts(sync: false) } }
            }
        }
    }

    func setTranscripts(_ changes: [String: Any], notifyRestart: Bool = true) {
        if let on = changes["on"] as? Bool { transcriptOn = on }
        if let apps = changes["apps"] as? [String: Bool] {
            if let v = apps["claude"] { transcriptClaude = v }
            if let v = apps["gpt"] { transcriptGPT = v }
        }
        API.shared.call("transcript_settings", ["changes": changes]) { [weak self] ok, reply in
            if !ok {
                self?.aiNotice = (reply["message"] as? String) ?? ""
            } else if notifyRestart {
                self?.aiNotice = L("Saved. Quit that AI app (⌘Q) and open it again for the change to apply.")
            }
            self?.loadTranscripts()
        }
    }

    func setTranscriptFolder(_ path: String) {
        setTranscripts(["folder": path], notifyRestart: false)
    }

    func refreshAI() {
        loadCalendar()
        loadTranscripts()
        API.shared.getJSON("mcp") { [weak self] json in
            guard let self = self, let s = json as? [String: Any] else { return }
            self.claude = (s["claude"] as? String) ?? "off"
            self.codex = (s["codex"] as? String) ?? "off"
            self.codexAvailable = (s["codex_available"] as? Bool) ?? false
            self.claudeCode = (s["claude_code"] as? String) ?? "off"
            self.claudeCodeAvailable = (s["claude_code_available"] as? Bool) ?? false
            self.illuminati = (s["illuminati"] as? String) ?? "off"
            self.illuminatiAvailable = (s["illuminati_available"] as? Bool) ?? false
            self.serverPath = (s["server"] as? String) ?? ""
            self.helperPath = (s["helper"] as? String) ?? ""
            self.hooks = (s["claude_code_awake"] as? String) ?? "off"
            self.connections = ((s["connections"] as? [[String: Any]]) ?? []).compactMap { c in
                guard let id = c["id"] as? String, let app = c["app"] as? String else { return nil }
                return AIConnection(id: id, app: app, name: (c["name"] as? String) ?? app,
                                    used: (c["used"] as? NSNumber)?.doubleValue ?? 0,
                                    limits: (c["limits"] as? [String]) ?? [], limitsKept: (c["limits_kept"] as? Bool) ?? false)
            }
        }
    }

    private func refreshConnectionUsage() {
        guard !connections.isEmpty else { return }
        API.shared.getJSON("mcp/usage") { [weak self] json in
            guard let self = self, let usage = json as? [String: Double] else { return }
            for index in self.connections.indices {
                let connection = self.connections[index]
                if let used = usage[connection.id], used > connection.used {
                    self.connections[index].used = used
                }
            }
        }
    }

    func connection(_ app: String) -> AIConnection? { connections.first { $0.app == app } }

    /// The user lifts a connection's old per-AI limits: only that app's own tool rules apply from now on.
    func liftLimits(_ c: AIConnection) {
        API.shared.call("mcp_lift", ["id": c.id]) { [weak self] _, _ in self?.refreshAI() }
    }

    /// Removes one connection (e.g. another app): its key stops working right away.
    func forgetConnection(_ c: AIConnection) {
        API.shared.call("mcp_forget", ["id": c.id]) { [weak self] ok, _ in
            if ok {
                AppColorWindow.dismiss(colorKey: c.id)
                AppRingColors.shared.set(nil, for: c.id)
            }
            self?.refreshAI()
        }
    }

    /// "Connect another app…": asks for the app's name, makes a new key and shows how to paste the
    /// MCP entry with it into that app (the JSON is copied; the same values as separate fields too).
    func connectOther() {
        let (ask, field) = Self.otherAppNameAlert()
        NSApp.activate(ignoringOtherApps: true)
        guard ask.runModal() == .alertFirstButtonReturn else { return }
        let typed = field.stringValue.trimmingCharacters(in: .whitespaces)
        let name = typed.isEmpty ? L("Other app") : typed
        API.shared.call("mcp_other", ["name": name]) { [weak self] ok, reply in
            guard let self = self else { return }
            self.refreshAI()
            guard ok, let entry = reply["entry"] as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: entry, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
                  let json = String(data: data, encoding: .utf8) else {
                self.aiNotice = (reply["message"] as? String) ?? ""
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(json, forType: .string)
            self.aiNotice = L("Copied the MCP settings with a new key. Paste them into that app's MCP settings.")
            NSApp.activate(ignoringOtherApps: true)
            if Self.otherAppStepsAlert(name, entry: entry, json: json).runModal() == .alertSecondButtonReturn {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(json, forType: .string)
            }
        }
    }

    /// First step of "Connect another app…": what it is for, and the app's name (shown in Connected apps).
    static func otherAppNameAlert() -> (NSAlert, NSTextField) {
        let alert = NSAlert()
        alert.messageText = L("Connect another app")
        alert.informativeText = L("For any app that can add a local (stdio) MCP server, like Cursor or LM Studio. AI Face makes a key just for that app and shows what to paste into its MCP settings.")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = L("App name, e.g. Cursor")
        alert.accessoryView = field
        alert.addButton(withTitle: L("Make key"))
        alert.addButton(withTitle: L("Cancel"))
        alert.window.initialFirstResponder = field
        return (alert, field)
    }

    /// Second step: the copied JSON, the same values as separate fields, and what to do next.
    static func otherAppStepsAlert(_ name: String, entry: [String: Any], json: String) -> NSAlert {
        let server = ((entry["mcpServers"] as? [String: Any])?.values.first as? [String: Any]) ?? [:]
        let command = (server["command"] as? String) ?? ""
        let args = ((server["args"] as? [String]) ?? []).joined(separator: " ")
        let key = ((server["env"] as? [String: String]) ?? [:])["AIFACE_KEY"] ?? ""
        let fields = [L("Name") + ":  ai-face", L("Type") + ":  stdio", L("Command") + ":  " + command,
                      L("Arguments") + ":  " + args, L("Environment variable") + ":  AIFACE_KEY = " + key]
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 440, height: 230))
        view.string = L("Copied. If the app has an mcp.json file, add this:") + "\n\n" + json + "\n\n"
            + L("If the app has fields instead, enter:") + "\n\n" + fields.joined(separator: "\n")
        view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        view.isEditable = false
        view.textContainerInset = NSSize(width: 6, height: 6)
        let scroll = NSScrollView(frame: view.frame)
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let alert = NSAlert()
        alert.messageText = String(format: L("Paste into %@’s MCP settings"), name)
        alert.informativeText = L("1. Open that app's MCP settings and paste (⌘V). If it already has mcpServers, add only the \"ai-face\" part inside it (replace an older \"ai-face\" there).\n2. Quit the app (⌘Q) and open it again.\n3. Here the row shows when it first used the key. Keep the key private; Disconnect stops it, then connect again for a new one.")
        alert.accessoryView = scroll
        alert.addButton(withTitle: L("Done"))
        alert.addButton(withTitle: L("Copy JSON again"))
        return alert
    }

    func setAI(_ target: String, on: Bool) {
        aiNotice = L("Working…")
        API.shared.call(on ? "mcp_install" : "mcp_remove", ["target": target], timeout: 90) { [weak self] _, reply in
            self?.aiNotice = (reply["message"] as? String) ?? ""
            self?.refreshAI()
        }
    }


    // MARK: Board

    func reconnect() {
        API.shared.call("connect", [:], timeout: 30) { [weak self] _, reply in
            self?.message = (reply["message"] as? String) ?? ""
            self?.refresh()
        }
    }

    func updateFirmware() {
        firmwareBusy = true
        firmwareLog = ""
        API.shared.call("firmware", [:], timeout: 1800) { [weak self] ok, reply in
            guard let self = self else { return }
            self.firmwareBusy = false
            let text = (reply["message"] as? String) ?? ""
            self.firmwareLog = ok ? "" : text
            self.message = text
            self.forgetBoardThumbs()
            self.refresh()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.refresh() }
    }

    // MARK: General

    // MARK: Automatic updates (core/aiface/updater.py)

    static func updateText(_ u: [String: Any]) -> String {
        if (u["running"] as? Bool) ?? false {
            return (u["want_install"] as? Bool) ?? false ? L("Updating to the new version…") : L("Checking for a new version…")
        }
        let detail = (u["detail"] as? String) ?? ""
        let current = (u["current"] as? String) ?? ""
        var text: String
        switch (u["result"] as? String) ?? "" {
        case "latest": text = String(format: L("Up to date (%@)"), current)
        case "updated":
            let previous = (u["previous"] as? String) ?? ""
            text = previous.isEmpty || previous == "legacy"
                ? String(format: L("Installed version (%@)"), current)
                : String(format: L("Updated: %@ → %@"), previous, current)
            if let first = (u["changes"] as? [String])?.first { text += "\n" + first }
        case "available":
            text = String(format: L("New version available (%@)"), (u["next"] as? String) ?? "")
            if let first = (u["changes"] as? [String])?.first { text += "\n" + first }
        case "installing": text = L("Installing the new version…")
        case "waiting":
            text = (u["prepared"] as? Bool ?? false)
                ? L("Update prepared · waiting for active work to finish") + "\n" + detail
                : String(format: L("New version found, waiting: %@"), detail)
        case "skipped": text = String(format: L("Not updating: %@"), detail)
        case "failed": text = String(format: L("Update failed: %@"), detail)
        case "error": text = String(format: L("Could not check: %@"), detail)
        case "unavailable": text = L("Not available (the project folder is not a git copy)")
        default: return L("Not checked yet")
        }
        if let checked = (u["checked"] as? NSNumber)?.doubleValue, checked > 0 {
            let f = DateFormatter()
            f.locale = APP_LOCALE
            f.setLocalizedDateFormatFromTemplate("MMMdjmm")
            text += "\n" + String(format: L("Last checked %@"), f.string(from: Date(timeIntervalSince1970: checked)))
        }
        return text
    }

    func setAutoUpdate(_ on: Bool) {
        autoUpdate = on
        API.shared.call("update_settings", ["enabled": on]) { [weak self] ok, reply in
            if !ok { self?.autoUpdate = !on; self?.notice = (reply["message"] as? String) ?? "" }
        }
    }

    func setUpdateChannel(_ name: String) {
        let before = updateChannel
        guard name != before else { return }
        updateChannel = name
        updateAvailable = false
        updateRunning = true
        updateText = L("Checking for a new version…")
        API.shared.call("update_channel", ["channel": name]) { [weak self] ok, reply in
            if !ok { self?.updateChannel = before; self?.updateRunning = false; self?.notice = (reply["message"] as? String) ?? "" }
        }
    }

    func checkUpdate() {
        updateRunning = true
        updateText = L("Checking for a new version…")
        API.shared.call("update_check")
    }

    func installUpdate() {
        updateRunning = true
        updateAvailable = false
        updateText = L("Updating to the new version…")
        API.shared.call("update_install")
    }

    func saveLight() {
        let light: [String: Any] = ["bright": lightBright, "off_sleeping": lightOffSleeping, "night": lightNight,
                                    "night_from": lightFrom, "night_to": lightTo]
        API.shared.call("light", ["light": light]) { [weak self] ok, reply in
            if !ok { self?.notice = (reply["message"] as? String) ?? "" }
        }
    }

    func setClockStyle(_ style: Int) {
        let old = clockStyle
        clockStyle = style
        API.shared.call("clock_style", ["style": style]) { [weak self] ok, reply in
            if !ok { self?.clockStyle = old; self?.notice = (reply["message"] as? String) ?? "" }
        }
    }

    func setMono(_ on: Bool) {
        mono = on
        API.shared.call("style", ["mono": on]) { [weak self] ok, reply in
            if !ok { self?.mono = !on; self?.notice = (reply["message"] as? String) ?? "" }
        }
    }

    func setLogin(_ on: Bool) {
        LoginItem.enabled = on
        loginItem = LoginItem.enabled
    }

    var awakeStatus: String {
        if !awakeReady { return L("Not set up") }
        if !awakeOn { return L("Turned off") }
        if awakeLeft <= 0 { return L("Turned on") }
        return String(format: L("On · %ld:%02ld left"), awakeLeft / 3600, awakeLeft % 3600 / 60)
    }

    /// Opens the setup script in Terminal; remove: the one that only removes it (Remove…).
    func setUpAwake(remove: Bool = false) {
        API.shared.call("awake_setup", ["remove": remove]) { [weak self] ok, reply in
            if !ok { self?.notice = (reply["message"] as? String) ?? "" }
        }
    }

    /// Turn all AI keep-awake requests (MCP + Claude Code hooks) on or off. Applies right away.
    func setAwakeAI(_ on: Bool) {
        awakeAIOn = on
        API.shared.call("awake_settings", ["on": on]) { [weak self] ok, reply in
            if !ok {
                self?.awakeAIOn = !on
                self?.aiNotice = (reply["message"] as? String) ?? ""
            } else {
                self?.refresh()
            }
        }
    }

    /// Which AIs may keep the Mac awake through MCP. Applies right away (no restart).
    func setAwakeApps(_ ai: String, _ on: Bool) {
        switch ai {
        case "claude": awakeClaude = on
        default: awakeGPT = on
        }
        API.shared.call("awake_settings", ["apps": [ai: on]]) { [weak self] ok, reply in
            if !ok { self?.aiNotice = (reply["message"] as? String) ?? "" }
        }
    }

    func openDataFolder() {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AI Face")
        NSWorkspace.shared.open(folder)
    }

    func revealApp() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
}

/// Open at login: the app itself as a login item (System Settings → General → Login Items →
/// Open at Login, with its name and icon).
///
/// Older versions used a LaunchAgent instead. macOS showed that one as a bare "AIFace / exec"
/// background item: it can only link a LaunchAgent to its app through a developer Team ID,
/// which a self-built app does not have. refresh() moves such a setup to a real login item.
enum LoginItem {
    static var legacyAgent: String {
        return NSHomeDirectory() + "/Library/LaunchAgents/local.aiface.plist"
    }

    static func refresh() {
        guard FileManager.default.fileExists(atPath: legacyAgent) else { return }
        try? FileManager.default.removeItem(atPath: legacyAgent)
        enabled = true
    }

    static var enabled: Bool {
        get { return SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                NSLog("AI Face: login item: \(error.localizedDescription)")
            }
            if newValue && SMAppService.mainApp.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        }
    }
}

// The tabs themselves are in SettingsTabs.swift.

// MARK: - Window

/// Opening the window or a tab must not put the cursor in its first text field (the weather
/// place): macOS focuses it by itself, which looks like something is waiting for typing.
final class SettingsTabs: NSTabViewController {
    static func unfocus(_ window: NSWindow?) {
        DispatchQueue.main.async { window?.makeFirstResponder(nil) }
    }

    /// macOS keeps typing in a text field when the user clicks empty space, a label or a card.
    /// A click anywhere but a text field ends it; the click itself still goes through.
    static func clickMonitor(for window: NSWindow) -> Any? {
        return NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak window] event in
            guard let window, event.window === window, window.firstResponder is NSText else { return event }
            var view = window.contentView?.hitTest(event.locationInWindow)
            while let v = view {
                if v is NSText || (v as? NSTextField)?.isEditable == true { return event }
                view = v.superview
            }
            window.makeFirstResponder(nil)
            return event
        }
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        SettingsTabs.unfocus(view.window)
    }
}

final class SettingsWindowController: NSObject, NSWindowDelegate {
    let store = SettingsStore()
    private var window: NSWindow?
    private var boardWindow: NSWindow?
    private var aiDetailWindow: NSWindow?
    private var clickMonitor: Any?

    static let size = NSSize(width: 334, height: 460)
    static let aiDetailSize = NSSize(width: 440, height: 540)

    private func tab<V: View>(_ content: V, _ title: String, _ symbol: String) -> NSTabViewItem {
        let size = SettingsWindowController.size
        let host = NSHostingController(rootView: content.frame(width: size.width, height: size.height))
        // A fixed size: otherwise the hosting view sizes itself from its content's ideal width.
        host.sizingOptions = []
        host.view.frame = NSRect(origin: .zero, size: size)
        host.preferredContentSize = size
        host.title = title
        let item = NSTabViewItem(viewController: host)
        item.label = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        return item
    }

    func show() {
        if window == nil {
            let tabs = SettingsTabs()
            tabs.tabStyle = .toolbar
            tabs.addTabViewItem(tab(GeneralTab(store: store), L("General"), "gearshape"))
            tabs.addTabViewItem(tab(AppearanceTab(store: store), L("Appearance"), "paintbrush"))
            tabs.addTabViewItem(tab(AITab(store: store), L("AI"), "sparkles"))
            tabs.addTabViewItem(tab(MirrorTab(store: store), L("Mirroring"), "rectangle.on.rectangle"))
            tabs.addTabViewItem(tab(HistoryTab(store: store), L("History"), "chart.bar"))
            let w = NSWindow(contentViewController: tabs)
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.setContentSize(SettingsWindowController.size)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
            store.openBoard = { [weak self] in self?.showBoard() }
            store.openStream = { StreamTestWindow.shared.show() }
            store.openAIDetail = { [weak self] section in self?.showAIDetail(section) }
        }
        if clickMonitor == nil, let window { clickMonitor = SettingsTabs.clickMonitor(for: window) }
        store.start()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        SettingsTabs.unfocus(window)
    }

    /// Board details in a window of their own, beside the settings window.
    func showBoard() {
        if boardWindow == nil {
            let size = NSSize(width: SettingsWindowController.size.width, height: 560)
            let host = NSHostingController(rootView: BoardDetails(store: store).frame(width: size.width, height: size.height))
            host.sizingOptions = []
            let w = NSWindow(contentViewController: host)
            w.title = L("Board")
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.setContentSize(size)
            w.isReleasedWhenClosed = false
            w.delegate = self
            if let frame = window?.frame {
                w.setFrameTopLeftPoint(NSPoint(x: frame.maxX + 12, y: frame.maxY))
            } else {
                w.center()
            }
            boardWindow = w
        }
        boardWindow?.makeKeyAndOrderFront(nil)
    }

    /// AI feature details in a single roomy, resizable window beside Settings.
    func showAIDetail(_ section: AIDetailSection) {
        store.activeAIDetail = section
        switch section {
        case .sharedFolders: store.loadFolders()
        case .calendar: store.loadCalendar()
        case .mail: store.loadMail()
        case .messages: store.loadMessages()
        case .whatsApp: WhatsAppStore.shared.load()
        case .kakaoTalk: store.loadKakao()
        case .keepAwake: store.refresh(); store.refreshAI()
        case .transcribe: store.loadTranscripts()
        }
        if aiDetailWindow == nil {
            let size = SettingsWindowController.aiDetailSize
            let host = NSHostingController(rootView: AIDetailWindowView(store: store))
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(size)
            w.minSize = NSSize(width: 400, height: 380)
            w.maxSize = NSSize(width: 640, height: 820)
            w.isReleasedWhenClosed = false
            w.delegate = self
            if let frame = window?.frame {
                var x = frame.maxX + 12
                var y = frame.maxY
                if let screen = window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
                    if x + size.width > screen.maxX {
                        x = max(screen.minX + 8, frame.minX - size.width - 12)
                    }
                    y = min(y, screen.maxY)
                }
                w.setFrameTopLeftPoint(NSPoint(x: x, y: y))
            } else {
                w.center()
            }
            aiDetailWindow = w
        }
        aiDetailWindow?.title = section.title
        aiDetailWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        // The store keeps polling while any settings window is still open.
        let closed = notification.object as? NSWindow
        if closed === window {
            AppColorWindow.dismiss()
            if let monitor = clickMonitor {
                NSEvent.removeMonitor(monitor)
                clickMonitor = nil
            }
        }
        if closed === aiDetailWindow {
            store.activeAIDetail = nil
        }
        let anyVisible = [window, boardWindow, aiDetailWindow].contains { $0 !== closed && $0?.isVisible == true }
        if !anyVisible { store.stop() }
    }
}


// MARK: - History tab

/// A count in at most four characters: 999, 1.0K, 9.9K, 10K, 999K, 1.0M … 999T, then 1e15.
/// Rounds down so 999,999 never shows as 1000K; the exact number goes in the tooltip.
func compactCount(_ n: Int) -> String {
    if n < 0 { return "-" + compactCount(-n) }
    if n < 1000 { return "\(n)" }
    for (i, unit) in ["K", "M", "B", "T"].enumerated() {
        let scale = Int(pow(1000.0, Double(i + 1)))
        if n < scale * 1000 {
            let v = n / scale
            return v < 10 ? "\(v).\(n % scale * 10 / scale)\(unit)" : "\(v)\(unit)"
        }
    }
    var e = Int(log10(Double(n)))
    if n / Int(pow(10.0, Double(e))) == 0 { e -= 1 }   // log10 of a Double can round up near 10^e
    return "\(n / Int(pow(10.0, Double(e))))e\(e)"
}

/// A compact count kept on one line, as wide as the widest compact form so columns don't shift.
struct CountText: View {
    let count: Int
    var font: Font = .system(size: 12, weight: .semibold)

    var body: some View {
        Text("888M").font(font).monospacedDigit().hidden()
            .overlay(alignment: .trailing) {
                Text(compactCount(count)).font(font).monospacedDigit().lineLimit(1).fixedSize()
            }
            .help(count.formatted())
            .accessibilityElement()
            .accessibilityLabel(count.formatted())
    }
}

struct GroupBar: View {
    let groups: [String: Int]
    let total: Int

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 1) {
                ForEach(GROUP_ORDER + ["other"], id: \.self) { g in
                    let n = groups[g] ?? 0
                    if n > 0 {
                        Rectangle().fill(GROUP_COLOR[g] ?? .gray)
                            .frame(width: max(2, geo.size.width * CGFloat(n) / CGFloat(max(1, total)) - 1))
                            .help("\(GROUP_LABEL[g] ?? g) \(n)")
                    }
                }
            }
        }
        .frame(height: 14)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

struct Legend: View {
    var shown: Set<String>? = nil   // only these groups (nil: all)

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 78), spacing: 6)], alignment: .leading, spacing: 4) {
            ForEach(GROUP_ORDER.filter { shown?.contains($0) ?? true }, id: \.self) { g in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2).fill(GROUP_COLOR[g] ?? .gray).frame(width: 9, height: 9)
                    Text(GROUP_LABEL[g] ?? g).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
    }
}

/// One day's changes as ticks along 24 hours, in the color of who chose the face.
struct TimelineTicks: View {
    let events: [TimelineEvent]
    let day: Date
    var height: CGFloat = 30
    @ObservedObject private var colors = AppRingColors.shared

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.08))
                ForEach(events) { e in
                    let x = geo.size.width * CGFloat(max(0, min(86400, e.t - day.timeIntervalSince1970)) / 86400)
                    Rectangle().fill(colors.historyColor(for: e.app))
                        .frame(width: 2, height: max(2, geo.size.height - 6))
                        .offset(x: min(geo.size.width - 2, x))
                        .help(e.name)
                }
            }
        }
        .frame(height: height)
    }
}

struct HourLabels: View {
    var body: some View {
        HStack {
            ForEach(["0", "6", "12", "18", "24"], id: \.self) { label in
                Text(label + ":00").font(.system(size: 9)).foregroundStyle(.secondary)
                if label != "24" { Spacer() }
            }
        }
    }
}

/// The day view: 24 hours left to right.
struct TimelineStrip: View {
    let events: [TimelineEvent]
    let day: Date

    var body: some View {
        VStack(spacing: 3) {
            TimelineTicks(events: events, day: day)
            HourLabels()
        }
    }
}

/// The week view: one 24-hour strip per day, so habits by time of day line up.
struct WeekTimeline: View {
    let rows: [PeriodRow]

    var body: some View {
        VStack(spacing: 4) {
            ForEach(rows) { r in
                HStack(spacing: 6) {
                    Text(r.label).font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 24, alignment: .leading)
                    TimelineTicks(events: r.events, day: r.start, height: 14)
                    CountText(count: r.events.count, font: .system(size: 9)).foregroundStyle(.secondary)
                        .opacity(r.events.isEmpty ? 0 : 1)
                }
            }
            HStack(spacing: 6) {
                Spacer().frame(width: 24)
                HourLabels()
                CountText(count: 0, font: .system(size: 9)).hidden()
            }
        }
    }
}

/// Changes per day (month view) or per month (year view), stacked by who chose the face.
struct BarChart: View {
    let rows: [PeriodRow]
    let apps: [String]
    var labelEvery = 1     // label every n-th bar (and the last); a month has too many for all
    @ObservedObject private var colors = AppRingColors.shared

    var body: some View {
        let totals = rows.map { $0.counts.values.reduce(0, +) }
        let most = max(1, totals.max() ?? 1)
        let spacing: CGFloat = rows.count > 12 ? 2 : 5
        return HStack(alignment: .bottom, spacing: spacing) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, r in
                VStack(spacing: 3) {
                    if rows.count <= 12 {
                        Text(totals[index] > 0 ? compactCount(totals[index]) : "").font(.system(size: 9)).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.7)
                    }
                    VStack(spacing: 0) {
                        ForEach(apps.reversed(), id: \.self) { app in
                            let n = r.counts[app] ?? 0
                            if n > 0 {
                                Rectangle().fill(colors.historyColor(for: app))
                                    .frame(height: 70 * CGFloat(n) / CGFloat(most))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 70, alignment: .bottom)
                    .background(Rectangle().fill(Color.secondary.opacity(0.06)))
                    .help("\(r.label): \(totals[index].formatted())")
                    Text(index % labelEvery == 0 || index == rows.count - 1 ? r.label : " ")
                        .font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                        .frame(width: rows.count > 12 ? 4 : nil)
                }
            }
        }
    }
}
