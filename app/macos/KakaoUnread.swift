// The sharing Mac's unread counts for the viewing Mac (the panel's badge and its notifications):
// every 3 s while someone views and KakaoTalk is ready, the first rows of the main window's room
// list read through accessibility, the same way the AIs' reads do (KakaoReader.rooms). Reading
// never opens a room or marks anything read, and nothing on KakaoTalk's screen changes: when the
// main window shows another tab the last counts stay. One read at a time on its own queue.
import Foundation

final class KakaoUnread {
    static let interval: TimeInterval = 3
    static let rows = 40

    /// Main thread: {total, rooms: [{name, unread, preview?}]} when it changed.
    var onChange: (([String: Any]) -> Void)?
    private(set) var last: [String: Any]?
    private let queue = DispatchQueue(label: "local.aiface.kakao-unread")
    private var timer: Timer?
    private var busy = false

    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in self?.read() }
        read()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func read() {
        guard !busy, KakaoState.shared.value == .ready, let running = KakaoApp.running else { return }
        busy = true
        let pid = running.processIdentifier
        queue.async { [weak self] in
            let ax = KakaoAX(pid: pid, perRequest: 1, stall: 4, total: 8)
            let found = try? KakaoReader.rooms(ax, limit: Self.rows, mayChange: false)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                guard self.timer != nil, let found else { return }
                let next = Self.payload(found.rooms.map { ($0.title, $0.unread ?? 0, $0.preview) })
                if !NSDictionary(dictionary: next).isEqual(to: self.last ?? [:]) {
                    self.last = next
                    self.onChange?(next)
                }
            }
        }
    }

    /// The rooms with unread messages, most recent first, and their sum.
    static func payload(_ rooms: [(name: String, unread: Int, preview: String?)]) -> [String: Any] {
        let unread = rooms.filter { $0.unread > 0 }
        return ["total": unread.reduce(0) { $0 + $1.unread },
                "rooms": unread.prefix(30).map { r -> [String: Any] in
                    var o: [String: Any] = ["name": String(r.name.prefix(200)), "unread": r.unread]
                    if let p = r.preview, !p.isEmpty { o["preview"] = String(p.prefix(300)) }
                    return o
                }]
    }
}
