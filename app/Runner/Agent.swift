import SwiftUI

struct Line: Identifiable {
    enum Kind { case user, agent, step, problem }
    let id = UUID()
    let kind: Kind
    let text: String
    /// The trace of the task it belongs to.
    var task: UUID?
}

struct Question: Identifiable {
    let id = UUID()
    let text: String
    let yesNo: Bool
    let answer: (String?) -> Void
}

@MainActor final class Agent: ObservableObject {
    static let shared = Agent()
    @Published var lines: [Line] = []
    /// How each task in lines went.
    @Published var traces: [Trace] = []
    private var current: UUID?
    @Published var running = false
    @Published var question: Question?
    /// What the owner chose to pay with.
    @Published private(set) var provider = Provider.current
    @Published var account = Login.saved
    /// How the last task ended, until the next one or the next words.
    @Published var outcome: Line?
    /// The last task ended at the ChatGPT plan's usage limit.
    @Published var limited = false
    var usesClaude: Bool { provider == .claude }
    func choose(_ p: Provider?) {
        guard p != provider else { return }
        stop()
        past = [] // what one company was told doesn't go to another
        Provider.choose(p)
        provider = p; limited = false; outcome = nil
    }
    private var task: Task<Void, Never>?
    /// The tasks before this one. Each task is a new conversation for the model, so it is told about them.
    private var past: [Past] = []

    nonisolated static let log = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("log.txt")
    /// For debugging. Holds steps, not what was typed or shown on the screen.
    nonisolated static func record(_ s: String) {
        let line = Data("\(Date().ISO8601Format(.iso8601(timeZone: .current, includingFractionalSeconds: true))) \(s)\n".utf8)
        if let h = try? FileHandle(forWritingTo: log) { h.seekToEndOfFile(); h.write(line); try? h.close() } else { try? line.write(to: log) }
    }

    func add(_ kind: Line.Kind, _ text: String) { if !wiped { lines.append(Line(kind: kind, text: text, task: current)) } }

    private func end(_ kind: Line.Kind, _ text: String) { add(kind, text); outcome = lines.last }
    /// Something done without a task.
    func tell(_ text: String) { if !running { end(.agent, text) } }

    /// For "do that again".
    private var lastSaid = ""

    func start(_ words: String, byVoice: Bool = false) {
        guard !running, let provider else { return }
        let text: String
        if Basics.move(words) == .again {
            guard !lastSaid.isEmpty else { return tell("There is nothing to do again yet.") }
            guard !Self.dangerous(lastSaid) else { return tell("Say “\(lastSaid)” in full to do it again.") }
            text = lastSaid
        } else { text = words; lastSaid = words }
        guard let access = Access.current else { add(.user, text); return end(.problem, "The \(provider.name) is missing. Add it again in Settings.") }
        let setup = provider.setup, language = Voice.language
        running = true
        limited = false; outcome = nil
        let first = lines.count, before = Past.recent(past)
        let trace = Trace(model: "\(setup.model) · \(setup.effort)"), stats = Stats()
        traces.append(trace); current = trace.id
        // Not after the conversation was cleared.
        let recorder = Recorder(trace) { t in MainActor.assumeIsolated { if let i = self.traces.firstIndex(where: { $0.id == t.id }) { self.traces[i] = t } } }
        stats.trace = recorder
        stats.said = text
        if !byVoice { Voice.usedAt = Date() }
        let phrase = Phrases.shared.match(text)
        add(.user, text)
        Self.record("task started with \(setup.model) \(setup.effort), told about \(before.count) before it")
        task = Task.detached {
            let began = Date()
            let how: String
            do {
                let (done, result) = if let phrase { try await self.sequence(phrase, language, before, access, setup, stats) }
                    else { try await self.loop(Words.task(text, language, byVoice: byVoice, after: before), access, setup, stats) }
                recorder.end()
                Self.record("finished done=\(done) in \(String(format: "%.1f", -began.timeIntervalSinceNow)) s: \(result)")
                await self.end(done ? .agent : .problem, result)
                if done, phrase == nil { await Basics.learn(text) }
                if stats.steps > 0 { Voice.usedAt = Date() }
                how = done ? result : "Not done: \(result)"
            } catch {
                recorder.end()
                let why = Task.isCancelled || error is CancellationError ? "Stopped." : error.localizedDescription
                Self.record("ended: \(why)")
                if why == "Stopped." { await self.add(.problem, why) } else { await self.end(.problem, why); if byVoice { await Voice.failed() } }
                how = why == "Stopped." ? "Stopped before it was done." : "Failed: \(why)"
                let limit = error is UsageLimit
                // The sign-in may have ended.
                await MainActor.run { self.limited = limit && !self.wiped; self.account = Login.saved }
            }
            await self.remember(from: first, how, provider)
            // Asked by voice, you are in the app it worked in, so stay there.
            if !byVoice { try? await Self.phone { try Hand.open(Hand.me) } }
            await MainActor.run { self.running = false; self.current = nil; self.question = nil; self.wiped = false }
        }
    }

    /// Keeps what was said since that line, also during the task, and how it ended. Not after the Stop button or for another provider.
    private func remember(from first: Int, _ how: String, _ p: Provider) {
        guard !wiped, provider == p, lines.count > first else { return }
        past = Past.recent(past + [Past(said: lines[first...].filter { $0.kind == .user }.map(\.text), how: how)])
    }

    func stop() { task?.cancel(); Pixel.Runner.stop(); question?.answer(nil); question = nil }

    /// The Stop button: ends the task and forgets the conversation.
    func reset() {
        stop()
        wiped = running
        lines = []; traces = []; past = []; outcome = nil; limited = false
        _ = Voice.take() // said to the stopped task, not to the next
    }
    /// A stopped task takes a moment to end. What it still says is dropped.
    private var wiped = false

    private nonisolated static let queue = DispatchQueue(label: "phone")
    /// XCTest's calls block, and must run one at a time.
    nonisolated static func phone<T>(_ f: @escaping () throws -> T) async throws -> T {
        let r: Result<T, Error> = await withCheckedContinuation { c in queue.async { c.resume(returning: Result { try f() }) } }
        return try r.get()
    }

    /// Brings this app to the front, asks, and goes back to the app that was open.
    private nonisolated func ask(_ text: String, yesNo: Bool, back: pid_t) async throws -> String? {
        try await Self.phone { try Hand.open(Hand.me) }
        let answer: String? = await withCheckedContinuation { c in
            Task { @MainActor in
                self.question = Question(text: text, yesNo: yesNo) { a in c.resume(returning: a) }
            }
        }
        try Task.checkCancellation()
        if let app = Hand.bundle(back) { try await Self.phone { app == Hand.home ? Hand.goHome() : try Hand.open(app) } }
        return answer
    }

    nonisolated static func dangerous(_ s: String) -> Bool {
        s.range(of: #"\b(send|buy|pay|purchase|order|checkout|subscribe|delete|remove|erase|reset|discard|unsend|call|post|publish|transfer|sign out|log out|block|unfollow|uninstall|offload)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    final class Stats: @unchecked Sendable {
        var trace: Recorder?
        /// The owner's own words, without what the model is told around them.
        var said: String?
        var turns = 0, steps = 0, sent = 0, cached = 0, received = 0
        /// Only for tests: what must not be tapped, and a look at every screen.
        var forbid: ((Element) -> Bool)?
        var saw: ((Screen) -> Void)?
        var answer: ((String) -> String)?
        /// Screens that must not be sent.
        var block: ((Screen) -> Bool)?
    }

    /// Runs the steps of one reply, while the model may still be writing it.
    private final class Run {
        let agent: Agent, setup: Setup, stats: Stats, note: @Sendable (String) -> Void
        /// The screen that the model wrote the steps for.
        let seen: Screen
        var screen: Screen
        var useless: Int // steps in a row that failed or changed nothing
        var said: [String] = []
        var image: Data?
        private var count = 0, failed = false, skipped = 0
        private var readAt = Date()
        /// After a tap, one quick look is enough to check the next target. This is the screen before it, until a proper look.
        private var quick: (before: String, did: String)?

        init(agent: Agent, setup: Setup, stats: Stats, note: @escaping @Sendable (String) -> Void, screen: Screen, useless: Int) {
            self.agent = agent; self.setup = setup; self.stats = stats; self.note = note; seen = screen; self.screen = screen; self.useless = useless
        }

        private func result(_ did: String, _ before: String) {
            let same = screen.text == before
            useless = same ? useless + 1 : 0
            said.append("\(count). \(did)\(same ? ", but nothing readable changed" : "")")
        }

        private func look(quick q: Bool = false, opened: Bool = false) async throws {
            screen = try await Agent.phone { try q ? Hand.read() : Hand.settled(opened: opened) }
            readAt = Date()
            stats.saw?(screen)
        }

        /// Takes a proper look after a tap, when no other tap follows.
        func settle() async throws {
            guard let q = quick else { return }
            quick = nil
            try await look()
            // The quick look may have been too early to see a change.
            if said.last?.hasSuffix("nothing readable changed") == true, screen.text != q.before { said[said.count - 1] = "\(count). \(q.did)"; useless = 0 }
        }

        func add(_ raw: JSON) async throws {
            if failed { skipped += 1; return }
            do {
                for s in try setup.style.steps(raw) {
                    try Task.checkCancellation()
                    count += 1; stats.steps += 1
                    if s.kind != .tap { try await settle() } else if count > 1, -readAt.timeIntervalSinceNow > 0.5 { try await look(quick: true) }
                    let before = screen.text
                    let did = try await agent.act(s, seen: seen, screen: &screen, stats: stats, note: note)
                    if s.kind == .screenshot { image = try await Agent.phone { try Hand.jpeg() }; said.append("\(count). attached"); continue }
                    try await look(quick: s.kind == .tap, opened: s.kind == .open)
                    result(did, before)
                    quick = s.kind == .tap ? (before, did) : nil
                }
            } catch let e where !(e is CancellationError) && !Task.isCancelled {
                failed = true; quick = nil
                useless += 1
                said.append("\(count). failed: \(e.localizedDescription)")
                note("failed: \(e.localizedDescription)")
                try? await look()
            }
        }

        /// What to tell the model about the steps since the last time.
        func report() -> String {
            defer { said = []; skipped = 0 }
            return (said + (skipped > 0 ? ["The \(skipped) steps after it were skipped."] : [])).joined(separator: "\n")
        }
    }

    /// Does the steps of a phrase, each as a task of its own. After one that fails, the rest isn't done.
    private nonisolated func sequence(_ p: Phrase, _ language: String, _ before: [Past], _ access: Access, _ setup: Setup, _ stats: Stats) async throws -> (Bool, String) {
        var past = before
        for (i, step) in p.steps.enumerated() {
            try Task.checkCancellation()
            Self.record("phrase: step \(i + 1) of \(p.steps.count)")
            await add(.step, step)
            stats.said = step
            let (done, result) = try await loop(Words.task(step, language, after: past), access, setup, stats)
            guard done else { return (false, "Stopped at step \(i + 1), “\(step)”: \(result)") }
            await Basics.learn(step)
            past = Past.recent(past + [Past(said: [step], how: result)])
            // An app that just opened, or Siri, needs a moment.
            if i + 1 < p.steps.count { try await Task.sleep(for: .milliseconds(700)) }
        }
        return (true, "Did all \(p.steps.count) steps of “\(p.name)”.")
    }

    nonisolated func loop(_ task: String, _ access: Access, _ setup: Setup, _ stats: Stats) async throws -> (Bool, String) {
        if let said = stats.said, let did = try await Basics.go(said) { stats.steps += 1; return (true, did) }
        Eyes.hold(true)
        defer { Eyes.hold(false) }
        if case .claude = access { return try await Claude.shared.run(task, stats.trace) }
        if case .anthropic(let key) = access { return try await Messages.loop(task, key: key, setup, stats) }
        if setup.style.isPixel { return try await Pixel.loop(task, access, setup, stats) }
        let note: @Sendable (String) -> Void = { s in Self.record(s); Task { @MainActor in self.add(.step, s) } }
        let model = Model(access: access, setup: setup, note: note)
        var screen = try await Self.phone { try Hand.settled() }
        var input: [JSON] = [["role": "user", "content": "Task: \(task)\n\nScreen now:\n\(setup.style.show(screen))"]]
        var screens: [(at: Int, key: String)] = [(0, "content")] // where the input holds screens
        var useless = 0
        for _ in 1...25 {
            if stats.block?(screen) == true { throw PhoneError.failed("stopped: this screen must not be sent in this test") }
            let asked = Date()
            func since() -> String { String(format: "%.2f", -asked.timeIntervalSinceNow) }
            stats.turns += 1
            let run = Run(agent: self, setup: setup, stats: stats, note: note, screen: screen, useless: useless)
            var streamed = 0
            var reply = Model.Reply(), dropped = false
            do {
                reply = try await model.next(input) { raw in
                    if streamed == 0 { Self.record("turn \(stats.turns): first step after \(since()) s") }
                    streamed += 1
                    try await run.add(raw)
                }
            } catch is Model.Dropped { dropped = true }
            if streamed == 0 { Self.record("turn \(stats.turns): reply after \(since()) s") }
            stats.sent += reply.sent; stats.cached += reply.cached; stats.received += reply.received
            input += reply.items
            guard dropped || !reply.calls.isEmpty else { return (true, reply.text) }
            for (i, c) in reply.calls.enumerated() {
                try Task.checkCancellation()
                var said = ""
                switch c.name {
                case "finish" where i == 0:
                    return (c.args["done"] as? Bool ?? false, c.args["result"] as? String ?? "")
                case "finish":
                    said = "not done: look at the new screen first"
                case "ask":
                    try await run.settle()
                    let question = c.args["question"] as? String ?? ""
                    let answer = if let a = stats.answer { a(question) } else { try await ask(question, yesNo: false, back: run.screen.pid) }
                    said = "the owner answered: \(answer ?? "nothing")"
                    run.screen = try await Self.phone { try Hand.settled() }
                default:
                    // The first call's steps were done while it was written.
                    let all = (c.args["steps"] ?? c.args["requests"]) as? [JSON] ?? []
                    for raw in i == 0 ? Array(all.dropFirst(streamed)) : all { try await run.add(raw) }
                    try await run.settle()
                    said = run.report()
                    if said.isEmpty { said = "no steps"; run.useless += 1 }
                }
                input.append(["type": "function_call_output", "call_id": c.id, "output": said])
            }
            if dropped {
                try await run.settle()
                input.append(["role": "user", "content": "Your reply broke off. These steps of it were done:\n\(run.report())"])
            }
            (screen, useless) = (run.screen, run.useless)
            if useless >= 2, run.image == nil { run.image = try await Self.phone { try Hand.jpeg() } }
            // Older screens cost tokens and only confuse.
            for s in screens { input[s.at][s.key] = (input[s.at][s.key] as? String)?.components(separatedBy: "\n\nScreen now:").first }
            for i in input.indices where (input[i]["content"] as? [JSON])?.first?["type"] as? String == "input_image" { input[i]["content"] = "(an older screenshot)" }
            let (at, k) = (input.count - 1, dropped ? "content" : "output")
            let hint = useless >= 2 ? "\nThe last \(useless) steps had no effect, so a screenshot follows. Try another way." : ""
            input[at][k] = "\(input[at][k] as? String ?? "")\(hint)\n\nScreen now:\n\(setup.style.show(screen))"
            screens = [(at, k)]
            if let image = run.image {
                input.append(["role": "user", "content": [["type": "input_image", "image_url": "data:image/jpeg;base64,\(image.base64EncodedString())", "detail": "original"]] as [JSON]])
            }
            if useless >= 8 { throw PhoneError.failed("stopped: the last \(useless) steps had no effect") }
        }
        throw PhoneError.failed("stopped: not done after 25 turns")
    }

    /// Does one step. seen is the screen that the model wrote it for. Returns what was done.
    nonisolated func act(_ s: Step, seen: Screen, screen: inout Screen, stats: Stats, note: @Sendable (String) -> Void) async throws -> String {
        func allow(_ name: String) async throws -> Bool {
            guard s.risky || Self.dangerous(name) else { return false }
            note("asking you about \"\(name)\"")
            guard try await ask("Allow \"\(name)\"?", yesNo: true, back: seen.pid) == "yes" else { throw PhoneError.failed("the owner did not allow it") }
            return true
        }
        switch s.kind {
        case .tap, .long, .double:
            let (does, did) = s.kind == .long ? ("long press", "long-pressed") : s.kind == .double ? ("double tap", "double-tapped") : ("tap", "tapped")
            guard seen.elements.indices.contains(s.n - 1) else { throw PhoneError.failed("there is no element \(s.n)") }
            let e = seen.elements[s.n - 1]
            let name = e.label.isEmpty ? Screen.names[e.type] ?? "item" : String(e.label.prefix(40))
            if stats.forbid?(e) == true { throw PhoneError.failed("\"\(name)\" must not be tapped in this test") }
            if try await allow(name) { screen = try await Self.phone { try Hand.settled() } }
            // Several taps may come from one look. Only tap what is still there.
            let inPlace = screen.pid == seen.pid ? screen.elements.first { $0.isSame(as: e) } : nil
            guard var target = inPlace else { throw PhoneError.failed("the screen changed and \"\(name)\" is no longer there") }
            for attempt in 0...2 {
                let (point, cover) = screen.reach(target)
                if let point {
                    note("\(does) \"\(name)\"")
                    try await Self.phone { try s.kind == .double ? Hand.doubleTap(point) : Hand.tap(point, hold: s.kind == .long ? 0.9 : 0.05) }
                    return "\(did) \"\(name)\"" + (attempt > 0 ? " after scrolling it clear of \(cover.isEmpty ? "a bar" : cover)" : "")
                }
                guard attempt < 2 else { throw PhoneError.failed("\"\(name)\" is behind \(cover), and scrolling didn't free it") }
                // A keyboard leaves less room, and swiping on it doesn't scroll.
                let keyboard = screen.keyboardTop
                let (x, middle) = (Hand.size.width / 2, keyboard.map { ($0 + 60) / 2 } ?? Hand.size.height / 2)
                let room = keyboard == nil ? 300 : middle - 110, move = max(-room, min(room, middle - target.center.y))
                // A key named search only ends the typing there. Others, such as go or send, could do more.
                if attempt == 1, let keyboard, let k = screen.elements.last(where: { $0.label.lowercased() == "search" && $0.frame.minY > keyboard && !Screen.fields.contains($0.type) }) {
                    note("close the keyboard")
                    try await Self.phone { try Hand.tap(k.center) }
                } else {
                    note("scroll \"\(name)\" clear")
                    try await Self.phone { try Hand.swipe(from: CGPoint(x: x, y: middle - move / 2), to: CGPoint(x: x, y: middle + move / 2), pause: 0.2) }
                }
                screen = try await Self.phone { try Hand.settled() }
                let near = screen.elements.filter { $0.type == e.type && $0.label == e.label }.min { abs($0.center.y - middle) < abs($1.center.y - middle) }
                guard let near else { throw PhoneError.failed("\"\(name)\" was behind \(cover), and disappeared when scrolling") }
                target = near
            }
            return ""
        case .tapAt:
            let under = screen.elements.last { $0.frame.contains(s.from) }
            if let under, stats.forbid?(under) == true { throw PhoneError.failed("\"\(under.label)\" must not be tapped in this test") }
            _ = try await allow(under?.label ?? "a point on the screen")
            note("tap at \(Int(s.from.x)),\(Int(s.from.y))")
            try await Self.phone { try Hand.tap(s.from) }
            return "tapped \(under.map { "\"\($0.label.prefix(40))\"" } ?? "the point")"
        case .type:
            _ = try await s.risky ? allow("typing") : false
            note("type \(s.text.count) characters")
            try await Self.phone { try Hand.type(s.text) }
            return "typed"
        case .gesture:
            for p in s.paths {
                // What is pressed, and what something is dropped on.
                for point in [p[0], p[p.count - 1]] {
                    guard let e = screen.elements.last(where: { $0.frame.contains(point) }) else { continue }
                    if stats.forbid?(e) == true { throw PhoneError.failed("\"\(e.label)\" must not be touched in this test") }
                    if Self.dangerous(e.label), try await allow(String(e.label.prefix(40))) { break }
                }
            }
            if s.risky { _ = try await allow("this gesture") }
            note("gesture with \(s.paths.count) \(s.together ? "fingers" : s.paths.count == 1 ? "path" : "strokes")")
            try await Self.phone { try Hand.gesture(s.paths, together: s.together, hold: s.hold, seconds: s.seconds) }
            return "did the gesture"
        case .drag:
            note("drag")
            try await Self.phone { try Hand.swipe(from: s.from, to: s.to, pause: 0.2) }
            return "dragged"
        case .scroll:
            note("scroll \(s.text)")
            let (w, h) = (Hand.size.width, screen.keyboardTop ?? Hand.size.height)
            let (a, b): (CGPoint, CGPoint) = switch s.text {
            case "up": (.init(x: w / 2, y: h * 0.3), .init(x: w / 2, y: h * 0.75))
            case "left": (.init(x: w * 0.2, y: h / 2), .init(x: w * 0.8, y: h / 2))
            case "right": (.init(x: w * 0.8, y: h / 2), .init(x: w * 0.2, y: h / 2))
            default: (.init(x: w / 2, y: h * 0.75), .init(x: w / 2, y: h * 0.3))
            }
            try await Self.phone { try Hand.swipe(from: a, to: b) }
            return "scrolled \(s.text)"
        case .open:
            note("open \(s.text)")
            try await Self.phone { try Hand.open(s.text) }
            return "opened \(s.text)"
        case .home:
            note("go home")
            try await Self.phone { Hand.goHome() }
            return "went to the Home Screen"
        case .screenshot:
            note("look at the screen")
            return ""
        }
    }
}
