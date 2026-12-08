import Foundation

// Checks KakaoRows.swift without KakaoTalk: kakaotalk-ax's row tests (tests/message_rows.rs, MIT,
// Copyright (c) 2026 HyunSeob Lee; all names and texts fictional) ported, plus the English labels
// measured on this Mac mini's KakaoTalk 26.10.0.

func expect(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { print("FAIL line \(line): " + what); exit(1) }
}
func text(_ v: String) -> KakaoPart { KakaoPart(role: "AXStaticText", value: v) }
func body(_ v: String) -> KakaoPart { KakaoPart(role: "AXTextArea", value: v) }
let profile = KakaoPart(role: "AXButton", desc: "프로필")
let profileEN = KakaoPart(role: "AXButton", desc: "Profile")
func row(_ i: Int, _ parts: [KakaoPart], own: Bool? = nil, centered: Bool? = nil) -> KakaoRawRow {
    KakaoRawRow(index: i, parts: parts, ownSide: own, centered: centered)
}
func sep(_ i: Int, _ label: String) -> KakaoRawRow { row(i, [KakaoPart(role: "AXButton", desc: label)]) }
func s(_ v: Any?) -> String? { v as? String }
func isNull(_ v: Any?) -> Bool { v == nil || v is NSNull }

// Labels
expect(KakaoRows.labelTime("오후 10:48, 안읽음 5") == "오후 10:48", "time before unread")
expect(KakaoRows.labelTime("오전 9:05") == "오전 9:05" && KakaoRows.labelTime("안읽음 5") == nil, "time labels")
expect(KakaoRows.labelTime("2:25\u{202F}PM") == "2:25\u{202F}PM", "English time with a narrow space")
expect(KakaoRows.labelUnread("오후 10:48, 안읽음 5") == 5 && KakaoRows.labelUnread("안읽음 12") == 12, "unread")
expect(KakaoRows.labelUnread("Unread 1") == 1 && KakaoRows.labelUnread("오후 10:48") == nil, "English unread")
expect(KakaoRows.separatorDate("2026년 11월 23일 월요일") == "2026-11-23", "Korean separator")
expect(KakaoRows.separatorDate("2026년 8월 1일 토요일") == "2026-08-01", "Korean separator padding")
expect(KakaoRows.separatorDate("Monday, November 23, 2026") == "2026-11-23", "English separator")
expect(KakaoRows.separatorDate("가상 버튼") == nil, "not a separator")
expect(KakaoRows.systemNotice("가상인님이 들어왔습니다.")! == ("join", "가상인"), "join")
expect(KakaoRows.systemNotice("가상인님이 나갔습니다.")! == ("leave", "가상인"), "leave")
expect(KakaoRows.systemNotice("방장이 가상인님을 내보냈습니다.")! == ("kick", "가상인"), "kick")
expect(KakaoRows.systemNotice("가상인님이 부방장이 되었습니다.")! == ("role", "가상인"), "role")
expect(KakaoRows.systemNotice("관리자가 메시지를 가렸습니다.")!.0 == "hidden", "hidden")
expect(KakaoRows.systemNotice("메시지가 삭제되었습니다.")!.0 == "deleted", "deleted")
expect(KakaoRows.systemNotice("공지가 등록되었습니다")!.0 == "notice", "notice")
expect(KakaoRows.systemNotice("오늘 수업 자료입니다") == nil, "ordinary text")

// A profile row: sender, time, unread
var item = KakaoRows.item(row(0, [profile, text("김가상"), body("https://example.com/v"), text("오후 10:48, 안읽음 5")]))
expect(s(item["sender"]) == "김가상" && s(item["time"]) == "오후 10:48" && item["unread"] as? Int == 5
       && s(item["kind"]) == "text" && s(item["text"]) == "https://example.com/v" && item["edited"] as? Bool == false, "profile row")
item = KakaoRows.item(row(0, [profileEN, text("Alex"), body("hi"), text("2:25 PM, Unread 2")]))
expect(s(item["sender"]) == "Alex" && s(item["time"]) == "2:25 PM" && item["unread"] as? Int == 2, "English profile row")

// Edited
item = KakaoRows.item(row(0, [profile, text("김가상"), body("고친 말"), text("수정됨"), text("오후 1:02")]))
expect(s(item["sender"]) == "김가상" && s(item["text"]) == "고친 말" && item["edited"] as? Bool == true, "edited")
item = KakaoRows.item(row(1, [body("또 고침"), text("수정됨"), text("오후 1:03")]))
expect(isNull(item["sender"]) && item["edited"] as? Bool == true, "edited follow-up")

// File
item = KakaoRows.item(row(0, [profile, text("김가상"), KakaoPart(role: "AXGroup", desc: "파일"), text("가상 자료집 03.pdf"),
                              text("유효기간: ~2026. 12. 8."), text("용량: 516.5KB"), KakaoPart(role: "AXButton", desc: "저장"), text("안읽음 5")]))
let file = item["file"] as? [String: Any] ?? [:]
expect(s(item["kind"]) == "file" && s(file["name"]) == "가상 자료집 03.pdf" && s(file["size"]) == "516.5KB"
       && s(file["expires"]) == "2026-12-08" && s(item["sender"]) == "김가상" && item["unread"] as? Int == 5 && isNull(item["time"]), "file row")

// Cut messages
expect(KakaoRows.item(row(0, [body(String(repeating: "가", count: 500) + "…"), text("오후 2:00")]))["truncated"] as? Bool == true, "cut at 500")
expect(KakaoRows.item(row(0, [body(String(repeating: "가", count: 499) + "👍🏻…")]))["truncated"] as? Bool == true, "emoji kept whole")
expect(KakaoRows.item(row(0, [body(String(repeating: "가", count: 498) + "…")]))["truncated"] as? Bool == false, "short ellipsis")
expect(KakaoRows.item(row(0, [body("짧은 말…"), text("오후 2:00")]))["truncated"] as? Bool == false, "ellipsis in text")

// Notices need the centered layout; separators carry the date
var items = KakaoRows.messages([
    sep(0, "2026년 8월 1일 토요일"),
    row(1, [body("가상인님이 들어왔습니다.")], centered: true),
    row(2, [profile, text("김가상"), body("집에 왔어요")]),
    row(3, [body("저 방금 집에 들어왔습니다")], centered: false),
])
expect(s(items[0]["kind"]) == "date_separator" && s(items[0]["date"]) == "2026-08-01", "separator")
expect(s(items[1]["kind"]) == "system" && s(items[1]["systemType"]) == "join" && s(items[1]["target"]) == "가상인"
       && s(items[1]["date"]) == "2026-08-01", "notice")
expect(s(items[3]["kind"]) == "text" && s(items[3]["from"]) == "김가상" && s(items[3]["senderSource"]) == "inherited", "not centered")

// Own messages and follow-ups
items = KakaoRows.messages([
    sep(0, "2026년 8월 1일 토요일"),
    row(1, [profile, text("김가상"), body("19일로 가자")]),
    row(2, [body("어때")]),
    row(3, [body("다들"), text("오후 3:10")]),
    row(4, [body("8이나 9일 어떠누")], own: true),
    row(5, [body("나는 둘 다 돼"), text("오후 3:11")]),
    row(6, [profile, text("김가상"), body("가능은 하긴 하지"), text("오후 3:12, 안읽음 1")]),
    row(7, [KakaoPart(role: "AXImage", desc: "사진"), text("오후 3:12")], own: false),
    row(8, []),
])
func facts(_ i: Int) -> String {
    let v = items[i]
    return "\(v["isSelf"] as? Bool as Any)|\(s(v["from"]) ?? "-")|\(s(v["senderSource"]) ?? "-")|\(s(v["groupTime"]) ?? "-")"
}
expect(items.count == 8, "the empty row is left out")
expect(facts(1) == "Optional(false)|김가상|row|오후 3:10", "friend's first row: " + facts(1))
expect(facts(2) == "Optional(false)|김가상|inherited|오후 3:10", "follow-up: " + facts(2))
expect(facts(3) == "Optional(false)|김가상|inherited|오후 3:10", "follow-up with time")
expect(facts(4) == "Optional(true)|-|self_layout|오후 3:11", "own, right aligned: " + facts(4))
expect(facts(5) == "Optional(true)|-|inherited|오후 3:11", "own follow-up")
expect(facts(6) == "Optional(false)|김가상|row|오후 3:12", "friend again")
expect(facts(7) == "Optional(false)|-|not_own_layout|오후 3:12", "someone else, unknown: " + facts(7))
expect(isNull(items[2]["sender"]) && isNull(items[2]["time"]), "sender stays what the row shows")
expect((1..<8).allSatisfy { s(items[$0]["date"]) == "2026-08-01" && s(items[$0]["dateText"]) == "2026년 8월 1일 토요일" }, "dates")

// Without layout or context the sender stays unknown
items = KakaoRows.messages([row(0, [body("앞부분이 잘린 묶음")]), row(1, [body("끝")])])
expect(isNull(items[0]["isSelf"]) && isNull(items[0]["senderSource"]) && isNull(items[1]["isSelf"])
       && isNull(items[0]["date"]) && isNull(items[0]["groupTime"]), "unknown sender")

// The reader measures only group starts and notice candidates
var ctx = KakaoRows.SenderContext()
func shape(_ p: [KakaoPart]) -> KakaoRows.Shape { KakaoRows.shape(row(0, p)) }
let first = shape([body("첫 줄")])
expect(ctx.need(first) == .ownSide, "first row"); ctx.push(first, centered: nil)
let follow = shape([body("이어서"), text("오후 1:00")])
expect(ctx.need(follow) == .none, "follow-up"); ctx.push(follow, centered: nil)
expect(ctx.need(shape([body("새 묶음")])) == .ownSide, "after a time")
expect(ctx.need(shape([profile, text("김가상"), body("안녕")])) == .none, "named row")
let notice = shape([body("가상인님이 나갔습니다.")])
expect(ctx.need(notice) == .both, "notice where a group may start")
var followCtx = KakaoRows.SenderContext()
followCtx.push(shape([profile, text("김가상"), body("안녕")]), centered: nil)
expect(followCtx.need(notice) == .centered, "notice mid-group")
let separator = shape([KakaoPart(role: "AXButton", desc: "2026년 8월 1일 토요일")])
expect(ctx.need(separator) == .none, "separator"); ctx.push(separator, centered: nil)
expect(ctx.need(shape([body("날짜 뒤")])) == .ownSide, "after a separator")

// An own group starting with notice wording is still the user's
items = KakaoRows.messages([
    row(0, [profile, text("김가상"), body("확인 부탁해요"), text("오후 4:00")]),
    row(1, [body("저는 준비가 완료되었습니다")], own: true, centered: false),
    row(2, [body("바로 갈게요"), text("오후 4:01")]),
])
expect(s(items[1]["kind"]) == "text" && items[1]["isSelf"] as? Bool == true && s(items[1]["senderSource"]) == "self_layout", "own notice wording")
expect(items[2]["isSelf"] as? Bool == true && s(items[2]["senderSource"]) == "inherited" && s(items[1]["groupTime"]) == "오후 4:01", "own follow-up")

// A display name or file name that reads like metadata is only a name
item = KakaoRows.item(row(0, [profile, text("수정됨"), body("안녕")]))
expect(s(item["sender"]) == "수정됨" && item["edited"] as? Bool == false, "name 수정됨")
item = KakaoRows.item(row(0, [profile, text("안읽음 3"), body("안녕")]))
expect(s(item["sender"]) == "안읽음 3" && isNull(item["unread"]), "name 안읽음 3")
item = KakaoRows.item(row(0, [profile, text("12:30"), body("안녕"), text("오후 1:02")]))
expect(s(item["sender"]) == "12:30" && s(item["time"]) == "오후 1:02", "name 12:30")
items = KakaoRows.messages([row(0, [profile, text("12:30"), body("먼저 갈게")]), row(1, [body("이따 봐"), text("오후 1:02")])])
expect(!KakaoRows.shape(row(0, [profile, text("12:30"), body("먼저 갈게")])).hasTime && isNull(items[0]["time"])
       && s(items[1]["from"]) == "12:30" && s(items[0]["groupTime"]) == "오후 1:02", "time-like name keeps the group")
func fileRow(_ name: String, _ tail: [KakaoPart] = []) -> KakaoRawRow {
    row(1, [KakaoPart(role: "AXGroup", desc: "파일"), text(name), text("유효기간: ~2026. 12. 8."), text("용량: 1KB")] + tail)
}
item = KakaoRows.item(fileRow("수정됨"))
expect(s((item["file"] as? [String: Any])?["name"]) == "수정됨" && item["edited"] as? Bool == false, "file 수정됨")
expect(isNull(KakaoRows.item(fileRow("안읽음 3"))["unread"]), "file 안읽음 3")
expect(s(KakaoRows.item(fileRow("12:30", [text("오후 1:02")]))["time"]) == "오후 1:02", "file 12:30")
items = KakaoRows.messages([row(0, [profile, text("김가상"), body("자료 보낼게")]), fileRow("12:30"), row(2, [body("받았어?"), text("오후 1:05")])])
expect(isNull(items[1]["time"]) && s(items[2]["from"]) == "김가상" && s(items[0]["groupTime"]) == "오후 1:05", "file mid-group")

// Room list (English labels as measured, Korean as kax measured)
let en = KakaoRows.roomFacts(labels: [text("Lab group"), KakaoPart(role: "AXStaticText", value: "5", ident: "Count Label"),
                                      text("2:30\u{202F}PM"), KakaoPart(role: "AXStaticText", value: "Unread 1", ident: "_NS:138")])
expect(en.members == 5 && en.unread == 1 && en.time == "2:30\u{202F}PM", "English room row")
let ko = KakaoRows.roomFacts(labels: [text("연구실"), text("3명"), text("안읽음 12"), text("어제")])
expect(ko.members == 3 && ko.unread == 12 && ko.time == "어제", "Korean room row")
expect(KakaoRows.roomFacts(labels: [text("Mom"), text("Dec 6")]).time == "Dec 6", "month day")
expect(KakaoRows.roomFacts(labels: [text("12:30"), text("Yesterday")]).time == "Yesterday", "the name is never read")
expect(KakaoRows.splitRoomType("팀채팅, A") == ("team_chat", "A") && KakaoRows.splitRoomType("A, B") == (nil, "A, B"), "room types")
expect(KakaoRows.splitRoomType("오픈채팅, ") == (nil, "오픈채팅, "), "an empty rest is not split")

// Layout rules
expect(KakaoRows.ownSideLayout(tableX: 0, tableW: 400, x: 250, w: 135), "own bubble")
expect(!KakaoRows.ownSideLayout(tableX: 0, tableW: 400, x: 60, w: 200), "others' bubble")
expect(KakaoRows.centeredLayout(tableX: 0, tableW: 400, x: 100, w: 200) && !KakaoRows.centeredLayout(tableX: 0, tableW: 400, x: 60, w: 100), "centered")
print("kakao checks: OK")
