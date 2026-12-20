// Mail (the Mail app, through Apple events). Two parts, like Calendar.swift:
// - MailAccess: the macOS "AI Face may control Mail" permission, asked from the settings window.
// - MailCLI: `AIFace --mail <command>` prints JSON and exits. The Python server runs this for
//   the AIs (core/aiface/mail_access.py); being the app binary started by the app, the Apple
//   events count as AI Face's. Reading never moves, deletes or marks mail as read (reading `content`
//   does not mark a message read). Writing (compose / send) and organizing (mark / move / copy) run only
//   when mail_access.py allowed it (the user's switches, accounts, connected apps, limits; a one-time
//   ticket per call); the texts come as handler arguments, never pasted into script source, and what Mail
//   is about to send is read back and compared first. Nothing here deletes mail for good: mail only moves
//   to its account's Trash.
import Cocoa
import CryptoKit
import UserNotifications

enum MailAccess {
    static let bundleID = "com.apple.mail"

    static var running: Bool {
        return !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    /// allowed / notDetermined / denied / notRunning / unknown. ask = show the macOS question
    /// (blocks until the user answers; not on the main thread).
    static func status(ask: Bool = false) -> String {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        guard let desc = target.aeDesc else { return "unknown" }
        switch AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, ask) {
        case noErr: return "allowed"
        case -1744: return "notDetermined"   // errAEEventWouldRequireUserConsent
        case -1743: return "denied"          // errAEEventNotPermitted
        case -600: return "notRunning"       // procNotFound
        default: return "unknown"
        }
    }

    /// Opens Mail in the background (hidden) and waits until it runs.
    static func launch(timeout: Double = 20) -> Bool {
        if running { return true }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return false }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
        let end = Date().addingTimeInterval(timeout)
        while !running && Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        if running { Thread.sleep(forTimeInterval: 1.5) }   // let it answer Apple events
        return running
    }

    /// From the settings window: open Mail if needed, then ask macOS (on a background queue).
    static func request(_ done: @escaping (String) -> Void) {
        DispatchQueue.global().async {
            _ = launch()
            let result = status(ask: true)
            DispatchQueue.main.async { done(result) }
        }
    }
}

enum MailCLI {
    static func output(_ object: Any) -> Int32 {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return 1 }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write("\n".data(using: .utf8)!)
        return 0
    }

    /// A string as an AppleScript literal.
    static func quote(_ s: String) -> String {
        return "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func run(script: String) -> (NSAppleEventDescriptor?, String?) {
        var error: NSDictionary?
        let result = NSAppleScript(source: script)?.executeAndReturnError(&error)
        if let e = error {
            return (nil, ((e[NSAppleScript.errorNumber] as? NSNumber)?.stringValue ?? "") + " "
                    + ((e[NSAppleScript.errorMessage] as? String) ?? ""))
        }
        return (result, nil)
    }

    static func list(_ d: NSAppleEventDescriptor?) -> [NSAppleEventDescriptor] {
        guard let d = d, d.numberOfItems > 0 else { return [] }
        return (1...d.numberOfItems).compactMap { d.atIndex($0) }
    }

    static func strings(_ d: NSAppleEventDescriptor?) -> [String] {
        return list(d).compactMap { $0.stringValue }
    }

    // Every message in every account's inbox ("mailboxes of inbox"), as lists per property. Variable
    // names carry an "m" prefix: plain words like "dates" are Mail terms inside the tell block.
    static func messagesScript(hidden: [String]) -> String {
        return """
        tell application "Mail"
            set hiddenNames to {\(hidden.map(quote).joined(separator: ", "))}
            set out to {}
            repeat with mb in (mailboxes of inbox)
                set acct to ""
                try
                    set acct to name of account of mb
                end try
                if hiddenNames does not contain acct then
                    -- "every message" is fast (a few seconds for 12,000 messages); "whose" searches and
                    -- ranges like "messages 1 thru 50" are many times slower. Old ones are dropped in Swift.
                    set mIds to id of every message of mb
                    set mSubs to subject of every message of mb
                    set mFroms to sender of every message of mb
                    set mDates to date received of every message of mb
                    set mSeen to read status of every message of mb
                    set mFlags to flagged status of every message of mb
                    set c to count of mIds
                    if (count of mSubs) = c and (count of mFroms) = c and (count of mDates) = c and (count of mSeen) = c and (count of mFlags) = c then
                        set end of out to {acct, mIds, mSubs, mFroms, mDates, mSeen, mFlags}
                    else
                        -- mail arrived in between: the lists do not line up
                        set end of out to {acct, {}, {}, {}, {}, {}, {}, "shifted"}
                    end if
                end if
            end repeat
            return out
        end tell
        """
    }

    // A mailbox's path inside its account ("Projects/2026"), the same in every script here. Gmail's own
    // mailboxes sit in "[Gmail]", which Mail calls a container, not a mailbox ("[Gmail]/All Mail").
    static let boxPathHandler = """
    on boxPath(mb)
        tell application "Mail"
            set p to name of mb
            set c to mb
            repeat 12 times
                try
                    set c to container of c
                    if class of c is not mailbox and class of c is not container then exit repeat
                    set p to (name of c) & "/" & p
                on error
                    exit repeat
                end try
            end repeat
            return p
        end tell
    end boxPath

    on localBoxes()
        tell application "Mail"
            set found to {}
            repeat with mb in (every mailbox)
                set hasAccount to true
                try
                    get name of account of mb
                on error
                    set hasAccount to false
                end try
                if not hasAccount then set end of found to contents of mb
            end repeat
            return found
        end tell
    end localBoxes

    on boxesOf(acctName)
        tell application "Mail"
            if acctName is "\(localAccount)" then return my localBoxes()
            return every mailbox of account acctName
        end tell
    end boxesOf

    -- Every mailbox of the accounts not hidden: {account name, mailbox}.
    on targetsOf(hiddenNames)
        tell application "Mail"
            set targets to {}
            -- Fetch the names first: "repeat with x in (name of every account)" inside this tell block
            -- leaves x as a reference Mail cannot turn into text (error -1700).
            set acctNames to name of every account
            repeat with acctRef in acctNames
                set acctName to contents of acctRef
                if hiddenNames does not contain acctName then
                    repeat with mb in (every mailbox of account acctName)
                        set end of targets to {acctName, contents of mb}
                    end repeat
                end if
            end repeat
            if hiddenNames does not contain "\(localAccount)" then
                repeat with mb in my localBoxes()
                    set end of targets to {"\(localAccount)", contents of mb}
                end repeat
            end if
            return targets
        end tell
    end targetsOf

    -- Mail's own inbox / Sent / Drafts / Junk / Trash mailboxes as {keys "account<tab>path", kinds}.
    on specialBoxes()
        tell application "Mail"
            set sKeys to {}
            set sKinds to {}
            repeat with pair in {{"inbox", inbox}, {"sent", sent mailbox}, {"drafts", drafts mailbox}, {"junk", junk mailbox}, {"trash", trash mailbox}}
                try
                    repeat with mb in (mailboxes of (item 2 of pair))
                        set acct to "\(localAccount)"
                        try
                            set acct to name of account of mb
                        end try
                        set end of sKeys to acct & tab & my boxPath(mb)
                        set end of sKinds to item 1 of pair
                    end repeat
                end try
            end repeat
            return {sKeys, sKinds}
        end tell
    end specialBoxes

    -- The path, not the name, decides: a folder "Old/INBOX" is not the inbox.
    on kindOf(k, sList)
        set sKeys to item 1 of sList
        repeat with i from 1 to count of sKeys
            if item i of sKeys is k then return item i of (item 2 of sList)
        end repeat
        return "other"
    end kindOf
    """

    static let localAccount = "On My Mac"

    // Every mailbox ("Read all mailboxes"), step 1: only the ids of its messages (cheap: 1.6 s for every
    // Google folder, real Mail 2026-12-19). Gmail shows a label as a folder holding the same message under
    // the same id, so these lists tell mail_access.py every mailbox of a message and which mailboxes to read
    // in full. A mailbox that refuses its messages (Exchange and Gmail "Notes", error -1728) comes back
    // with its error number instead, never stopping the others.
    static func idsScript(hidden: [String]) -> String {
        return boxPathHandler + """

        tell application "Mail"
            set sList to my specialBoxes()
            set out to {}
            repeat with t in my targetsOf({\(hidden.map(quote).joined(separator: ", "))})
                set acct to item 1 of t
                set mb to item 2 of t
                set mPath to my boxPath(mb)
                set boxKind to my kindOf(acct & tab & mPath, sList)
                set mErr to ""
                set mIds to {}
                try
                    set mIds to id of every message of mb
                on error number errNum
                    set mErr to errNum as text
                end try
                set end of out to {acct, mPath, boxKind, mIds, mErr}
            end repeat
            return out
        end tell
        """
    }

    // Step 2: the mailboxes mail_access.py picked ("account<tab>path"), read in full: the same lists as
    // messagesScript plus the path, its kind and, for sent mail and drafts, the send dates and recipients
    // (the sender is the user there). A mailbox that fails is marked "failed", never dropped quietly.
    static func othersScript(hidden: [String], wanted: [String]) -> String {
        return boxPathHandler + """

        tell application "Mail"
            set wantedKeys to {\(wanted.map(quote).joined(separator: ", "))}
            set sList to my specialBoxes()
            set out to {}
            repeat with t in my targetsOf({\(hidden.map(quote).joined(separator: ", "))})
                set acct to item 1 of t
                set mb to item 2 of t
                set mPath to my boxPath(mb)
                set k to acct & tab & mPath
                if wantedKeys contains k then
                    set boxKind to my kindOf(k, sList)
                    set mOk to false
                    try
                        set mIds to id of every message of mb
                        set mSubs to subject of every message of mb
                        set mFroms to sender of every message of mb
                        set mDates to date received of every message of mb
                        set mSeen to read status of every message of mb
                        set mFlags to flagged status of every message of mb
                        set mOk to true
                    end try
                    if mOk then
                        set mSent to {}
                        set mTos to {}
                        if boxKind is "sent" or boxKind is "drafts" then
                            try
                                with timeout of 30 seconds
                                    set mSent to date sent of every message of mb
                                    set mTos to address of to recipients of every message of mb
                                end timeout
                            end try
                        end if
                        set c to count of mIds
                        if (count of mSubs) = c and (count of mFroms) = c and (count of mDates) = c and (count of mSeen) = c and (count of mFlags) = c then
                            set end of out to {acct, mIds, mSubs, mFroms, mDates, mSeen, mFlags, mPath, boxKind, mSent, mTos}
                        else
                            -- mail arrived in between: the lists do not line up
                            set end of out to {acct, {}, {}, {}, {}, {}, {}, mPath, boxKind, {}, {}, "shifted"}
                        end if
                    else
                        set end of out to {acct, {}, {}, {}, {}, {}, {}, mPath, boxKind, {}, {}, "failed"}
                    end if
                end if
            end repeat
            return out
        end tell
        """
    }

    // The mailboxes, for checking what "Read all mailboxes" would read: account, path, message count.
    static func mailboxesScript(hidden: [String]) -> String {
        return boxPathHandler + """

        tell application "Mail"
            set hiddenNames to {\(hidden.map(quote).joined(separator: ", "))}
            set out to {}
            set acctNames to (name of every account) & {"\(localAccount)"}
            repeat with acctRef in acctNames
                set acctName to contents of acctRef
                if hiddenNames does not contain acctName then
                    repeat with mb in my boxesOf(acctName)
                        set n to -1   -- a folder that refuses its messages (see othersScript)
                        try
                            set n to count of messages of mb
                        end try
                        set end of out to {acctName, my boxPath(mb), n}
                    end repeat
                end if
            end repeat
            return out
        end tell
        """
    }

    // Finds one message: in the account's inbox (box "") or in the mailbox with that path.
    static let findHandler = """
    on findMessage(rAccount, rBox, rId)
        tell application "Mail"
            if rBox is "" then
                set boxes to {}
                repeat with mb in (mailboxes of inbox)
                    set acct to ""
                    try
                        set acct to name of account of mb
                    end try
                    if acct is rAccount then set end of boxes to contents of mb
                end repeat
            else if rBox is "*" then
                set boxes to my boxesOf(rAccount)   -- moved since the list: any mailbox of the account
            else
                set boxes to {}
                repeat with mb in my boxesOf(rAccount)
                    if my boxPath(mb) is rBox then set end of boxes to contents of mb
                end repeat
            end if
            repeat with mb in boxes
                try
                    set m to «class mssg» id rId of mb
                    get subject of m
                    return m
                on error
                    -- no "whose" search over every mailbox: 26 s for Gmail's All Mail alone
                    if rBox is not "*" then
                        try
                            set m to (first message of mb whose id is rId)
                            return m
                        end try
                    end if
                end try
            end repeat
            error "not_found" number 404
        end tell
    end findMessage
    """

    // A direct reference by id first («class mssg» is Mail's message class: written as "message id N"
    // it would read as the Message-ID header property). "whose" searches are slow in large inboxes
    // (see messagesScript) and stay only as the fallback. Headers come first; the text and attachment
    // names then each get a time limit (Mail may still be downloading a new message, and the headers
    // alone are better than no answer). Mail answers one request at a time, so after the text timed
    // out the attachment names are not asked for.
    static func readScript(account: String, id: Int, box: String) -> String {
        return boxPathHandler + "\n" + findHandler + """

        tell application "Mail"
            set m to my findMessage(\(quote(account)), \(quote(box)), \(id))
            set mHead to {subject of m, sender of m, date received of m, address of to recipients of m, address of cc recipients of m}
            set mText to ""
            set mState to "ok"
            try
                with timeout of 25 seconds
                    set mText to content of m
                end timeout
            on error
                set mState to "missing"
            end try
            set attNames to {}
            if mState is "ok" then
                try
                    with timeout of 10 seconds
                        set attNames to name of every mail attachment of m
                    end timeout
                end try
            end if
            set mBox to ""
            try
                set mBox to my boxPath(mailbox of m)
            end try
            return mHead & {mText, attNames, mState, mBox}
        end tell
        """
    }

    // Organizing (and the draft copy cleanup after writing). Plain values go in and out: a message is found
    // again by its account, mailbox path and id (else its Message-ID header in that mailbox) in every call,
    // since a reference handed back to Swift cannot be used again (see writeScript). Steps only move or copy
    // a message to another mailbox of its account, or set its read / flagged status.
    static let organizeHandlers = """
    on aiface_box(acctName, wanted)
        tell application "Mail"
            repeat with mb in my boxesOf(acctName)
                if my boxPath(mb) is wanted then return contents of mb
            end repeat
        end tell
        error "no_mailbox" number 405
    end aiface_box

    on aiface_ids(acctName, mPath)
        tell application "Mail"
            return id of every message of (my aiface_box(acctName, mPath))
        end tell
    end aiface_ids

    on aiface_find(acctName, mPath, mId, mMsgId)
        if mId > 0 then
            try
                set m to my findMessage(acctName, mPath, mId)
                if mMsgId is "" then return m
                tell application "Mail" to set foundMsgId to message id of m
                if foundMsgId is mMsgId then return m
            end try
        end if
        if mMsgId is not "" and mPath is not "" and mPath is not "*" then
            tell application "Mail"
                with timeout of 60 seconds
                    return first message of (my aiface_box(acctName, mPath)) whose message id is mMsgId
                end timeout
            end tell
        end if
        error "not_found" number 404
    end aiface_find

    -- {id, Message-ID, subject, read, flagged, to addresses}
    on aiface_info(acctName, mPath, mId, mMsgId)
        set m to my aiface_find(acctName, mPath, mId, mMsgId)
        tell application "Mail"
            set mTo to {}
            try
                set mTo to address of every to recipient of m
            end try
            set foundMsgId to ""
            try
                set foundMsgId to message id of m
            end try
            return {id of m, foundMsgId, subject of m, read status of m, flagged status of m, mTo}
        end tell
    end aiface_info

    on aiface_text(acctName, mPath, mId)
        set m to my aiface_find(acctName, mPath, mId, "")
        tell application "Mail"
            with timeout of 10 seconds
                return content of m
            end timeout
        end tell
    end aiface_text

    -- mKind: move / copy to the mailbox at destPath, or mark (mRead / mFlag: "keep", "true" or "false")
    on aiface_step(acctName, mPath, mId, mMsgId, mKind, destPath, mRead, mFlag)
        set m to my aiface_find(acctName, mPath, mId, mMsgId)
        tell application "Mail"
            if mKind is "mark" then
                if mRead is not "keep" then set read status of m to (mRead is "true")
                if mFlag is not "keep" then set flagged status of m to (mFlag is "true")
            else if mKind is "copy" then
                duplicate m to (my aiface_box(acctName, destPath))
            else if mKind is "move" then
                move m to (my aiface_box(acctName, destPath))
            end if
        end tell
        return true
    end aiface_step

    -- The account's Drafts and Trash paths (from Mail's own drafts / trash mailboxes).
    on aiface_special(acctName)
        set sList to my specialBoxes()
        set sKeys to item 1 of sList
        set dPath to ""
        set tPath to ""
        repeat with i from 1 to count of sKeys
            set k to item i of sKeys
            if k starts with (acctName & tab) then
                set sKind to item i of (item 2 of sList)
                if sKind is "drafts" and dPath is "" then set dPath to text ((count of acctName) + 2) thru -1 of k
                if sKind is "trash" and tPath is "" then set tPath to text ((count of acctName) + 2) thru -1 of k
            end if
        end repeat
        return {dPath, tPath}
    end aiface_special
    """

    static let organizeScript = boxPathHandler + "\n" + findHandler + "\n" + organizeHandlers

    // Writing. Two handler calls on one script object: build the message (a new one, or Mail's reply to
    // one message, with its recipients replaced by the checked ones), read back what Mail now holds,
    // then send it / show it, or close it unsent when it differs from what was asked. Between the calls
    // the message travels as its number: a reference handed back to Swift loses "of application Mail"
    // and cannot be used again (error -1728, checked with the real Mail).
    static let writeScript = boxPathHandler + "\n" + findHandler + "\n" + organizeHandlers + """

    on aiface_build(mAccount, mTo, mCc, mSubject, mBody, mVisible, rAccount, rBox, rId)
        tell application "Mail"
            try
                set acc to account mAccount
                set addrs to email addresses of acc
            on error
                error "no_account" number 502
            end try
            if (count of addrs) = 0 then error "no_address" number 501
            set mSender to item 1 of addrs
            try
                set fullName to full name of acc
                if fullName is not missing value and fullName is not "" then set mSender to fullName & " <" & (item 1 of addrs) & ">"
            end try
            if rId > 0 then
                set orig to my findMessage(rAccount, rBox, rId)
            end if
        end tell
        -- From here on a compose window is open: a step that fails closes it again.
        set msg to missing value
        try
            tell application "Mail"
                if rId > 0 then
                    set msg to reply orig opening window mVisible
                    delete every to recipient of msg
                    delete every cc recipient of msg
                    delete every bcc recipient of msg
                    set subject of msg to mSubject
                    set content of msg to mBody
                else
                    set msg to make new outgoing message with properties {subject:mSubject, content:mBody, visible:mVisible}
                end if
                set sender of msg to mSender
                tell msg
                    repeat with a in mTo
                        make new to recipient at end of to recipients with properties {address:(contents of a)}
                    end repeat
                    repeat with a in mCc
                        make new cc recipient at end of cc recipients with properties {address:(contents of a)}
                    end repeat
                end tell
                set mContent to ""   -- unreadable text stays "": a send then stops as "the text differs"
                try
                    set mContent to content of msg as text
                end try
                set mAttached to 0
                try
                    set mAttached to count of mail attachments of msg
                end try
                return {id of msg, sender of msg, address of every to recipient of msg, address of every cc recipient of msg, count of bcc recipients of msg, subject of msg, item 1 of addrs, mContent, mAttached}
            end tell
        on error e number n
            if msg is not missing value then
                try
                    tell application "Mail" to close msg saving no
                end try
            end if
            error e number n
        end try
    end aiface_build

    on aiface_finish(mId, mSend)
        tell application "Mail"
            set msg to outgoing message id mId
            if mSend then
                return send msg
            end if
            set visible of msg to true
            activate
            return true
        end tell
    end aiface_finish

    on aiface_discard(mId)
        tell application "Mail"
            set msg to outgoing message id mId
            try
                close msg saving no
            on error
                try
                    delete msg
                end try
            end try
        end tell
        return true
    end aiface_discard
    """

    /// A four-character Apple event code (the OpenScripting constants live in Carbon, not imported here).
    static func fourCC(_ s: String) -> UInt32 {
        return s.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    /// Calls one handler of a compiled script with plain values as its arguments (no quoting needed).
    static func call(_ script: NSAppleScript, _ handler: String, _ params: [NSAppleEventDescriptor]) -> (NSAppleEventDescriptor?, String?) {
        let list = NSAppleEventDescriptor.list()
        for (i, p) in params.enumerated() { list.insert(p, at: i + 1) }
        let event = NSAppleEventDescriptor(eventClass: fourCC("ascr"), eventID: fourCC("psbr"),   // kASAppleScriptSuite, kASSubroutineEvent
                                           targetDescriptor: NSAppleEventDescriptor.currentProcess(),
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setDescriptor(NSAppleEventDescriptor(string: handler.lowercased()), forKeyword: fourCC("snam"))   // keyASSubroutineName
        event.setDescriptor(list, forKeyword: keyDirectObject)
        var error: NSDictionary?
        let result = script.executeAppleEvent(event, error: &error)
        if let e = error {
            return (nil, ((e[NSAppleScript.errorNumber] as? NSNumber)?.stringValue ?? "") + " "
                    + ((e[NSAppleScript.errorMessage] as? String) ?? ""))
        }
        return (result, nil)
    }

    static func descriptor(_ items: [String]) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        for (i, s) in items.enumerated() { list.insert(NSAppleEventDescriptor(string: s), at: i + 1) }
        return list
    }

    static func address(_ s: String) -> String {
        // "Name <a@b.c>" -> a@b.c
        if let l = s.lastIndex(of: "<"), let r = s.lastIndex(of: ">"), l < r {
            return String(s[s.index(after: l)..<r]).trimmingCharacters(in: .whitespaces).lowercased()
        }
        return s.trimmingCharacters(in: .whitespaces).lowercased()
    }

    static func plain(_ s: String) -> String {
        return s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00a0}", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The server allowed this write: its one-time ticket (mail-tickets/<sha256 of the message JSON>, made
    /// just before) and the user's switches in settings.json. So running `AIFace --mail send` by hand, or
    /// from another program, does nothing. nil = allowed, else the error to print.
    static func allowedByServer(_ data: Data, send: Bool, account: String, check: Bool = false) -> String? {
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let ticket = Deployment.support.appendingPathComponent("mail-tickets/" + hash)
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: ticket.path),
              let made = attrs[.modificationDate] as? Date, abs(made.timeIntervalSinceNow) < 120,
              (try? String(contentsOf: ticket, encoding: .utf8)) == (check ? "check" : send ? "send" : "compose") else { return "not_allowed" }
        try? fm.removeItem(at: ticket)   // one use
        guard let settings = (try? JSONSerialization.jsonObject(with: Data(contentsOf: MirrorConfig.settingsURL))) as? [String: Any],
              let mail = settings["mail"] as? [String: Any], mail["on"] as? Bool != false else { return "not_allowed" }
        let level = mail["send"] as? String ?? "off"
        if send {
            let accounts = mail["send_accounts"] as? [String] ?? []
            let hidden = mail["hidden"] as? [String] ?? []
            return level == "send" && accounts.contains(account) && !hidden.contains(account) ? nil : "not_allowed"
        }
        return level == "compose" || level == "send" ? nil : "not_allowed"
    }

    static let maxRecipients = 10
    static let maxBody = 20000
    static let maxOrganize = 20

    static func str(_ s: String) -> NSAppleEventDescriptor { return NSAppleEventDescriptor(string: s) }
    static func int(_ n: Int) -> NSAppleEventDescriptor { return NSAppleEventDescriptor(int32: Int32(truncatingIfNeeded: n)) }

    /// The ids of one mailbox; nil when Mail would not list them (never read as "empty": everything would
    /// then look new).
    static func ids(_ script: NSAppleScript, _ account: String, _ path: String) -> Set<Int>? {
        let (r, err) = call(script, "aiface_ids", [str(account), str(path)])
        if err != nil || r == nil { return nil }
        return Set(list(r).map { Int($0.int32Value) })
    }

    /// A message just moved to `dest`: its new id there (Mail gives a moved message a new id; Gmail may keep
    /// it). Found by the Message-ID header among the ids new since `before` (only one new one when the header
    /// is missing). nil when it did not show up within `wait` seconds.
    static func relocate(_ script: NSAppleScript, _ account: String, _ dest: String, before: Set<Int>, msgid: String,
                         oldId: Int, wait: Double = 8) -> Int? {
        let end = Date().addingTimeInterval(wait)
        repeat {
            guard let now = ids(script, account, dest) else { Thread.sleep(forTimeInterval: 0.3); continue }
            var fresh = now.subtracting(before).sorted(by: >)
            if now.contains(oldId) && !fresh.contains(oldId) { fresh.append(oldId) }
            if msgid.isEmpty {
                if now.subtracting(before).count == 1 { return fresh[0] }
            } else {
                for id in fresh {
                    let (info, _) = call(script, "aiface_info", [str(account), str(dest), int(id), str("")])
                    if info?.atIndex(2)?.stringValue == msgid { return id }
                }
            }
            Thread.sleep(forTimeInterval: 0.3)
        } while Date() < end
        return nil
    }

    /// Exchange keeps a copy of every message a script builds in the account's Drafts, however it is closed and
    /// also after a send (real Mail 2026-12-19 / 20). Copies new since `before` with the same subject and the
    /// same recipients, or none and the same text (the copy is saved when the message is made, before its
    /// recipients are added), go to the account's Trash (never deleted for good); the server logs them and the
    /// user can undo it. One message builds one copy, so at most one is moved; nothing is moved when the
    /// Drafts list could not be read before or now. Looks for `wait` seconds at most.
    static func cleanDrafts(_ script: NSAppleScript, account: String, special: (String, String), before: Set<Int>?,
                            subject: String, to: [String], body: String, wait: Double) -> [[String: Any]] {
        let (drafts, trash) = special
        guard let before = before, !drafts.isEmpty, !trash.isEmpty else { return [] }
        var cleaned: [[String: Any]] = []
        var looked = Set<Int>()
        let end = Date().addingTimeInterval(wait)
        repeat {
            guard let now = ids(script, account, drafts) else { break }
            for id in now.subtracting(before).subtracting(looked).sorted() where cleaned.isEmpty {
                looked.insert(id)
                let (info, _) = call(script, "aiface_info", [str(account), str(drafts), int(id), str("")])
                guard let i = info, i.atIndex(3)?.stringValue == subject else { continue }
                let gotTo = Set(strings(i.atIndex(6)).map(address))
                if gotTo != Set(to.map(address)) {
                    let (text, _) = call(script, "aiface_text", [str(account), str(drafts), int(id)])
                    guard gotTo.isEmpty, let t = text?.stringValue, plain(t) == plain(body) else { continue }
                }
                let msgid = i.atIndex(2)?.stringValue ?? ""
                guard let inTrash = ids(script, account, trash) else { continue }
                let (_, err) = call(script, "aiface_step", [str(account), str(drafts), int(id), str(msgid), str("move"),
                                                            str(trash), str("keep"), str("keep")])
                if err != nil { continue }
                let newId = relocate(script, account, trash, before: inTrash, msgid: msgid, oldId: id, wait: 4)
                cleaned.append(["account": account, "box": drafts, "id": id, "to_box": trash, "new_id": newId ?? 0,
                                "msgid": msgid, "subject": subject])
            }
            if !cleaned.isEmpty { break }
            Thread.sleep(forTimeInterval: 0.5)
        } while Date() < end
        return cleaned
    }

    static func special(_ script: NSAppleScript, _ account: String) -> (String, String) {
        let (r, _) = call(script, "aiface_special", [str(account)])
        return (r?.atIndex(1)?.stringValue ?? "", r?.atIndex(2)?.stringValue ?? "")
    }

    /// The server allowed this organize call (its ticket says "organize") and the user's switches allow it
    /// now, or it is the user's Undo from the settings window (ticket "undo"). nil = allowed.
    static func allowedToOrganize(_ data: Data, why: String, account: String) -> String? {
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let ticket = Deployment.support.appendingPathComponent("mail-tickets/" + hash)
        let fm = FileManager.default
        guard why == "organize" || why == "undo",
              let attrs = try? fm.attributesOfItem(atPath: ticket.path),
              let made = attrs[.modificationDate] as? Date, abs(made.timeIntervalSinceNow) < 120,
              (try? String(contentsOf: ticket, encoding: .utf8)) == why else { return "not_allowed" }
        try? fm.removeItem(at: ticket)   // one use
        if why == "undo" { return nil }
        guard let settings = (try? JSONSerialization.jsonObject(with: Data(contentsOf: MirrorConfig.settingsURL))) as? [String: Any],
              let mail = settings["mail"] as? [String: Any], mail["on"] as? Bool != false,
              mail["organize"] as? Bool == true,
              (mail["organize_accounts"] as? [String] ?? []).contains(account),
              !(mail["hidden"] as? [String] ?? []).contains(account) else { return "not_allowed" }
        return nil
    }

    /// organize: {why: organize | undo, account, items: [{box, id, msgid, steps: [[move|copy|mark, path]],
    /// read?, flagged?}]} on stdin (mail_access.py plans the steps). Prints {results: [{ok, box, id, msgid,
    /// subject, read, flagged (before), error}]}, one per item; a step that fails stops that item only.
    static func organize() -> Int32 {
        let stdin = FileHandle.standardInput.readDataToEndOfFile()
        guard let o = (try? JSONSerialization.jsonObject(with: stdin)) as? [String: Any],
              let why = o["why"] as? String, let account = o["account"] as? String, !account.isEmpty,
              let items = o["items"] as? [[String: Any]], (1...maxOrganize).contains(items.count) else {
            return output(["error": "bad_request"])
        }
        let kinds: Set<String> = ["move", "copy", "mark"]
        for item in items {
            guard let steps = item["steps"] as? [[String]], (1...3).contains(steps.count),
                  steps.allSatisfy({ $0.count == 2 && kinds.contains($0[0]) }) else { return output(["error": "bad_request"]) }
        }
        if let refused = allowedToOrganize(stdin, why: why, account: account) { return output(["error": refused]) }
        guard let script = NSAppleScript(source: organizeScript) else { return output(["error": "script"]) }
        var compileError: NSDictionary?
        if !script.compileAndReturnError(&compileError) {
            return output(["error": "script", "message": (compileError?[NSAppleScript.errorMessage] as? String) ?? ""])
        }
        var known: [String: Set<Int>] = [:]   // ids of the mailboxes moved into, kept up to date
        var results: [[String: Any]] = []
        for item in items {
            var box = item["box"] as? String ?? "", id = item["id"] as? Int ?? 0, msgid = item["msgid"] as? String ?? ""
            let (info, infoErr) = call(script, "aiface_info", [str(account), str(box), int(id), str(msgid)])
            guard infoErr == nil, let i = info else {
                results.append(["ok": false, "error": infoErr ?? "not_found"]); continue
            }
            id = Int(i.atIndex(1)?.int32Value ?? Int32(id))
            msgid = i.atIndex(2)?.stringValue ?? msgid
            var result: [String: Any] = ["subject": i.atIndex(3)?.stringValue ?? "", "read": i.atIndex(4)?.booleanValue ?? false,
                                         "flagged": i.atIndex(5)?.booleanValue ?? false, "msgid": msgid]
            var problem: String? = nil
            for step in item["steps"] as? [[String]] ?? [] {
                let flag = { (key: String) -> String in
                    guard let v = item[key] as? Bool else { return "keep" }
                    return v ? "true" : "false"
                }
                let before = step[0] == "move" ? (known[step[1]] ?? ids(script, account, step[1]) ?? []) : []
                let (_, err) = call(script, "aiface_step", [str(account), str(box), int(id), str(msgid), str(step[0]),
                                                            str(step[1]), str(flag("read")), str(flag("flagged"))])
                if let err = err { problem = err; break }
                if step[0] == "move" {
                    let newId = relocate(script, account, step[1], before: before, msgid: msgid, oldId: id)
                    box = step[1]
                    id = newId ?? 0   // unknown: later steps and Undo find it by its Message-ID in that mailbox
                    known[step[1]] = before.union(newId.map { [$0] } ?? [])
                }
            }
            result["box"] = box
            result["id"] = id
            if let problem = problem {
                result["ok"] = false
                result["error"] = problem
            } else {
                result["ok"] = true
            }
            results.append(result)
        }
        return output(["results": results])
    }

    /// compose | send, the message as JSON on stdin:
    /// {account, to: [..], cc: [..], subject, body, reply: {account, box, id}?}.
    /// check: a dry run for tools/tests/mail_live.py (its own ticket, the compose level): builds the
    /// message, reads it back and always closes it unsaved; nothing is shown for long, kept or sent.
    static func write(send: Bool, check: Bool = false) -> Int32 {
        let stdin = FileHandle.standardInput.readDataToEndOfFile()
        guard let m = (try? JSONSerialization.jsonObject(with: stdin)) as? [String: Any],
              let account = m["account"] as? String, !account.isEmpty,
              let to = m["to"] as? [String],
              let subject = m["subject"] as? String, let body = m["body"] as? String else {
            return output(["error": "usage"])
        }
        let cc = (m["cc"] as? [String]) ?? []
        // mail_access.py checked all of this; checked again here so this command alone cannot do more.
        if to.isEmpty || to.count + cc.count > maxRecipients || body.count > maxBody
            || subject.contains(where: { $0.isNewline }) || (to + cc).contains(where: { $0.contains(where: { $0.isNewline || $0 == "," }) }) {
            return output(["error": "bad_message"])
        }
        if let refused = allowedByServer(stdin, send: send && !check, account: account, check: check) { return output(["error": refused]) }
        let reply = m["reply"] as? [String: Any]
        guard let script = NSAppleScript(source: writeScript) else { return output(["error": "script"]) }
        var compileError: NSDictionary?
        if !script.compileAndReturnError(&compileError) {
            return output(["error": "script", "message": (compileError?[NSAppleScript.errorMessage] as? String) ?? ""])
        }
        // The account's Drafts before building: a copy Mail keeps there (Exchange) is the one new id afterwards.
        let boxes = special(script, account)
        let draftsBefore: Set<Int>? = boxes.0.isEmpty || boxes.1.isEmpty ? nil : ids(script, account, boxes.0)
        let clean = { (wait: Double) in
            cleanDrafts(script, account: account, special: boxes, before: draftsBefore, subject: subject, to: to,
                        body: body, wait: wait)
        }
        let (built, err) = call(script, "aiface_build", [
            NSAppleEventDescriptor(string: account), descriptor(to), descriptor(cc),
            NSAppleEventDescriptor(string: subject), NSAppleEventDescriptor(string: body),
            // Always with a window, also when sending: a new message made hidden can be neither closed
            // nor deleted by script (checked with the real Mail), so a mismatch could not be discarded.
            NSAppleEventDescriptor(boolean: true),
            NSAppleEventDescriptor(string: (reply?["account"] as? String) ?? ""),
            NSAppleEventDescriptor(string: (reply?["box"] as? String) ?? ""),
            NSAppleEventDescriptor(int32: Int32((reply?["id"] as? Int) ?? 0)),
        ])
        if let err = err {
            let kind = err.hasPrefix("404") ? "not_found" : err.hasPrefix("501") ? "no_address"
                : err.hasPrefix("502") ? "no_account" : "script"
            return output(["error": kind, "message": err, "cleaned": clean(2)])
        }
        guard let b = built, let msg = b.atIndex(1), msg.descriptorType == typeSInt32 else { return output(["error": "script"]) }
        let sender = b.atIndex(2)?.stringValue ?? ""
        let gotTo = Set(strings(b.atIndex(3)).map(address)), gotCc = Set(strings(b.atIndex(4)).map(address))
        let bcc = Int(b.atIndex(5)?.int32Value ?? 0)
        let gotSubject = b.atIndex(6)?.stringValue ?? ""
        let own = (b.atIndex(7)?.stringValue ?? "").lowercased()
        let gotBody = b.atIndex(8)?.stringValue ?? ""
        let attached = Int(b.atIndex(9)?.int32Value ?? 0)
        // Sending: exactly the checked text (no quoted original or signature added unseen). A compose
        // window is seen by the user before anything leaves.
        let same = gotTo == Set(to.map(address)) && gotCc == Set(cc.map(address)) && bcc == 0 && attached == 0
            && address(sender) == own && gotSubject == subject && (!send || plain(gotBody) == plain(body))
        if check {
            let (_, discardErr) = call(script, "aiface_discard", [msg])
            return output(["ok": discardErr == nil, "same": same, "body_same": plain(gotBody) == plain(body),
                           "sender": sender, "to": gotTo.sorted(), "subject": gotSubject, "bcc": bcc,
                           "attachments": attached, "discard_error": discardErr ?? "", "cleaned": clean(4)] as [String: Any])
        }
        if !same {
            _ = call(script, "aiface_discard", [msg])
            let textDiffers = send && plain(gotBody) != plain(body)
            return output(["error": "mismatch", "message": "Mail did not take the message as asked (sender \(sender), "
                           + "to \(gotTo.sorted()), cc \(gotCc.sorted()), bcc \(bcc), attachments \(attached)"
                           + (gotSubject == subject ? "" : ", subject \"\(gotSubject)\"")
                           + (textDiffers ? ", the text differs (a signature or quoted text added?)" : "") + "); nothing was sent.",
                           "cleaned": clean(4)])
        }
        let (done, finishErr) = call(script, "aiface_finish", [msg, NSAppleEventDescriptor(boolean: send)])
        if let finishErr = finishErr { return output(["error": "script", "message": finishErr]) }
        if send && done?.booleanValue != true { return output(["error": "not_sent"]) }
        // A compose window stays the user's (its draft too); after a send the copy is not needed any more.
        var cleaned: [[String: Any]] = []
        if send {
            cleaned = clean(4)
        }
        return output(["ok": true, "sender": sender, "cleaned": cleaned])
    }

    static func prepare() -> String? {
        if !MailAccess.launch() { return "no_mail" }
        let s = MailAccess.status()
        return s == "allowed" ? nil : "no_access"
    }

    static let maxMessages = 5000

    /// status | accounts | mailboxes | boxids [hidden accounts as JSON on stdin]
    /// | messages <days> [--no-launch] [hidden accounts as JSON on stdin]
    /// | messages <days> --others [--no-launch] ({"hidden": [...], "boxes": [{account, box}]} on stdin)
    /// | read <account> <id> [mailbox path, or * for any mailbox] | compose | send (the message as JSON on
    /// stdin, see write). --no-launch: answer not_running instead of opening Mail (the server's read-ahead).
    static func run(_ args: [String]) -> Int32 {
        let command = args.first ?? ""
        if command == "status" {
            return output(["status": MailAccess.running ? MailAccess.status() : "notRunning"])
        }
        if args.contains("--no-launch") && !MailAccess.running { return output(["error": "not_running"]) }
        if let problem = prepare() { return output(["error": problem]) }
        switch command {
        case "accounts":
            let (r, err) = run(script: "tell application \"Mail\" to return {name of every account, enabled of every account}")
            if let err = err { return output(["error": "script", "message": err]) }
            let names = strings(r?.atIndex(1))
            let enabled = list(r?.atIndex(2)).map { $0.booleanValue }
            return output(names.enumerated().map { i, n in
                ["name": n, "enabled": i < enabled.count ? enabled[i] : true] as [String: Any]
            })
        case "messages":
            guard args.count >= 2, let days = Int(args[1]), (1...93).contains(days) else {
                return output(["error": "bad_range"])
            }
            let others = args.contains("--others")   // the mailboxes mail_access.py picked (see othersScript)
            let stdin = FileHandle.standardInput.readDataToEndOfFile()
            let given = try? JSONSerialization.jsonObject(with: stdin)
            var hidden = (given as? [String]) ?? []
            var wanted: [String] = []
            if others {
                guard let o = given as? [String: Any], let picked = o["boxes"] as? [[String: Any]] else {
                    return output(["error": "usage"])
                }
                hidden = (o["hidden"] as? [String]) ?? []
                wanted = picked.compactMap { b in
                    guard let a = b["account"] as? String, let p = b["box"] as? String else { return nil }
                    return a + "\t" + p
                }
            }
            // Each property is a separate query: if mail arrived in between, ask once more.
            let cutoff = Date().timeIntervalSince1970 - Double(days) * 86400
            let width = others ? 11 : 7
            var boxes: [NSAppleEventDescriptor] = []
            for _ in 0..<2 {
                let (r, err) = run(script: others ? othersScript(hidden: hidden, wanted: wanted) : messagesScript(hidden: hidden))
                if let err = err { return output(["error": "script", "message": err]) }
                boxes = list(r)
                if !boxes.contains(where: { $0.atIndex(width + 1)?.stringValue == "shifted" }) { break }
            }
            var out: [[String: Any]] = []
            var failed: [String] = []
            var seen = Set<String>()   // account + id: Mail's ids, one per message (mail_access.py merges mailboxes)
            for box in boxes {
                let acct = box.atIndex(1)?.stringValue ?? ""
                let path = others ? (box.atIndex(8)?.stringValue ?? "") : "inbox"
                if box.numberOfItems > width {
                    failed.append(acct + "/" + path)   // failed, or still shifting after the second read
                    continue
                }
                let ids = list(box.atIndex(2)), subs = list(box.atIndex(3)), froms = list(box.atIndex(4))
                let dates = list(box.atIndex(5)), read = list(box.atIndex(6)), flags = list(box.atIndex(7))
                if [subs, froms, dates, read, flags].contains(where: { $0.count != ids.count }) { continue }
                let kind = others ? (box.atIndex(9)?.stringValue ?? "other") : "inbox"
                let sentDates = others ? list(box.atIndex(10)) : [], tos = others ? list(box.atIndex(11)) : []
                for i in 0..<ids.count {
                    var date = dates[i].dateValue?.timeIntervalSince1970 ?? 0
                    if date == 0 && sentDates.count == ids.count { date = sentDates[i].dateValue?.timeIntervalSince1970 ?? 0 }
                    if date < cutoff { continue }
                    let id = Int(ids[i].int32Value)
                    if !seen.insert(acct + "\t" + path + "\t\(id)").inserted { continue }   // one mailbox: once
                    var item: [String: Any] = [
                        "account": acct,
                        "id": id,
                        "subject": subs[i].stringValue ?? "",
                        "from": froms[i].stringValue ?? "",
                        "date": date,
                        "read": read[i].booleanValue,
                        "flagged": flags[i].booleanValue,
                    ]
                    if others {
                        item["box"] = path
                        item["kind"] = kind
                        if tos.count == ids.count { item["to"] = strings(tos[i]) }
                    }
                    out.append(item)
                }
            }
            out.sort { (($0["date"] as? Double) ?? 0) > (($1["date"] as? Double) ?? 0) }
            // the other mailboxes hold the same message once per mailbox read (Gmail Sent and All Mail) until
            // mail_access.py merges them: a higher cap there
            let kept = Array(out.prefix(others ? maxMessages * 4 : maxMessages))
            return output(["messages": kept, "truncated": out.count > kept.count, "failed": failed,
                           "oldest": (kept.last?["date"] as? Double) ?? 0] as [String: Any])
        case "boxids":
            let stdin = FileHandle.standardInput.readDataToEndOfFile()
            let hidden = ((try? JSONSerialization.jsonObject(with: stdin)) as? [String]) ?? []
            let (r, err) = run(script: idsScript(hidden: hidden))
            if let err = err { return output(["error": "script", "message": err]) }
            return output(["boxes": list(r).map { b in
                ["account": b.atIndex(1)?.stringValue ?? "", "box": b.atIndex(2)?.stringValue ?? "",
                 "kind": b.atIndex(3)?.stringValue ?? "other", "ids": list(b.atIndex(4)).map { Int($0.int32Value) },
                 "error": b.atIndex(5)?.stringValue ?? ""] as [String: Any]
            }])
        case "mailboxes":
            let stdin = FileHandle.standardInput.readDataToEndOfFile()
            let hidden = ((try? JSONSerialization.jsonObject(with: stdin)) as? [String]) ?? []
            let (r, err) = run(script: mailboxesScript(hidden: hidden))
            if let err = err { return output(["error": "script", "message": err]) }
            return output(list(r).map { b in
                ["account": b.atIndex(1)?.stringValue ?? "", "box": b.atIndex(2)?.stringValue ?? "",
                 "count": Int(b.atIndex(3)?.int32Value ?? 0)] as [String: Any]
            })
        case "compose", "send":
            return write(send: command == "send")
        case "check":
            return write(send: false, check: true)
        case "organize":
            return organize()
        case "read":
            guard args.count >= 3, let id = Int(args[2]) else { return output(["error": "usage"]) }
            let (r, err) = run(script: readScript(account: args[1], id: id, box: args.count >= 4 ? args[3] : ""))
            if let err = err {
                return output(["error": err.hasPrefix("404") || err.contains("-1719") || err.contains("-1728")
                               ? "not_found" : "script", "message": err])
            }
            guard let m = r else { return output(["error": "not_found"]) }
            return output([
                "subject": m.atIndex(1)?.stringValue ?? "",
                "from": m.atIndex(2)?.stringValue ?? "",
                "date": m.atIndex(3)?.dateValue?.timeIntervalSince1970 ?? 0,
                "to": strings(m.atIndex(4)),
                "cc": strings(m.atIndex(5)),
                "text": String((m.atIndex(6)?.stringValue ?? "").prefix(40000)),
                "attachments": strings(m.atIndex(7)),
                "text_missing": m.atIndex(8)?.stringValue == "missing",
                "box": m.atIndex(9)?.stringValue ?? "",
            ])
        default:
            return output(["error": "usage: --mail status | accounts | mailboxes | boxids | messages DAYS [--others] [--no-launch] (JSON on stdin) | read ACCOUNT ID [MAILBOX|*] | compose | send | organize (JSON on stdin)"])
        }
    }
}

/// "<app> sent an email" as a macOS notification, once per message an AI sent (mail_access.py keeps
/// the log; the menu bar app shows each new entry). Asks for notifications the first time.
final class MailNotifier {
    static let shared = MailNotifier()
    private var asked = false
    private var allowed = false

    func post(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        let send = {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.threadIdentifier = "mail.sent"
            center.add(UNNotificationRequest(identifier: "mail." + UUID().uuidString, content: content, trigger: nil))
        }
        if allowed { send(); return }
        if asked { return }
        asked = true
        center.requestAuthorization(options: [.alert]) { ok, _ in
            DispatchQueue.main.async {
                self.allowed = ok
                if ok { send() }
            }
        }
    }
}
