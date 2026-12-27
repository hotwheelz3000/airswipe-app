import XCTest
import ImageIO

struct Element {
    let type: Int
    let label: String
    let value: String
    let frame: CGRect
    /// Its place in the screen's nodes.
    let at: Int
    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
    func isSame(as e: Element) -> Bool {
        type == e.type && label == e.label && abs(frame.midX - e.frame.midX) < 8 && abs(frame.midY - e.frame.midY) < 8
    }
}

/// Anything on the screen, also what is only there to hold or cover other things.
struct Node {
    let type: Int
    let label: String
    let frame: CGRect
    let end: Int
}

struct Screen {
    let app: String
    let pid: pid_t
    let elements: [Element]
    var nodes: [Node] = []
    /// Above or below the screen, as far as the app tells. Only to know where to scroll.
    var beyond: [Element] = []

    static let names: [Int: String] = [
        7: "alert", 9: "button", 20: "key", 33: "slider", 37: "segments", 39: "wheel", 40: "switch", 41: "toggle", 42: "link", 43: "image",
        44: "icon", 45: "search field", 48: "text", 49: "text field", 50: "password field", 52: "text view", 75: "cell", 10: "radio button", 12: "checkbox",
    ]
    static let wdaNames: [Int: String] = [
        7: "Alert", 9: "Button", 20: "Key", 33: "Slider", 37: "SegmentedControl", 39: "PickerWheel", 40: "Switch", 41: "Toggle", 42: "Link", 43: "Image",
        44: "Icon", 45: "SearchField", 48: "StaticText", 49: "TextField", 50: "SecureTextField", 52: "TextView", 75: "Cell", 10: "RadioButton", 12: "CheckBox",
    ]
    static let fields: Set<Int> = [45, 49, 50, 52]
    private static let bars: Set<Int> = [19, 21, 22, 24, 25] // keyboard, navigation, tab, tool and status bar
    private static let touchable: Set<Int> = [9, 20, 33, 37, 40, 41, 42, 44, 45, 49, 50, 52]

    /// For the model: one line per element, with the number it uses to tap.
    var text: String {
        let lines = elements.enumerated().map { i, e in
            let value = e.type == 50 || e.value.isEmpty || e.value == e.label ? "" : " = \"\(e.value.prefix(200))\""
            return "\(i + 1) \(Self.names[e.type] ?? "item") \"\(e.label.prefix(200))\"\(value)"
        }
        return "App in front: \(app)\n" + (lines.isEmpty ? "(nothing readable; use screenshot)" : lines.joined(separator: "\n"))
    }

    /// The same in the style of WebDriverAgent's page source.
    var xml: String {
        func q(_ s: String) -> String { s.prefix(200).replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "<", with: "&lt;") }
        let lines = elements.enumerated().map { i, e in
            let value = e.type == 50 || e.value.isEmpty ? "" : " value=\"\(q(e.value))\""
            return "<XCUIElementType\(Self.wdaNames[e.type] ?? "Other") id=\"\(i + 1)\" label=\"\(q(e.label))\"\(value) x=\"\(Int(e.frame.minX))\" y=\"\(Int(e.frame.minY))\" width=\"\(Int(e.frame.width))\" height=\"\(Int(e.frame.height))\"/>"
        }
        return "<XCUIElementTypeApplication label=\"\(q(app))\">\n\(lines.joined(separator: "\n"))\n</XCUIElementTypeApplication>"
    }

    enum Found { case one(Element), several([Element]), none }

    /// What makes an element have this name, best first.
    private static func rules(_ name: String) -> [(Element) -> Bool] {
        func plain(_ s: String) -> String {
            String(String.UnicodeScalarView(s.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint })).lowercased().replacingOccurrences(of: "’", with: "'")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: "….: "))
        }
        let want = plain(name)
        guard !want.isEmpty else { return [] }
        return [
            { plain($0.label) == want || fields.contains($0.type) && $0.type != 50 && plain($0.value) == want },
            { plain($0.label).hasPrefix(want + ",") },
            // As allNames shortens it.
            { name.hasSuffix("…") && want.count >= 20 && plain($0.label).hasPrefix(want) },
        ]
    }

    /// The element with this name, as VoiceOver reads it. Doesn't guess: a part of a name isn't enough, except what comes
    /// before a comma, as in "Wi-Fi, connected".
    func find(_ name: String) -> Found {
        for rule in Self.rules(name) {
            var all = elements.filter(rule)
            // A title often has the name of the button next to it.
            let touch = all.filter { Self.touchable.contains($0.type) || $0.type == 75 }
            if !touch.isEmpty { all = touch }
            // Of a row and the button in it, the button.
            let inner = all.filter { e in !all.contains { $0.at != e.at && $0.at > e.at && $0.at <= nodes[e.at].end } }
            if inner.count == 1 { return .one(inner[0]) }
            if inner.count > 1 { return .several(inner) }
        }
        return .none
    }

    // MARK: Scrolling

    /// The element with this name that is nearest to the screen, but not on it.
    func findBeyond(_ name: String) -> Element? {
        for rule in Self.rules(name) {
            var all = beyond.filter(rule)
            let touch = all.filter { Self.touchable.contains($0.type) || $0.type == 75 }
            if !touch.isEmpty { all = touch }
            if let e = all.min(by: { abs($0.center.y - Hand.size.height / 2) < abs($1.center.y - Hand.size.height / 2) }) { return e }
        }
        return nil
    }

    /// Where a finger can scroll the page: the visible part of its list, and an x that isn't on a wheel, slider or map.
    /// nil if there is nothing to scroll. On the Home Screen a swipe down would open the search.
    var scroller: (x: CGFloat, top: CGFloat, bottom: CGFloat)? {
        guard !still, let list = nodes.filter({ [26, 32, 46, 58].contains($0.type) && $0.frame.width > Hand.size.width / 2 })
            .max(by: { $0.frame.height < $1.frame.height }) else { return nil }
        let height = Hand.size.height
        var top = max(list.frame.minY, 60), bottom = min(list.frame.maxY, height - 60)
        for n in nodes where n.frame.height < 200 || n.type == 19 {
            if n.type == 21, n.frame.minY < height / 3 { top = max(top, n.frame.maxY) }
            if [19, 20, 22, 24, 45].contains(n.type), n.frame.minY > height / 2 { bottom = min(bottom, n.frame.minY) }
        }
        // Floating bars also take touches around them.
        top += 15; bottom -= 40
        guard bottom - top > 150 else { return nil }
        let keep = nodes.filter { [33, 38, 39, 51, 57].contains($0.type) }.map(\.frame)
        for part in [0.5, 0.12, 0.88] as [CGFloat] {
            let x = list.frame.minX + list.frame.width * part
            if !keep.contains(where: { $0.insetBy(dx: -8, dy: -8).contains(CGPoint(x: x, y: bottom)) || $0.insetBy(dx: -8, dy: -8).contains(CGPoint(x: x, y: top)) }) { return (x, top, bottom) }
        }
        return nil
    }
    private var still: Bool { app == "Home Screen" || app == "a system alert" }

    /// How far the page has moved up since an earlier read. nil if nothing on it is the same.
    func moved(since old: Screen) -> CGFloat? {
        func places(_ s: Screen) -> [String: CGFloat] {
            Dictionary((s.elements + s.beyond).filter { !$0.label.isEmpty }.map { ("\($0.type) \($0.label)", $0.frame.midY) }) { _, _ in .nan }.filter { !$0.value.isNaN }
        }
        let now = places(self)
        let all = places(old).compactMap { k, y in now[k].map { y - $0 } }
        // Bars stay where they are.
        let far = all.filter { abs($0) > 5 }.sorted()
        return all.isEmpty ? nil : far.isEmpty ? 0 : far[far.count / 2]
    }

    /// Whether both are keys of one keypad, which stays where it is while they are tapped.
    func sameKeypad(_ a: Element, _ b: Element) -> Bool {
        func like(_ e: Element) -> Bool { e.type == a.type && abs(e.frame.width - a.frame.width) < 3 && abs(e.frame.height - a.frame.height) < 3 }
        // The rows of a list are alike too, but as wide as the page.
        return (a.type == 9 || a.type == 20) && a.frame.width < Hand.size.width / 3 && like(b) && elements.filter(like).count >= 9
    }

    /// The names on the screen, for the model.
    var allNames: String {
        var seen = Set<String>()
        let all = elements.map { $0.label.count > 60 ? $0.label.prefix(60) + "…" : $0.label }.filter { !$0.isEmpty && seen.insert($0).inserted }
        return all.prefix(60).map { "\"\($0)\"" }.joined(separator: ", ") + (all.count > 60 ? " and more" : "")
    }

    /// Where the keyboard begins, or nil without one.
    var keyboardTop: CGFloat? { nodes.filter { $0.type == 19 || $0.type == 20 }.map(\.frame.minY).min() }

    /// Where to touch an element: its middle, or else the nearest part that nothing covers.
    func reach(_ e: Element) -> (point: CGPoint?, cover: String) {
        let own = nodes[e.at]
        let covers = nodes.enumerated().filter { i, n in
            guard i < e.at || i > own.end, !(i < e.at && n.end >= own.end), n.frame != own.frame else { return false }
            // Some apps, such as Calculator, have a clear toolbar over the whole page.
            let tall = n.type != 19 && n.frame.height > 200
            return Self.bars.contains(n.type) && !tall || (i > own.end && Self.touchable.contains(n.type))
        }.map(\.element)
        // A floating search bar takes touches well outside the field itself.
        func takes(_ n: Node, _ p: CGPoint) -> Bool { let m: CGFloat = Self.fields.contains(n.type) ? -18 : -6; return n.frame.insetBy(dx: m, dy: m).contains(p) }
        func cover(_ p: CGPoint) -> Node? { covers.last { takes($0, p) } }
        guard let top = cover(e.center) else { return (e.center, "") }
        let area = e.frame.insetBy(dx: min(4, e.frame.width / 4), dy: min(4, e.frame.height / 4))
        var best: CGPoint?
        for i in 0...10 {
            for j in 0...10 {
                let p = CGPoint(x: area.minX + area.width * Double(i) / 10, y: area.minY + area.height * Double(j) / 10)
                guard cover(p) == nil else { continue }
                if best == nil || hypot(p.x - e.center.x, p.y - e.center.y) < hypot(best!.x - e.center.x, best!.y - e.center.y) { best = p }
            }
        }
        let name = covers.last { Self.touchable.contains($0.type) && takes($0, e.center) } ?? top
        return (best, "the \(name.label.isEmpty ? "" : "\"\(name.label)\" ")\(Self.names[name.type] ?? "bar")")
    }
}

enum PhoneError: Error, LocalizedError {
    case failed(String)
    var errorDescription: String? { if case .failed(let s) = self { return s }; return nil }
}

/// The phone's screen and touches. Each call blocks, so use it off the main thread.
enum Hand {
    static let me = Bundle.main.bundleIdentifier ?? ""
    static let home = "com.apple.springboard"
    nonisolated(unsafe) static var size = CGSize(width: 393, height: 852)
    /// Whether this app is in front. XCTest can't tell that about the app it runs in.
    nonisolated(unsafe) static var selfInFront = false
    /// When this app last brought itself to the front, rather than the owner.
    nonisolated(unsafe) static var openedSelf = Date.distantPast
    /// iOS only gives the process IDs of apps, so remember those we opened.
    nonisolated(unsafe) private static var opened: [pid_t: String] = [:]
    private static let homePID = Phone.process(of: home)

    static func bundle(_ pid: pid_t) -> String? { pid == homePID ? home : opened[pid] }

    /// The app in front, and whether the system may be showing an alert over it.
    private static func front() -> (pid: pid_t, alert: Bool)? {
        if selfInFront { return (getpid(), false) }
        let pids = Phone.activeApps().map(\.int32Value).filter { $0 != getpid() && $0 > 0 }
        guard let pid = pids.first(where: { $0 != homePID }) ?? pids.first else { return nil }
        return (pid, pid != homePID && pids.contains(homePID))
    }

    /// With again, reads the app of that screen without checking which one is in front. That is three times as fast.
    static func read(again: Screen? = nil) throws -> Screen {
        if let again, again.pid != getpid(), again.pid != homePID, let raw = Phone.elements(of: again.pid, screen: CGRect(origin: .zero, size: size)) {
            let (elements, nodes) = clean(raw)
            return Screen(app: again.app, pid: again.pid, elements: elements, nodes: nodes)
        }
        // For a moment, while apps switch, none is in front.
        var now = front()
        for _ in 0..<30 where now == nil { usleep(100_000); now = front() }
        guard let now else { throw PhoneError.failed("can't tell which app is in front; is the phone locked?") }
        if now.pid == getpid() { return Screen(app: "this assistant (open another app to start)", pid: now.pid, elements: []) }
        let area = CGRect(origin: .zero, size: size)
        if now.alert, let all = Phone.elements(of: homePID, screen: area), let at = all.firstIndex(where: { ($0["type"] as? Int) == 7 }) {
            return Screen(app: "a system alert", pid: homePID, elements: clean(all, from: at).0, nodes: clean(all).1)
        }
        let beyond = NSMutableArray()
        guard let raw = Phone.elements(of: now.pid, screen: area, beyond: beyond) else { throw PhoneError.failed("can't read the screen") }
        let name = raw.first?["label"] as? String ?? ""
        return Screen(app: now.pid == homePID ? "Home Screen" : name.isEmpty ? bundle(now.pid) ?? "unknown" : name, pid: now.pid, elements: clean(raw).0, nodes: clean(raw).1,
                      beyond: (beyond as? [[String: Any]] ?? []).map { r in
                          func n(_ k: String) -> Double { (r[k] as? NSNumber)?.doubleValue ?? 0 }
                          return Element(type: Int(n("type")), label: (r["label"] as? String ?? "").replacingOccurrences(of: "\n", with: " "), value: "", frame: CGRect(x: n("x"), y: n("y"), width: n("w"), height: n("h")), at: -1)
                      })
    }

    /// Parts of the last screen that show who the owner is. Never sent to the model.
    nonisolated(unsafe) static var hidden: [CGRect] = []

    private static func clean(_ raw: [[String: Any]], from: Int = 0) -> ([Element], [Node]) {
        func n(_ r: [String: Any], _ k: String) -> Double { (r[k] as? NSNumber)?.doubleValue ?? 0 }
        func s(_ r: [String: Any], _ k: String) -> String { (r[k] as? String ?? "").replacingOccurrences(of: "\n", with: " ") }
        let nodes = raw.map { Node(type: Int(n($0, "type")), label: s($0, "label"), frame: CGRect(x: n($0, "x"), y: n($0, "y"), width: n($0, "w"), height: n($0, "h")), end: Int(n($0, "end"))) }
        hidden = []
        if nodes.first?.label == "Settings" {
            for e in nodes where e.type == 9 || e.type == 75 {
                if ["Apple Account", "iCloud"].contains(where: e.label.contains) { hidden.append(e.frame) }
                else if e.label.hasPrefix("Wi-Fi,") || e.label == "Wi-Fi" { hidden.append(CGRect(x: e.frame.midX, y: e.frame.minY, width: e.frame.width / 2, height: e.frame.height)) }
            }
        }
        var out: [Element] = []
        for (i, r) in raw.enumerated() where i >= from {
            let type = nodes[i].type
            var e = Element(type: type, label: nodes[i].label, value: s(r, "value"), frame: nodes[i].frame, at: i)
            if type == 9, e.label.hasPrefix("Wi-Fi"), !hidden.isEmpty {
                e = Element(type: type, label: "Wi-Fi", value: "", frame: e.frame, at: i)
            } else if hidden.contains(where: { $0.contains(e.center) }) {
                guard type == 9 else { continue }
                e = Element(type: type, label: "Account (details hidden)", value: "", frame: e.frame, at: i)
            }
            guard !(e.label.isEmpty && e.value.isEmpty) || Screen.fields.contains(type) || type == 40 else { continue }
            guard type != 2, type != 4, type != 47 else { continue } // app, window, scroll bar
            // The text inside a button or cell usually repeats it.
            if type == 48, out.contains(where: { $0.label == e.label && $0.frame.contains(e.center) }) { continue }
            out.append(e)
            if out.count == 180 { break }
        }
        return (out, nodes)
    }

    /// Reads until two reads agree, at most for a few seconds.
    /// With opened, the app in front was just checked.
    static func settled(_ limit: TimeInterval = 2.5, opened: Bool = false) throws -> Screen {
        let end = Date().addingTimeInterval(limit)
        var last = try read()
        while Date() < end {
            usleep(120_000)
            let now = try read(again: opened ? last : nil)
            if now.text == last.text, !opened || now.elements.count > 1 { return now }
            last = now
        }
        return last
    }

    private static func perform(_ name: String, _ paths: XCPointerEventPath...) throws { try perform(name, paths) }
    /// When the last touch or opening of an app ended. For tests.
    nonisolated(unsafe) static var acted = Date.distantPast
    private static func perform(_ name: String, _ paths: [XCPointerEventPath]) throws {
        defer { acted = Date() }
        let record = XCSynthesizedEventRecord(name: name)
        paths.forEach { record.add($0) }
        var thrown: Error?
        if let reason = Phone.catching({ do { try record.synthesize() } catch { thrown = error } }) { throw PhoneError.failed(reason) }
        if let thrown { throw thrown }
    }

    static func tap(_ p: CGPoint, hold: TimeInterval = 0.05) throws {
        let path = XCPointerEventPath(forTouchAt: p, offset: 0)
        path.pressDown(atOffset: 0)
        path.liftUp(atOffset: hold)
        try perform("tap", path)
    }

    /// With a pause at the end, the list stops where the finger does.
    static func swipe(from a: CGPoint, to b: CGPoint, pause: TimeInterval = 0.05) throws {
        let path = XCPointerEventPath(forTouchAt: a, offset: 0)
        path.pressDown(atOffset: 0)
        path.move(to: b, atOffset: 0.3)
        for i in 1..<max(2, Int(pause / 0.04)) { path.move(to: CGPoint(x: b.x, y: b.y + (i % 2 == 0 ? 0.3 : 0)), atOffset: 0.3 + Double(i) * 0.04) }
        path.liftUp(atOffset: 0.35 + pause)
        try perform("swipe", path)
    }

    /// Drags the page by these distances, one after another in one request. It stops where the finger does. Positive shows what is further down.
    static func scroll(_ by: [CGFloat], x: CGFloat, top: CGFloat, bottom: CGFloat) throws {
        var t = 0.0
        try perform("scroll", by.map { d in
            let far = min(abs(d), bottom - top), from = d > 0 ? bottom : top, to = d > 0 ? bottom - far : top + far
            let path = XCPointerEventPath(forTouchAt: CGPoint(x: x, y: from), offset: t)
            path.pressDown(atOffset: t)
            path.move(to: CGPoint(x: x, y: to), atOffset: t + 0.3)
            for i in 1..<5 { path.move(to: CGPoint(x: x, y: to + (i % 2 == 0 ? 0.3 : 0)), atOffset: t + 0.3 + Double(i) * 0.04) }
            path.liftUp(atOffset: t + 0.5)
            t += 0.6
            return path
        })
    }

    static func doubleTap(_ p: CGPoint) throws {
        try perform("double tap", [0, 0.15].map { t in
            let path = XCPointerEventPath(forTouchAt: p, offset: t)
            path.pressDown(atOffset: t)
            path.liftUp(atOffset: t + 0.05)
            return path
        })
    }

    /// Moves one finger per path at once, or one finger along each path in turn.
    static func gesture(_ paths: [[CGPoint]], together: Bool, hold: TimeInterval, seconds: TimeInterval?) throws {
        try perform("gesture", fingers(paths, together: together, hold: hold, seconds: seconds).paths)
    }

    /// Runs touch paths as one request. They start at once, so put them one after another with their offsets.
    static func touch(_ paths: [XCPointerEventPath]) throws { try perform("touches", paths) }

    /// The touch paths of a gesture, starting at offset from. end is when the last finger lifts.
    static func fingers(_ paths: [[CGPoint]], together: Bool, hold: TimeInterval, seconds: TimeInterval?, from: Double = 0) -> (paths: [XCPointerEventPath], end: Double) {
        func length(_ p: [CGPoint]) -> Double { zip(p, p.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) } }
        let longest = paths.map(length).max() ?? 0
        var start = from, end = from
        let fingers = paths.map { p -> XCPointerEventPath in
            let all = length(p), time = seconds ?? min(3, max(0.2, (together ? longest : all) / speed))
            let path = XCPointerEventPath(forTouchAt: p[0], offset: start)
            path.pressDown(atOffset: start)
            var t = start + max(hold, 0.05)
            // A real finger reports its place about 60 times a second.
            if all > 0 {
                let count = max(2, Int(time * 60))
                var at = 0, before = 0.0
                for i in 1...count {
                    let want = all * Double(i) / Double(count)
                    while at < p.count - 2, before + hypot(p[at + 1].x - p[at].x, p[at + 1].y - p[at].y) < want { before += hypot(p[at + 1].x - p[at].x, p[at + 1].y - p[at].y); at += 1 }
                    let part = hypot(p[at + 1].x - p[at].x, p[at + 1].y - p[at].y), f = part > 0 ? min(1, (want - before) / part) : 1
                    path.move(to: CGPoint(x: p[at].x + (p[at + 1].x - p[at].x) * f, y: p[at].y + (p[at + 1].y - p[at].y) * f), atOffset: t + time * Double(i) / Double(count))
                }
                t += time
            }
            path.liftUp(atOffset: t + 0.08)
            end = max(end, t + 0.08)
            if !together { start = t + 0.33 }
            return path
        }
        return (fingers, end)
    }
    nonisolated(unsafe) static var speed = 400.0 // points a second

    /// A smooth curve through the points (Catmull-Rom).
    static func smooth(_ p: [CGPoint]) -> [CGPoint] {
        guard p.count > 2 else { return p }
        var out = [p[0]]
        for i in 0..<p.count - 1 {
            let a = p[max(0, i - 1)], b = p[i], c = p[i + 1], d = p[min(p.count - 1, i + 2)]
            func at(_ t: Double, _ k: KeyPath<CGPoint, CGFloat>) -> Double {
                let (a, b, c, d) = (a[keyPath: k], b[keyPath: k], c[keyPath: k], d[keyPath: k])
                return 0.5 * (2 * b + (c - a) * t + (2 * a - 5 * b + 4 * c - d) * t * t + (3 * b - a - 3 * c + d) * t * t * t)
            }
            for j in 1...8 { out.append(CGPoint(x: min(max(at(Double(j) / 8, \.x), 0), size.width - 1), y: min(max(at(Double(j) / 8, \.y), 0), size.height - 1))) }
        }
        return out
    }

    static func type(_ text: String) throws {
        let path = XCPointerEventPath(forTextInput: ())
        path.typeText(text, atOffset: 0, typingSpeed: 60, shouldRedact: true)
        try perform("type", path)
    }

    static func open(_ app: String) throws {
        guard Phone.openApp(app) else { throw PhoneError.failed("\(app) can't be opened; it may not be installed, or the ID is wrong") }
        if app == me {
            openedSelf = Date()
            for _ in 0..<40 where !selfInFront { usleep(100_000) }
            return
        }
        // This app leaves the front when the animation ends.
        for _ in 0..<150 where selfInFront { usleep(10_000) }
        for i in 0..<40 {
            if i > 0 { usleep(100_000) }
            let pid = Phone.process(of: app)
            if pid > 0, front()?.pid == pid { opened[pid] = app; acted = Date(); return }
        }
        throw PhoneError.failed("\(app) didn't come to the front")
    }

    static func goHome() {
        // The Home button, as WDA does. Bringing SpringBoard to the front doesn't always leave the app.
        _ = Phone.catching { XCUIDevice.shared.press(.home) }
    }

    /// A quicker screenshot without hidden areas: shrinks while decoding.
    static func quickJpeg() throws -> Data {
        var png: Data?
        _ = Phone.catching { png = XCUIScreen.main.screenshot().pngRepresentation }
        guard let png, let src = CGImageSourceCreateWithData(png as CFData, nil),
              let small = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: Int(size.height)] as CFDictionary)
        else { throw PhoneError.failed("the screenshot failed") }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { throw PhoneError.failed("the screenshot failed") }
        CGImageDestinationAddImage(dst, small, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        CGImageDestinationFinalize(dst)
        return out as Data
    }

    /// A quick screenshot and the elements, read at the same time. That takes hardly longer than the elements alone.
    static func look() throws -> (Data, Screen?) {
        nonisolated(unsafe) var image: Result<Data, Error>?, screen: Screen?
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            if i == 0 { image = Result { try quickJpeg() } } else { screen = try? read() }
        }
        return (try image!.get(), screen)
    }

    static func jpeg() throws -> Data {
        var data: Data?
        _ = Phone.catching {
            let image = XCUIScreen.main.screenshot().image
            let f = UIGraphicsImageRendererFormat(); f.scale = 1
            data = UIGraphicsImageRenderer(size: size, format: f).jpegData(withCompressionQuality: 0.6) { c in
                image.draw(in: CGRect(origin: .zero, size: size))
                UIColor.gray.setFill()
                hidden.forEach { c.fill($0) }
            }
        }
        guard let data else { throw PhoneError.failed("the screenshot failed") }
        return data
    }
}
