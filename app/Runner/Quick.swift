import AVFoundation
import Foundation
import XCTest

/// Does short commands such as "press plus" or "open calculator" without the model, if OpenAI's Decisions API is sure.
/// It answers in about 0.2 s, but only picks from a list: the names on the screen and some apps. It gets no screenshot.
/// https://developers.openai.com/api/docs/guides/decisions   Needs an OpenAI key, also when the model runs on a ChatGPT plan.
enum Quick {
    /// Set from tries with about 40 commands: those for the model were below 0.1, or meant a switch or a risky button.
    static let sure = 0.6, single = 0.3

    private static let apps = ["Settings": "com.apple.Preferences", "Clock": "com.apple.mobiletimer", "Calculator": "com.apple.calculator", "Notes": "com.apple.mobilenotes",
        "Reminders": "com.apple.reminders", "Calendar": "com.apple.mobilecal", "Safari": "com.apple.mobilesafari", "Messages": "com.apple.MobileSMS", "Mail": "com.apple.mobilemail",
        "Maps": "com.apple.Maps", "Camera": "com.apple.camera", "Photos": "com.apple.mobileslideshow", "Weather": "com.apple.weather", "App Store": "com.apple.AppStore",
        "Contacts": "com.apple.MobileAddressBook", "Phone": "com.apple.mobilephone", "Music": "com.apple.Music", "Files": "com.apple.DocumentsApp", "Health": "com.apple.Health",
        "Podcasts": "com.apple.podcasts", "Shortcuts": "com.apple.shortcuts", "Wallet": "com.apple.Passbook", "Find My": "com.apple.findmy", "Voice Memos": "com.apple.VoiceMemos"]

    /// Three questions in one request take no longer than one: whether one tap does it, whether it only opens an app, and which element or app.
    private static func ask(_ key: String, _ text: String, _ tap: String, _ open: String, _ which: String, _ choices: [(String, String?)]) async throws -> (tap: Double, open: Double, value: String, chance: Double, sent: Int, cached: Int) {
        var req = URLRequest(url: URL(string: "https://api.openai.com/v1/decisions")!, timeoutInterval: 3)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let list: [JSON] = choices.map { v, about in about.map { ["value": v, "description": $0] } ?? ["value": v] }
        req.httpBody = try JSONSerialization.data(withJSONObject: ["model": "gpt-6-luna", "input": text, "questions": [
            ["type": "predicate", "name": "tap", "instructions": tap] as JSON, ["type": "predicate", "name": "open", "instructions": open] as JSON, ["type": "choice", "name": "which", "instructions": which, "choices": list] as JSON]] as JSON, options: .sortedKeys)
        let (data, res) = try await URLSession.shared.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? JSON ?? [:], code = (res as? HTTPURLResponse)?.statusCode ?? 0
        let all = json["answers"] as? [JSON] ?? []
        guard code == 200, case let p = all.compactMap({ $0["probability"] as? Double }), p.count == 2, let a = all.first(where: { $0["choice"] != nil }), let v = a["choice"] as? String else {
            throw PhoneError.failed("Decisions gave no answer (HTTP \(code)): \(((json["error"] as? JSON)?["message"] as? String ?? "").prefix(200))")
        }
        // Its "confidence" is lower: it says how spread out the chances are.
        let chance = (a["probabilities"] as? [JSON])?.first { $0["value"] as? String == v }?["probability"] as? Double
        let used = json["usage"] as? JSON
        return (p[0], p[1], v, chance ?? 0, used?["input_tokens"] as? Int ?? 0, (used?["input_tokens_details"] as? JSON)?["cached_tokens"] as? Int ?? 0)
    }

    enum Move { case tap(String), open(String), scroll, model(String) }

    /// What it would do for these words on this screen, and how sure it is. No touch.
    static func choose(_ said: String, _ s: Screen?, _ trace: Recorder? = nil) async throws -> (move: Move, about: String) {
        trace?.turn(by: "Decisions")
        do {
            let a = try await weigh(said, s)
            let why: String? = if case .model(let w) = a.move { w } else { nil }
            trace?.replied(why.map { ["handed over: \($0)"] } ?? [], sent: a.sent, cached: a.cached)
            return (a.move, a.about)
        } catch { trace?.replied(["handed over: no answer"]); throw error }
    }

    private static func weigh(_ said: String, _ s: Screen?) async throws -> (move: Move, about: String, sent: Int, cached: Int) {
        guard let key = Key.load(.openai) else { throw PhoneError.failed("no OpenAI key") }
        var seen = Set<String>()
        // Switches and risky buttons are in the list too, or it would take the next best. go leaves them to the model.
        let names = (s?.elements ?? []).filter { [9, 20, 37, 40, 42, 44, 45, 75].contains($0.type) && !$0.label.isEmpty }.map(\.label).filter { seen.insert($0).inserted }.prefix(100)
        let began = Date(), down = "(scroll down)", none = "(none of these)"
        let a = try await ask(key, "The owner of an iPhone gives a command: \"\(said)\"\n\(s.map { "The screen now:\n\($0.text)" } ?? "No app is open.")",
                              "The command is completely done after one single action on this screen: one tap on one element, opening one app, or scrolling down once. It is not a question, and needs no typing and no second tap.",
                              "The command is only to open or go to an app, and to do nothing in it.",
                              "Which element does the command mean, or which app should open?",
                              names.map { ($0, nil) } + apps.keys.sorted().map { ("open app \($0)", nil) } + [(down, nil), (none, "It means something that isn't in this list, or no single thing.")])
        let opens = a.value.hasPrefix("open app "), one = opens ? a.open : a.tap
        let about = "\(a.value.prefix(40)) \(String(format: "%.2f", a.chance)), one action \(String(format: "%.2f", one)), in \(Int(-began.timeIntervalSinceNow * 1000)) ms"
        if a.value == none { return (.model("nothing fits"), about, a.sent, a.cached) }
        guard one >= single else { return (.model("maybe more than one action"), about, a.sent, a.cached) }
        guard a.chance >= sure else { return (.model("unsure"), about, a.sent, a.cached) }
        if a.value == down { return (.scroll, about, a.sent, a.cached) }
        if opens, apps[String(a.value.dropFirst(9))] != nil { return (.open(String(a.value.dropFirst(9))), about, a.sent, a.cached) }
        return (.tap(a.value), about, a.sent, a.cached)
    }

    /// Does a short command such as "press plus" itself. Returns what it did, or nil if it is one for the model.
    static func go(_ said: String, _ stats: Agent.Stats) async throws -> String? {
        let from = Date()
        func leave(_ why: String) -> String? { Agent.record("quick: left to the model: \(why)"); return nil }
        do {
            // The reading from while the owner spoke. Without one, such as right after a tap, it reads now.
            let seen = Hand.selfInFront ? nil : Eyes.latest
            var s = seen?.screen
            if s == nil, !Hand.selfInFront {
                s = try await Agent.phone { try Hand.read() }
                stats.trace?.did(["read the names"], from: from)
            }
            let a = try await choose(said, s, stats.trace)
            // A reading that ended meanwhile has the newer positions.
            if seen != nil, let newer = Eyes.latest { s = newer.screen }
            let ready = -from.timeIntervalSinceNow
            Agent.record("quick: \(a.about)")
            try Task.checkCancellation()
            let did: String, acts = Date()
            switch a.move {
            case .model(let why): return leave(why)
            case .scroll:
                guard let p = s?.scroller else { return leave("can't scroll") }
                try await Agent.phone { try Hand.scroll([p.bottom - p.top], x: p.x, top: p.top, bottom: p.bottom) }
                did = "Scrolled down."
            case .open(let name):
                try await Agent.phone { try Hand.open(apps[name]!) }
                did = "Opened \(name)."
            case .tap(let name):
                guard let s, case .one(let e) = s.find(name), let p = s.reach(e).point else { return leave("can't be tapped by name") }
                guard e.type != 40, !Agent.dangerous(e.label), stats.forbid?(e) != true else { return leave("not without the model") }
                try await Agent.phone { try Hand.tap(p, hold: 0.03) }
                did = "Tapped \(name)."
            }
            Agent.record("quick: \(did) \(seen.map { "reading \(Int($0.age * 1000)) ms old" } ?? "no reading"), chosen after \(Int(ready * 1000)) ms, done after \(Int(-from.timeIntervalSinceNow * 1000)) ms")
            stats.steps += 1
            stats.trace?.did([did], from: acts)
            return did
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            return leave(error.localizedDescription)
        }
    }
}

/// Added in hotwheelz3000/airswipe-app: opens apps, scrolls, switches apps, taps by name, types, controls what plays, and asks Siri, without asking any model.
/// Only for a command that is nothing else. Whatever isn't clear or doesn't work is left to the model.
enum Basics {
    enum Move: Equatable { case open(String), scroll(CGFloat), top, back, home, pause, play, resume, next, previous, volume(Int), siri(String), close(String), last, tap(String), type(String), again }

    /// Lowercase words, without politeness around them.
    static func plain(_ s: String) -> String {
        var t = s.lowercased().replacingOccurrences(of: "+", with: " plus").replacingOccurrences(of: #"['’]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        for edge in [#"^((hey|ok|okay|please|can you|could you|now) )+"#, #"( (please|now|for me))+$"#] { t = t.replacingOccurrences(of: edge, with: "", options: .regularExpression) }
        return t
    }

    static func move(_ said: String) -> Move? {
        if let r = said.range(of: #"^\W*((hey|hi|ok|okay)\W+)?siri\b\W*"#, options: [.regularExpression, .caseInsensitive]) {
            let words = String(said[r.upperBound...])
            return words.isEmpty ? nil : .siri(words)
        }
        // What is typed keeps its capital letters. With more to do than typing, it is one for the model.
        if let r = said.range(of: #"^\W*((ok|okay|please|now)\W+)*type\s+(?=\S)"#, options: [.regularExpression, .caseInsensitive]) {
            let words = said[r.upperBound...].trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"“”")))
            let more = #"\b(and|then)\b.*\b(send|press|hit|tap|search|post|submit|enter|return|open|go)\b|\b(in|into) (the|this|that|my) |^(this|that|it|something|in|into|a|an|the)\b"#
            return words.isEmpty || words.range(of: more, options: [.regularExpression, .caseInsensitive]) != nil ? nil : .type(words)
        }
        let t = plain(said)
        func fits(_ p: String) -> Bool { t.range(of: "^(\(p))$", options: .regularExpression) != nil }
        if fits("(go )?home|(go )?(back )?to (the |my )?home ?screen|home ?screen|go back home") { return .home }
        if fits("(do )?(that|it|this) (again|once more|one more time)|(do it )?again|repeat( (that|it|this))?|once more|one more time") { return .again }
        if fits("(go )?(back )?(to )?(the |my )?(last|previous) app|switch( back)?( apps)?|switch to the (last|previous) app") { return .last }
        if fits("(close|quit|exit)( (it|this|that|the app|this app|that app))?") { return .close("") }
        if let r = t.range(of: "^(close|quit|exit) (the |my )?", options: .regularExpression) {
            let name = t[r.upperBound...].replacingOccurrences(of: " app$", with: "", options: .regularExpression)
            return app(name) == nil ? nil : .close(name)
        }
        if let r = t.range(of: "^(tap|press|click|hit)( on)? (the )?", options: .regularExpression) {
            let name = t[r.upperBound...].replacingOccurrences(of: " (button|tab|icon)$", with: "", options: .regularExpression)
            // More than one thing to do, or a place instead of a name.
            return name.isEmpty || name.range(of: #"\b(and|then|first|second|third|last|top|bottom|it|this|that|one)\b"#, options: .regularExpression) != nil ? nil : .tap(name)
        }
        if fits("(go )?back") { return .back }
        if fits("(scroll|page|swipe)( further)? down( a (bit|little))?( more)?|scroll( more)?|keep scrolling|further down") { return .scroll(t.contains("a bit") || t.contains("a little") ? 0.5 : 1) }
        if fits("(scroll|page)( further)? up( a (bit|little))?( more)?|scroll back up|further up") { return .scroll(t.contains("a bit") || t.contains("a little") ? -0.5 : -1) }
        if fits("(scroll|go|jump)( back)?( all the way)?( up)? to (the )?(very )?top|scroll all the way up") { return .top }
        let it = "( (it|this|that|(the |my )?(music|song|track|podcast|episode|video|playback)))?"
        if fits("pause\(it)") { return .pause }
        if fits("play") { return .play }
        if fits("(resume|unpause)\(it)|(continue|keep) playing") { return .resume }
        if fits("(play )?(the )?next( (song|track|one|episode))?|skip( (it|this|that))?( (song|track|one))?") { return .next }
        if fits("(play )?(the )?(previous|last) (song|track|one|episode)|previous") { return .previous }
        let some = "( a (bit|little|lot))?", much = t.hasSuffix("a lot") ? 6 : t.hasSuffix("a bit") || t.hasSuffix("a little") ? 1 : 3
        if fits("(turn (it|(the )?(volume|music|sound))|(the )?volume) up\(some)|turn up (the )?(volume|music|sound)\(some)|louder") { return .volume(much) }
        if fits("(turn (it|(the )?(volume|music|sound))|(the )?volume) down\(some)|turn down (the )?(volume|music|sound)\(some)|quieter|softer") { return .volume(-much) }
        if let r = t.range(of: "^(open( up)?|launch|switch to) ", options: .regularExpression) {
            let name = t[r.upperBound...].replacingOccurrences(of: "^(the|my) ", with: "", options: .regularExpression).replacingOccurrences(of: " app$", with: "", options: .regularExpression)
            return name.isEmpty ? nil : .open(name)
        }
        return nil
    }

    private static let known = ["settings": "com.apple.Preferences", "clock": "com.apple.mobiletimer", "calculator": "com.apple.calculator", "notes": "com.apple.mobilenotes",
        "reminders": "com.apple.reminders", "calendar": "com.apple.mobilecal", "safari": "com.apple.mobilesafari", "messages": "com.apple.MobileSMS", "mail": "com.apple.mobilemail",
        "maps": "com.apple.Maps", "apple maps": "com.apple.Maps", "camera": "com.apple.camera", "photos": "com.apple.mobileslideshow", "weather": "com.apple.weather", "app store": "com.apple.AppStore",
        "contacts": "com.apple.MobileAddressBook", "phone": "com.apple.mobilephone", "music": "com.apple.Music", "apple music": "com.apple.Music", "files": "com.apple.DocumentsApp", "health": "com.apple.Health",
        "podcasts": "com.apple.podcasts", "apple podcasts": "com.apple.podcasts", "shortcuts": "com.apple.shortcuts", "wallet": "com.apple.Passbook", "find my": "com.apple.findmy", "voice memos": "com.apple.VoiceMemos",
        "spotify": "com.spotify.client", "pocket casts": "au.com.shiftyjelly.podcasts", "youtube": "com.google.ios.youtube", "instagram": "com.burbn.instagram", "threads": "com.burbn.barcelona",
        "whatsapp": "net.whatsapp.WhatsApp", "facebook": "com.facebook.Facebook", "messenger": "com.facebook.Messenger", "tiktok": "com.zhiliaoapp.musically", "gmail": "com.google.Gmail",
        "chrome": "com.google.chrome.ios", "google": "com.google.GoogleMobile", "google maps": "com.google.Maps", "netflix": "com.netflix.Netflix", "hulu": "com.hulu.plus", "reddit": "com.reddit.Reddit",
        "discord": "com.hammerandchisel.discord", "telegram": "ph.telegra.Telegraph", "snapchat": "com.toyopagroup.picaboo", "claude": "com.anthropic.claude", "chatgpt": "com.openai.chat",
        "soundcloud": "com.soundcloud.TouchApp", "shazam": "com.shazam.Shazam", "amazon": "com.amazon.Amazon", "uber": "com.ubercab.UberClient"]

    /// Apps that the model opened before, by the name on their screen.
    private static let key = "learnedApps"
    private static var learned: [String: String] { UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:] }

    /// "Pocket Cast" is Pocket Casts, and "Sound Cloud" is SoundCloud.
    private static func tight(_ s: String) -> String { let t = plain(s).replacingOccurrences(of: " ", with: ""); return t.count > 4 && t.hasSuffix("s") ? String(t.dropLast()) : t }
    private static func app(_ name: String) -> String? {
        let n = tight(name)
        return (learned.first { tight($0.key) == n } ?? known.first { tight($0.key) == n })?.value
    }

    /// Whether "pause" was the last thing done here, so that "play" alone can only mean the same thing again.
    nonisolated(unsafe) private static var paused = false

    /// Presses a media key and waits until another app plays, or doesn't.
    private static func media(_ usage: UInt32, plays: Bool) async throws -> Bool {
        guard try await Agent.phone({ Phone.mediaKey(usage) }) else { return false }
        for _ in 0..<20 {
            if AVAudioSession.sharedInstance().isOtherAudioPlaying == plays { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Does it and says what it did, or returns nil if it is one for the model.
    static func go(_ said: String) async throws -> String? {
        guard let m = move(said) else { return nil }
        let from = Date()
        func leave(_ why: String) -> String? { Agent.record("basics: left to the model: \(why)"); return nil }
        do {
            let did: String
            let playing = AVAudioSession.sharedInstance().isOtherAudioPlaying
            switch m {
            case .again: return leave("nothing to do again")
            case .close(let name):
                if let id = name.isEmpty ? nil : app(name) {
                    let there = try await Agent.phone { Phone.activeApps().map(\.int32Value).contains(Phone.process(of: id)) }
                    guard there, !Hand.selfInFront else { return leave("that app isn't in front") }
                }
                try await Agent.phone { Hand.goHome() }
                did = "Went to the Home Screen."
            case .last:
                let ok = try await Agent.phone { () -> Bool in
                    let before = Hand.selfInFront ? getpid() : Phone.activeApps().map(\.int32Value).first { $0 > 0 && $0 != getpid() } ?? 0
                    // Along the bar at the bottom, as with a finger. This app may lie in between, as it comes to the front now and then.
                    for _ in 0..<2 {
                        let y = Hand.size.height - 5
                        try Hand.swipe(from: CGPoint(x: Hand.size.width * 0.2, y: y), to: CGPoint(x: Hand.size.width * 0.9, y: y))
                        usleep(900_000)
                        if !Hand.selfInFront { break }
                    }
                    let now = Hand.selfInFront ? getpid() : Phone.activeApps().map(\.int32Value).first { $0 > 0 && $0 != getpid() } ?? 0
                    return now != before && now != getpid()
                }
                guard ok else { return leave("the app didn't change") }
                did = "Went to the last app."
            case .tap(let name):
                guard !Hand.selfInFront, !Agent.dangerous(name) else { return leave("not without the model") }
                let tapped = try await Agent.phone { () -> Bool in
                    let s = try Hand.read()
                    // One with that name, that can be reached, and that neither sends nor deletes anything.
                    guard s.app != "a system alert", case .one(let e) = s.find(name), e.type != 40, !Agent.dangerous(e.label), let p = s.reach(e).point else { return false }
                    try Hand.tap(p)
                    return true
                }
                guard tapped else { return leave("can't be tapped by name") }
                did = "Tapped \(name)."
            case .type(let words):
                guard !Hand.selfInFront else { return leave("this app is in front") }
                let typed = try await Agent.phone { () -> Bool in
                    let s = try Hand.read()
                    // Only into an open keyboard, and never where a password may go.
                    guard s.keyboardTop != nil, s.app != "a system alert", !s.elements.contains(where: { $0.type == 50 }) else { return false }
                    var text = words
                    let short = text.split(separator: " ").count <= 3
                    let plainField = s.elements.contains { $0.type == 45 }
                    if plainField || short, text.hasSuffix(".") { text.removeLast() }
                    if !plainField, let c = text.first { text = c.uppercased() + text.dropFirst() }
                    try Hand.type(text)
                    return true
                }
                guard typed else { return leave("nowhere to type") }
                did = "Typed it. Nothing was sent."
            case .siri(let words):
                guard try await Voice.shared.lendToSiri(words) else { return leave("Siri can't be asked") }
                did = "Asked Siri."
            case .pause:
                guard playing else { return leave("nothing plays") }
                guard try await media(0xCD, plays: false) else { return leave("it still plays") }
                paused = true
                did = "Paused."
            case .play, .resume:
                // "Play" may also mean the button on the screen.
                guard !playing, m == .resume || paused else { return leave("unclear what to play") }
                guard try await media(0xCD, plays: true) else { return leave("nothing started to play") }
                paused = false
                did = "Playing again."
            case .next, .previous:
                // They can also be buttons on the screen.
                guard playing else { return leave("nothing plays") }
                guard try await Agent.phone({ Phone.mediaKey(m == .next ? 0xB5 : 0xB6) }) else { return leave("no media key") }
                did = m == .next ? "Skipped to the next one." : "Went to the previous one."
            case .volume(let by):
                let failed = try await Agent.phone { Phone.catching { for i in 0..<abs(by) { if i > 0 { usleep(80_000) }; XCUIDevice.shared.press(by > 0 ? .volumeUp : .volumeDown) } } }
                guard failed == nil else { return leave("no volume button") }
                did = by > 0 ? "Turned it up." : "Turned it down."
            case .top:
                guard !Hand.selfInFront else { return leave("this app is in front") }
                let moved = try await Agent.phone { () -> Bool in
                    let s = try Hand.read()
                    guard s.scroller != nil else { return false }
                    // A tap on the time, next to the camera.
                    try Hand.tap(CGPoint(x: Hand.size.width * 0.17, y: 24))
                    return try Hand.settled(2).text != s.text
                }
                guard moved else { return leave("scrolling to the top changed nothing") }
                did = "Scrolled to the top."
            case .open(let name):
                guard let id = app(name) else { return leave("app not known yet") }
                try await Agent.phone { try Hand.open(id) }
                did = "Opened \(name.capitalized)."
            case .home:
                try await Agent.phone { Hand.goHome() }
                did = "Went to the Home Screen."
            case .scroll(let part):
                guard !Hand.selfInFront else { return leave("this app is in front") }
                let moved = try await Agent.phone { () -> Bool in
                    guard let p = try Hand.read().scroller else { return false }
                    try Hand.scroll([(p.bottom - p.top) * part], x: p.x, top: p.top, bottom: p.bottom)
                    return true
                }
                guard moved else { return leave("nothing to scroll") }
                did = part > 0 ? "Scrolled down." : "Scrolled up."
            case .back:
                guard !Hand.selfInFront else { return leave("this app is in front") }
                let changed = try await Agent.phone { () -> Bool in
                    let s = try Hand.read()
                    guard s.app != "Home Screen", s.app != "a system alert" else { return false }
                    // The app's own button at the top left, or else a swipe from the edge.
                    let button = s.elements.first { $0.type == 9 && $0.label.lowercased().hasPrefix("back") && $0.center.x < 130 && $0.center.y < 140 }
                    if let button, let p = s.reach(button).point { try Hand.tap(p) } else {
                        let y = Hand.size.height * 0.5
                        try Hand.swipe(from: CGPoint(x: 1, y: y), to: CGPoint(x: Hand.size.width * 0.85, y: y))
                    }
                    return try Hand.settled(1.5).text != s.text
                }
                guard changed else { return leave("going back changed nothing") }
                did = "Went back."
            }
            Voice.usedAt = Date()
            Agent.record("basics: \(did) after \(Int(-from.timeIntervalSinceNow * 1000)) ms")
            return did
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            return leave(error.localizedDescription)
        }
    }

    /// After the model opened an app for "open ...", keeps which one it was, if its screen has the name that was said.
    static func learn(_ said: String) async {
        guard case .open(let name) = move(said), app(name) == nil else { return }
        guard let (title, found) = try? await Agent.phone({ () -> (String, String?) in
            let s = try Hand.read()
            return (s.app, Hand.bundle(s.pid) ?? Phone.bundle(ofProcess: s.pid))
        }), let id = found, id != Hand.home, id != Hand.me, tight(title) == tight(name) else { return }
        var all = learned
        all[name] = id
        UserDefaults.standard.set(all, forKey: key)
        Agent.record("basics: learned an app")
    }
}
