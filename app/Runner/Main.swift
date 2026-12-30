import SwiftUI
import AVFoundation
import XCTest

/// iOS lets only a test control other apps. This test shows the chat and never ends.
final class Main: XCTestCase {
    private var window: UIWindow?

    override func setUp() { continueAfterFailure = true }
    // A failed touch must not end the test, and with it the app.
    override func record(_ issue: XCTIssue) { Agent.record("XCTest: \(issue.compactDescription.prefix(160))") }

    @MainActor func testAirswipe() {
        Agent.record("test started")
        for n in Phone.startupDone() { Agent.record("startup: \(n)") }
        Phone.shortenWaits()
        Hand.size = UIScreen.main.bounds.size
        Agent.record("screen \(Hand.size)")
        takeKey()
        Hand.selfInFront = UIApplication.shared.applicationState == .active
        for (n, front) in [(UIApplication.didEnterBackgroundNotification, false), (UIApplication.didBecomeActiveNotification, true)] {
            NotificationCenter.default.addObserver(forName: n, object: nil, queue: nil) { _ in
                Hand.selfInFront = front
                Agent.record(front ? "in front" : "in the background")
                if front { Task { @MainActor in Voice.shared.returned() } }
                if !front { Task { @MainActor in Claude.shared.save() } }
            }
        }
        Voice.shared.serve()
        if ProcessInfo.processInfo.environment["USE_IP"] == nil { Voice.shared.closeWhenUnused() }
        // For a computer, in place of WebDriverAgent.
        Server.shared.start()
        // Switches that are on for this run, such as "byName,quick". Not saved.
        if let on = ProcessInfo.processInfo.environment["AIRSWIPE_ON"] { UserDefaults.standard.register(defaults: Dictionary(on.split(separator: ",").map { (String($0), true) }) { a, _ in a }) }
        let task = ProcessInfo.processInfo.environment["AIRSWIPE_TASK"]
        var started = false, shot = false // for testing from a computer
        // XCTest starts the app in the background.
        if !Hand.selfInFront { _ = Phone.openApp(Hand.me) }
        // airswipe://voice, from the Action button: listen. Opening the app from its icon doesn't.
        func links() {
            for url in Phone.takeLinks() {
                Agent.record("link \(url.scheme ?? "")://\(url.host ?? "")")
                guard url.host == "voice" else { continue }
                Task { @MainActor in
                    // The microphone can only start in front; a link brings the app there, maybe a moment later.
                    for _ in 0..<20 where !Hand.selfInFront { try? await Task.sleep(for: .milliseconds(100)) }
                    if Voice.shared.on { Voice.shared.confirm() } else { await Voice.shared.start() }
                }
            }
        }
        NotificationCenter.default.addObserver(forName: Notification.Name("AirswipeLink"), object: nil, queue: .main) { _ in links() }
        links()
        // Not while a computer controls the phone.
        if UserDefaults.standard.bool(forKey: "listenOnOpen"), ProcessInfo.processInfo.environment["USE_IP"] == nil, Agent.shared.provider != nil, Voice.shared.permission == .granted {
            Task { @MainActor in
                for _ in 0..<50 where !Hand.selfInFront { try? await Task.sleep(for: .milliseconds(100)) }
                await Voice.shared.start()
            }
        }
        while true {
            show()
            if let plan = ProcessInfo.processInfo.environment["AIRSWIPE_BENCH"], Hand.selfInFront, !started { started = true; Bench.run(plan) }
            if let steps = ProcessInfo.processInfo.environment["AIRSWIPE_STEPS"], Hand.selfInFront, !started { started = true; Bench.steps(steps) }
            if let plan = ProcessInfo.processInfo.environment["AIRSWIPE_DECIDE"], Hand.selfInFront, !started { started = true; Decide.run(plan) }
            if let steps = ProcessInfo.processInfo.environment["AIRSWIPE_NAMED"], Hand.selfInFront, !started { started = true; Bench.named(steps) }
            if ProcessInfo.processInfo.environment["AIRSWIPE_SWITCHTEST"] != nil, Hand.selfInFront, !started {
                started = true
                Task.detached {
                    func call(_ path: String) async -> String {
                        guard let (d, _) = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:8723\(path)")!) else { return "no answer" }
                        return String(decoding: d, as: UTF8.self)
                    }
                    // 1. From another app, the microphone can't start.
                    try? await Agent.phone { try Hand.open("com.apple.calculator") }
                    try? await Task.sleep(for: .seconds(1))
                    Agent.record("switch test: Calculator in front, /voice/on -> \(await call("/voice/on")), on \(await Voice.shared.on)")
                    // 2. As the Shortcut does: open the app, and call at once.
                    _ = Phone.openApp(Hand.me)
                    let a = Date()
                    let r = await call("/voice/on")
                    Agent.record("switch test: app just opened, /voice/on -> \(r) after \(Int(-a.timeIntervalSinceNow * 1000)) ms, on \(await Voice.shared.on)")
                    // 3. Go elsewhere and listen.
                    try? await Agent.phone { try Hand.open("com.apple.calculator") }
                    let seen = Voice.lastLoud
                    try? await Task.sleep(for: .seconds(2))
                    Agent.record("switch test: sound in the background \(Voice.lastLoud > seen); speak now")
                    _ = await call("/voice/on")
                    for _ in 0..<25 {
                        Voice.loudest = -100
                        try? await Task.sleep(for: .seconds(1))
                        Agent.record("level \(Int(Voice.loudest)) dB, heard: \(await Voice.shared.hearing.count) characters")
                    }
                    Agent.record("finished")
                }
            }
            if let name = ProcessInfo.processInfo.environment["AIRSWIPE_VOICEFILE"], Hand.selfInFront, !started {
                started = true
                Task { await Voice.shared.start(file: Agent.log.deletingLastPathComponent().appendingPathComponent(name)) }
            }
            if let task, Hand.selfInFront, !started { started = true; Agent.shared.start(task) }
            if ProcessInfo.processInfo.environment["AIRSWIPE_SHOT"] != nil, started, !Agent.shared.running, Hand.selfInFront, !shot {
                shot = true
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) { try? Hand.jpeg().write(to: Agent.log.deletingLastPathComponent().appendingPathComponent("chat.jpg")) }
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.25))
        }
    }

    @MainActor private func show() {
        guard window == nil, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        Look.titles()
        let w = ChatWindow(windowScene: scene)
        w.rootViewController = UIHostingController(rootView: Root())
        w.windowLevel = .normal + 1
        w.makeKeyAndVisible()
        Camera.shared.attach(to: w)
        window = w
        Bright.shared.start(scene)
        Agent.record("chat shown")
        guard let pages = ProcessInfo.processInfo.environment["AIRSWIPE_SHOW"] else { return }
        // For screenshots from a computer: each of these pages for some seconds.
        Task { @MainActor in
            for p in pages.split(separator: ",").map(String.init) {
                pretend(p)
                w.rootViewController = UIHostingController(rootView: Root(show: p))
                try? await Task.sleep(for: .seconds(2))
                Agent.record("showing \(p)")
                try? await Task.sleep(for: .seconds(1.5))
            }
            Agent.record("finished")
        }
    }

    /// A state to look at, without a model or a microphone. See Root.
    @MainActor private func pretend(_ page: String) {
        let (agent, voice) = (Agent.shared, Voice.shared)
        let task = "Text Mia that I’m ten minutes late"
        agent.lines = []; agent.running = false; agent.question = nil; agent.outcome = nil; voice.on = false; voice.hearing = ""; Voice.loudness = 0
        if ["working", "asking", "conversation"].contains(page) { agent.add(.user, task) }
        switch page {
        case "listening": voice.on = true; voice.hearing = task; Voice.loudness = 0.7
        case "working": agent.running = true
        case "asking": agent.running = true; agent.question = Question(text: "Allow “Send”?", yesNo: true) { _ in }
        case "answer": agent.running = true; agent.question = Question(text: "Which Mia do you mean, Mia Berg or Mia Lind?", yesNo: false) { _ in }
        case "conversation": agent.add(.agent, "Sent to Mia.")
        case "result": agent.outcome = Line(kind: .agent, text: "Mia Berg got your message at 10:42 and answered that she already ordered for both of you.")
        // Only looks right while Claude is the provider.
        case "signedout": Claude.shared.pretendSignedOut(); agent.outcome = Line(kind: .problem, text: Claude.signedOutText)
        default: break
        }
    }

    /// A computer can leave the key in a file. Move it to the Keychain.
    @MainActor private func takeKey() {
        let file = Agent.log.deletingLastPathComponent().appendingPathComponent("openai.key")
        guard let key = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        let saved = Key.save(key, .openai)
        try? FileManager.default.removeItem(at: file)
        // Also when signed in with ChatGPT: whoever leaves a key wants it used.
        if saved { Agent.shared.choose(.openai) }
        Agent.record("key moved to the Keychain: \(saved)")
    }
}

