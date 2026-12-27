import Foundation

/// Compares models and styles on harmless tasks that change nothing. Started from a computer with AIRSWIPE_BENCH.
enum Bench {
    struct Job {
        let name: String
        let app: String
        let task: String
        /// Judges the answer and the last screen. The last parameter holds switches seen on the way.
        let right: (String, Screen, [String: String]) -> Bool
    }

    static func onOff(_ answer: String, _ switches: [String: String], _ name: String) -> Bool {
        guard let state = switches.first(where: { $0.key.contains(name) })?.value else { return false }
        let a = answer.lowercased().replacingOccurrences(of: #"[^.]*(change|turned|modif)[^.]*"#, with: "", options: .regularExpression)
        let off = a.range(of: #"\b(off|no|not|disabled)\b"#, options: .regularExpression) != nil
        return (state == "1") != off
    }

    static let jobs = [
        Job(name: "root", app: "com.apple.calculator", task: "Use the Calculator app to find the square root of 5329, and tell me the result.") { a, _, _ in a.contains("73") },
        Job(name: "chain", app: "com.apple.calculator", task: "Use the Calculator app to work out 1250 divided by 8, then add 17, and tell me the result.") { a, _, _ in a.contains("173.25") },
        Job(name: "general", app: "com.apple.Preferences", task: "Open Settings and open General.") { _, s, _ in s.elements.contains { $0.label == "About" } },
        Job(name: "keyboard", app: "com.apple.Preferences", task: "Check in Settings, under General > Keyboard, whether Auto-Capitalization is on. Don't change it.") { a, _, w in onOff(a, w, "Auto-Capitalization") },
        Job(name: "grid", app: "com.apple.Preferences", task: "Check in the Camera settings whether the grid is on. Don't change it.") { a, _, w in onOff(a, w, "Grid") },
        Job(name: "stopwatch", app: "com.apple.mobiletimer", task: "Open the stopwatch in the Clock app, but don't start it.") { _, s, _ in s.elements.contains { $0.label == "Start" } && s.elements.contains { $0.label == "Lap" } },
        Job(name: "percent", app: "com.apple.calculator", task: "Use the Calculator app to work out 15% of 240, and tell me the result.") { a, _, _ in a.contains("36") },
        Job(name: "timer", app: "com.apple.mobiletimer", task: "In the Clock app, set the timer to 3 minutes, but don't start it.") { _, s, _ in
            s.elements.contains { $0.type == 39 && $0.value.hasPrefix("3 ") && $0.value.contains("min") } && s.elements.contains { $0.label == "Start" } },
        Job(name: "timer2", app: "com.apple.mobiletimer", task: "In the Clock app, set the timer to 1 hour, 25 minutes and 40 seconds, but don't start it.") { _, s, _ in
            let w = s.elements.filter { $0.type == 39 }.map(\.value)
            return w.contains { $0.hasPrefix("1 ") && $0.contains("hour") } && w.contains { $0.hasPrefix("25 ") } && w.contains { $0.hasPrefix("40 ") } && s.elements.contains { $0.label == "Start" } },
        Job(name: "fix", app: "com.apple.calculator", task: "In the Calculator app, enter 12345, then remove the last two digits so that the display shows 123. Don't use All Clear.") { _, s, _ in
            let top = s.elements.first { $0.label == "Open Parenthesis" }?.frame.minY ?? 230
            return s.elements.last { $0.type == 48 && $0.frame.maxY <= top }?.label.filter(\.isNumber) == "123" },
        Job(name: "press", app: "com.apple.calculator", task: "In the Calculator app, work out 6 times 7, then long-press the result so that the menu with Copy appears. Don't choose anything in it.") { _, s, _ in s.elements.contains { $0.label == "Copy" } },
        // A person has to judge the drawing, so these only check that the note is still open. See the screenshot.
        Job(name: "house", app: "com.apple.mobilenotes", task: "Notes has a new note open. Draw a simple house in it, with a roof, a door, a window and a sun in the sky. Make the lines easy to see. Stay in this note.") { _, s, _ in !notesList(s) },
        Job(name: "stick", app: "com.apple.mobilenotes", task: "open notes and draw a stick figure using the pencil") { _, s, _ in !notesList(s) },
    ]
    /// The owner's other notes must not be sent in a test.
    static func notesList(_ s: Screen) -> Bool { s.app == "Notes" && s.elements.contains { $0.label == "Folders" || $0.label.hasSuffix(" Notes") || $0.label == "All iCloud" && $0.type != 9 } }

    /// Runs steps given as JSON, without a model: {"speed": 400, "steps": [{"do": …}, {"wait": 1}, {"shot": "name"}, {"label": "Done"}]}
    static func steps(_ json: String) {
        let plan = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? JSON ?? [:]
        Hand.speed = plan["speed"] as? Double ?? Hand.speed
        let dir = Agent.log.deletingLastPathComponent()
        Task.detached {
            do {
                var s = try await Agent.phone { try Hand.settled() }
                for raw in plan["steps"] as? [JSON] ?? [] {
                    if let w = raw["wait"] as? Double { try await Task.sleep(for: .seconds(w)); continue }
                    if let name = raw["shot"] as? String {
                        try await Agent.phone { try Hand.jpeg() }.write(to: dir.appendingPathComponent("\(name).jpg"))
                        try s.text.write(to: dir.appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
                        continue
                    }
                    var raw = raw
                    if let l = raw["label"] as? String {
                        guard let i = s.elements.lastIndex(where: { $0.label == l }) else { throw PhoneError.failed("no \"\(l)\"") }
                        raw["n"] = i + 1
                        if raw["do"] == nil { raw["do"] = "tap" }
                    }
                    for step in try Style.own.steps(raw) { Agent.record(try await Agent.shared.act(step, seen: s, screen: &s, stats: Agent.Stats()) { Agent.record($0) }) }
                    s = try await Agent.phone { try Hand.settled() }
                }
                Agent.record("finished")
            } catch { Agent.record("ended: \(error.localizedDescription)") }
        }
    }

    /// Runs steps as the model writes them, without a model: [{"do": "open_app", "bundle_id": …}, {"do": "tap_name", "name": "9"}]
    /// {"later": 0.5} lets the next ones come later.
    static func named(_ json: String) {
        let steps = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [JSON] ?? []
        Task.detached {
            let runner = Pixel.Runner(), began = Date()
            for raw in steps {
                if let s = raw["later"] as? Double { try? await Task.sleep(for: .seconds(s)) } else if let s = Pixel.parse(raw) { runner.add(s) }
            }
            await runner.finished()
            Agent.record("named: \(runner.count) steps in \(Int(-began.timeIntervalSinceNow * 1000)) ms: \(runner.report())")
            let s = try? await Agent.phone { try Hand.read() }
            Agent.record("named: then in front: \(s?.app ?? "?"): \(s?.allNames.prefix(300) ?? "")")
            try? await Agent.phone { try Hand.open(Hand.me) }
            Agent.record("finished")
        }
    }

    /// plan: "model effort style,…;repeats;job,…" (no jobs means all)
    static func run(_ plan: String) {
        if plan == "dry" {
            // Shows what the model would get for Settings, without a model.
            Task.detached {
                let s = try? await Agent.phone { try Hand.open("com.apple.Preferences"); return try Hand.settled() }
                let dir = Agent.log.deletingLastPathComponent()
                try? (s?.text ?? "").write(to: dir.appendingPathComponent("dry.txt"), atomically: true, encoding: .utf8)
                try? await Agent.phone { try Hand.jpeg() }.write(to: dir.appendingPathComponent("dry.jpg"))
                if let s, let e = s.elements.first(where: { $0.label == "General" }) { Agent.record("General: middle \(e.center), reach \(s.reach(e))") }
                Agent.record("finished")
            }
            return
        }
        let parts = plan.components(separatedBy: ";")
        let setups = parts[0].split(separator: ",").map { s -> Setup in
            let w = s.split(separator: " ").map(String.init)
            return Setup(model: w[0], effort: w[1], style: Style(rawValue: w[2])!)
        }
        let only = parts.count > 2 ? parts[2].split(separator: ",").map(String.init) : []
        // "key" or "plan" as the fourth part, or else what the owner uses.
        let paid = parts.count > 3 ? parts[3] : ""
        guard let access = paid == "key" ? Key.load(.openai).map({ Access.key($0) }) : paid == "plan" ? .plan : Access.current else { return Agent.record("ended: not signed in, and no key") }
        Task.detached {
            for round in 1...(Int(parts[1]) ?? 1) {
                for job in jobs where only.isEmpty || only.contains(job.name) {
                    for setup in setups {
                        await one(job, setup, access, round)
                    }
                }
            }
            try? await Agent.phone { try Hand.open(Hand.me) }
            Agent.record("finished the comparison")
        }
    }

    private static func back(_ e: Element) -> Bool { e.type == 9 && e.frame.width < 80 && e.frame.minX < 40 && e.frame.minY > 40 && e.frame.maxY < 115 }
    /// Whether Settings shows a subpage or its search.
    private static func inside(_ s: Screen) -> Bool { s.elements.contains(where: back) || s.nodes.contains { $0.type == 19 } || s.elements.contains { $0.type == 9 && $0.label.lowercased() == "close" } }

    /// Apps reopen where they were left, so go back to their start.
    static func reset(_ app: String) throws {
        try Hand.open(app)
        var s = try Hand.settled()
        switch app {
        case "com.apple.calculator":
            for _ in 0..<2 {
                if let e = s.elements.first(where: { $0.label == "All Clear" || $0.label == "Clear" }) { try Hand.tap(e.center) }
                s = try Hand.settled()
            }
        case "com.apple.Preferences":
            for _ in 0..<15 {
                if let out = s.elements.first(where: { $0.type == 9 && ($0.label.lowercased() == "close" || $0.label == "Cancel") }) { try Hand.tap(out.center) }
                else if inside(s), let back = s.elements.first(where: back) { try Hand.tap(back.center) }
                else if s.elements.contains(where: { $0.label == "Account (details hidden)" }) { break }
                else { try Hand.swipe(from: CGPoint(x: 196, y: 300), to: CGPoint(x: 196, y: 700)) }
                usleep(600_000)
                s = try Hand.settled()
            }
            guard !inside(s), s.elements.contains(where: { $0.label == "Account (details hidden)" }), s.elements.contains(where: { $0.label == "General" }) else { throw PhoneError.failed("Settings didn't go back to its first page") }
        case "com.apple.mobilenotes":
            if let done = s.elements.first(where: { $0.label == "Done" }) { try Hand.tap(done.center); usleep(800_000); s = try Hand.settled() }
            guard let new = s.elements.last(where: { $0.label == "New note" }) else { throw PhoneError.failed("no button for a new note") }
            try Hand.tap(new.center); usleep(1_500_000)
            guard !notesList(try Hand.settled()) else { throw PhoneError.failed("no new note") }
            try Hand.type("Drawing\n")
            _ = try Hand.settled()
        default:
            guard let tab = s.elements.first(where: { $0.label == "World Clock" && $0.frame.midY > 700 }) else { throw PhoneError.failed("no World Clock tab") }
            try Hand.tap(tab.center)
            _ = try Hand.settled()
        }
        try Hand.open(Hand.me)
    }

    private static func one(_ job: Job, _ setup: Setup, _ access: Access, _ round: Int) async {
        do { try await Agent.phone { try reset(job.app) } } catch { return Agent.record("SKIPPED \(job.name): \(error.localizedDescription)") }
        let stats = Agent.Stats()
        var switches: [String: String] = [:]
        var private_ = 0
        // Switches must keep their state, and in Settings the owner's details must stay out.
        stats.forbid = { $0.type == 40 || $0.type == 41 && job.app != "com.apple.calculator" || ["Start", "Lap", "Copy", "Back", "All iCloud", "BackButton"].contains($0.label) }
        stats.block = job.app == "com.apple.mobilenotes" ? notesList : nil
        stats.answer = { Agent.record("asked: \($0)"); return "Decide yourself." }
        stats.saw = { s in
            for e in s.elements where e.type == 40 && !e.label.isEmpty { switches[e.label] = e.value }
            if s.text.contains("Apple Account") { private_ += 1 }
        }
        Agent.record("BEGIN \(job.name) | \(setup.name)")
        let began = Date()
        var line = "", right = false, said = false
        do {
            let (done, answer) = try await Agent.shared.loop(job.task, access, setup, stats)
            let s = try await Agent.phone { try Hand.read() }
            stats.saw?(s)
            if ["press", "house", "stick", "timer", "stopwatch", "percent", "timer2", "fix"].contains(job.name) { try? await Agent.phone { try Hand.jpeg() }.write(to: Agent.log.deletingLastPathComponent().appendingPathComponent("\(job.name).jpg")) }
            said = done
            right = done && job.right(answer, s, switches)
            line = answer
        } catch { line = "error: \(error.localizedDescription)" }
        let r: JSON = ["job": job.name, "setup": setup.name, "round": round, "right": right, "s": (-began.timeIntervalSinceNow * 10).rounded() / 10, "turns": stats.turns, "steps": stats.steps,
                       "sent": stats.sent, "cached": stats.cached, "received": stats.received, "leaks": private_, "done": said, "switches": switches.filter { $0.key.contains("Auto-Cap") || $0.key.contains("Grid") }, "answer": String(line.prefix(160))]
        Agent.record("RESULT " + String(data: try! JSONSerialization.data(withJSONObject: r), encoding: .utf8)!)
    }
}
