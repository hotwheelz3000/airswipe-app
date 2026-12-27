import Foundation

/// What one task did and how long that took, to show in the conversation. Only in memory. See Conversation.
struct Trace: Identifiable {
    /// Something done on the phone, such as touches that ran together, or a screenshot.
    struct Action {
        var what: [String]
        let from: Date
        let to: Date
        var problem: String?
        var seconds: Double { to.timeIntervalSince(from) }
    }
    /// One request to the model, and what was done for its reply.
    struct Turn {
        let asked: Date
        /// When its first step had arrived. Claude Code gives them all at the end.
        var first: Date?
        var replied: Date?
        var calls: [String] = []
        var actions: [Action] = []
        var sent = 0, cached = 0, received = 0
        /// The model asked, if not the one of the task. See Quick.
        var by: String?

        func model(_ now: Date) -> Double { (replied ?? now).timeIntervalSince(asked) }
        var tools: Double { actions.reduce(0) { $0 + $1.seconds } }
        /// Steps can run while the model still writes the next ones.
        func both(_ now: Date) -> Double {
            actions.reduce(0) { $0 + max(0, min($1.to, replied ?? now).timeIntervalSince(max($1.from, asked))) }
        }
    }

    let id = UUID()
    let model: String
    let began = Date()
    var ended: Date?
    /// Before the first turn.
    var start: [Action] = []
    var turns: [Turn] = []

    func total(_ now: Date) -> Double { (ended ?? now).timeIntervalSince(began) }
    func thinking(_ now: Date) -> Double { turns.reduce(0) { $0 + $1.model(ended ?? now) } }
    var tools: Double { start.reduce(0) { $0 + $1.seconds } + turns.reduce(0) { $0 + $1.tools } }
    func both(_ now: Date) -> Double { turns.reduce(0) { $0 + $1.both(ended ?? now) } }
    /// Neither: starting Claude Code, and short waits for the screen.
    func other(_ now: Date) -> Double { max(0, total(now) - thinking(now) - tools + both(now)) }

    static func time(_ s: Double) -> String { s < 0.9995 ? "\(Int((s * 1000).rounded())) ms" : s < 59.95 ? String(format: "%.1f s", s) : "\(Int(s.rounded()) / 60) min \(Int(s.rounded()) % 60) s" }
    static func count(_ n: Int) -> String { n < 1000 ? "\(n)" : String(format: "%.1fk", Double(n) / 1000) }
}

/// Writes down a trace while its task runs, from any thread.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var trace: Trace
    private let show: (Trace) -> Void

    /// show gets the trace after each change, on the main thread.
    init(_ t: Trace, show: @escaping (Trace) -> Void) { trace = t; self.show = show }

    private func change(_ f: (inout Trace) -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard trace.ended == nil else { return }
        f(&trace)
        let now = trace, show = show
        DispatchQueue.main.async { show(now) } // in the lock, so that they come in order
    }
    private func last(_ f: @escaping (inout Trace.Turn) -> Void) { change { if !$0.turns.isEmpty { f(&$0.turns[$0.turns.count - 1]) } } }

    /// The model is asked.
    func turn(by: String? = nil) { change { $0.turns.append(.init(asked: Date(), by: by)) } }
    func firstStep() { last { if $0.first == nil { $0.first = Date() } } }
    /// Its reply is complete, or broke off.
    func replied(_ calls: [String], sent: Int = 0, cached: Int = 0, received: Int = 0) {
        last { $0.replied = Date(); $0.calls = calls; $0.sent = sent; $0.cached = cached; $0.received = received }
    }
    func did(_ what: [String], from: Date, problem: String? = nil) {
        let a = Trace.Action(what: what, from: from, to: Date(), problem: problem)
        change { if $0.turns.isEmpty { $0.start.append(a) } else { $0.turns[$0.turns.count - 1].actions.append(a) } }
    }
    func end() { change { t in
        let now = Date()
        if let i = t.turns.indices.last, t.turns[i].replied == nil { t.turns[i].replied = now }
        t.ended = now
    } }
}
