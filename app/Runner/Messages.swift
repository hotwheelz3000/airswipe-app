import Foundation

/// The loop of Pixel.swift with an Anthropic key: https://platform.claude.com/docs/en/api/messages
/// Claude's thinking is tied to everything before it, so what was sent once is never changed or taken out.
/// The screenshots are small, about 500 tokens each, and mostly read from the cache.
struct Messages {
    static let version = "2026-10-21"
    let key: String
    let setup: Setup

    struct Reply {
        var content: [JSON] = []
        var stop = ""
        var sent = 0, cached = 0, received = 0
        var calls: [Call] {
            content.filter { $0["type"] as? String == "tool_use" }.map { Call(id: $0["id"] as? String ?? "", name: $0["name"] as? String ?? "", args: $0["input"] as? JSON ?? [:]) }
        }
        var text: String { content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined() }
    }

    /// Puts a reply together from its events.
    struct Reader {
        private(set) var reply = Reply()
        private(set) var ended = false
        private var written: [Int: String] = [:], blocks: [Int: JSON] = [:]
        private var first: Int?, items = Items()

        /// Returns the steps that this event completes, of the first act only: a later one may depend on it.
        mutating func read(_ e: JSON) -> [JSON] {
            let i = e["index"] as? Int ?? 0
            switch e["type"] as? String {
            case "message_start":
                let u = (e["message"] as? JSON)?["usage"] as? JSON ?? [:]
                reply.cached = u["cache_read_input_tokens"] as? Int ?? 0
                reply.sent = (u["input_tokens"] as? Int ?? 0) + (u["cache_creation_input_tokens"] as? Int ?? 0) + reply.cached
            case "content_block_start":
                let b = e["content_block"] as? JSON ?? [:]
                blocks[i] = b
                if first == nil, b["type"] as? String == "tool_use" { first = b["name"] as? String == "act" ? i : -1 }
            case "content_block_delta":
                let d = e["delta"] as? JSON ?? [:]
                func add(_ k: String) { let old = blocks[i]?[k] as? String ?? ""; blocks[i]?[k] = old + (d[k] as? String ?? "") }
                switch d["type"] as? String {
                case "text_delta": add("text")
                case "thinking_delta": add("thinking")
                case "signature_delta": add("signature")
                case "input_json_delta":
                    let s = d["partial_json"] as? String ?? ""
                    written[i, default: ""] += s
                    if i == first { return items.add(s) }
                default: break
                }
            case "message_delta":
                reply.stop = (e["delta"] as? JSON)?["stop_reason"] as? String ?? reply.stop
                reply.received = (e["usage"] as? JSON)?["output_tokens"] as? Int ?? reply.received
            case "message_stop":
                for (i, s) in written where !s.isEmpty { blocks[i]?["input"] = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? JSON ?? [:] }
                // An empty text can't be sent back.
                reply.content = blocks.sorted { $0.key < $1.key }.map(\.value).filter { $0["type"] as? String != "text" || $0["text"] as? String != "" }
                ended = true
            default: break
            }
            return []
        }
    }

    func body(_ messages: [JSON]) -> JSON {
        // The steps arrive while they are written. Pixel.parse checks each one.
        let tools: [JSON] = Pixel.tools(setup.style).map {
            ["name": $0["name"] ?? "", "description": $0["description"] ?? "", "input_schema": $0["parameters"] ?? JSON(), "eager_input_streaming": true]
        }
        return ["model": setup.model, "max_tokens": 16000, "stream": true, "system": Pixel.instructions(setup.style), "tools": tools,
                "output_config": ["effort": setup.effort], "cache_control": ["type": "ephemeral"], "messages": messages]
    }

    func next(_ messages: [JSON], step: (JSON) -> Void) async throws -> Reply {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!, timeoutInterval: 60)
        req.httpMethod = "POST"
        for (k, v) in ["Content-Type": "application/json", "x-api-key": key, "anthropic-version": Self.version] { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body(messages), options: .sortedKeys)
        for attempt in 1... {
            try Task.checkCancellation()
            var stepped = false, code = 0, why = "the reply broke off", after: Double?
            do {
                let (bytes, res) = try await URLSession.shared.bytes(for: req)
                let http = res as? HTTPURLResponse
                code = http?.statusCode ?? 0
                after = Double(http?.value(forHTTPHeaderField: "retry-after") ?? "")
                if code == 200 {
                    var reader = Reader()
                    for try await line in bytes.lines where line.hasPrefix("data: ") {
                        guard let e = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8))) as? JSON else { continue }
                        if e["type"] as? String == "error" { why = (e["error"] as? JSON)?["message"] as? String ?? why; break }
                        for s in reader.read(e) { stepped = true; step(s) }
                        if reader.ended { return reader.reply }
                    }
                } else {
                    var data = Data()
                    for try await b in bytes { data.append(b) }
                    why = (((try? JSONSerialization.jsonObject(with: data)) as? JSON)?["error"] as? JSON)?["message"] as? String ?? "no reason given"
                }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                code = 0
                why = error.localizedDescription
            }
            if stepped { throw Model.Dropped() }
            if code == 401 { throw PhoneError.failed("Anthropic didn't accept the key. Add another in Settings.") }
            guard attempt < 6, code == 0 || code == 200 || code == 429 || code >= 500 else { throw PhoneError.failed("the model refused (HTTP \(code)): \(why)") }
            let wait = min(after ?? Double(attempt * (code == 429 ? 5 : 2)), 60)
            Agent.record("waiting \(Int(wait)) s for the model (\(code == 0 || code == 200 ? "connection" : "HTTP \(code)"))")
            try await Task.sleep(for: .seconds(wait))
        }
        fatalError()
    }

    private static func shot(_ style: Style, _ trace: Recorder?) async throws -> [JSON] {
        let (image, names) = try await Pixel.look(style, trace)
        return [["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": image] as JSON]] + (names.map { [text($0)] } ?? [])
    }
    private static func text(_ s: String) -> JSON { ["type": "text", "text": s] }
    private static func heard(_ s: [String]) -> JSON { text(Words.said(s)) }

    static func loop(_ task: String, key: String, _ setup: Setup, _ stats: Agent.Stats) async throws -> (Bool, String) {
        Hand.hidden = []
        let model = Messages(key: key, setup: setup)
        func check() async throws {
            if let block = stats.block, block(try await Agent.phone { try Hand.read() }) { throw PhoneError.failed("stopped: this screen must not be sent in this test") }
        }
        try await check()
        var messages: [JSON] = [["role": "user", "content": [text("Task: \(task)\n\nScreenshot now:")] + (try await shot(setup.style, stats.trace))]]
        for _ in 1...25 {
            stats.turns += 1
            let asked = Date(), runner = Pixel.Runner(stats.trace, listed: setup.style.lists)
            stats.trace?.turn()
            var streamed = 0
            func run(_ raw: JSON) { if let s = Pixel.parse(raw) { runner.add(s) } else { Agent.record("not a step: \(raw)") } }
            var reply: Reply?
            do {
                reply = try await model.next(messages) { raw in
                    if streamed == 0 { Agent.record("turn \(stats.turns): first step after \(String(format: "%.2f", -asked.timeIntervalSinceNow)) s") }
                    streamed += 1
                    stats.trace?.firstStep()
                    run(raw)
                }
            } catch is Model.Dropped { Agent.record("reply broke off") }
            var content: [JSON] = []
            stats.trace?.replied(reply.map { $0.calls.isEmpty ? ["answer"] : $0.calls.map(\.name) } ?? ["broke off"], sent: reply?.sent ?? 0, cached: reply?.cached ?? 0, received: reply?.received ?? 0)
            if let reply {
                stats.sent += reply.sent; stats.cached += reply.cached; stats.received += reply.received
                switch reply.stop {
                case "tool_use": break
                case "end_turn", "stop_sequence":
                    let late = Voice.take()
                    guard !late.isEmpty, !reply.content.isEmpty else { return (true, reply.text) }
                    Voice.putBack(late)
                case "refusal": throw PhoneError.failed("Claude declined this task.")
                default: throw PhoneError.failed("the model stopped early (\(reply.stop))")
                }
                messages.append(["role": "assistant", "content": reply.content])
                let calls = reply.calls
                for (i, c) in calls.enumerated() where c.name == "act" {
                    let all = c.args["steps"] as? [JSON] ?? []
                    for raw in i == 0 ? Array(all.dropFirst(streamed)) : all { run(raw) }
                }
                await runner.finished()
                var said = Voice.take()
                if let c = calls.first, c.name == "finish" {
                    // Something said during the last turn comes first.
                    if said.isEmpty { return (c.args["done"] as? Bool ?? false, c.args["result"] as? String ?? "") }
                }
                try await Task.sleep(for: .milliseconds(150)) // the effect of the last touch shows a moment after it
                said += Voice.take()
                let report = runner.report()
                for (i, c) in calls.enumerated() {
                    let out = c.name != "finish" ? report.isEmpty ? "done" : report
                        : i == 0 ? "Not finished: the owner said something while you were finishing." : "not done: look at the new screenshot first"
                    content.append(["type": "tool_result", "tool_use_id": c.id, "content": out])
                }
                if !said.isEmpty { content.append(heard(said)) }
            } else {
                await runner.finished()
                content.append(text("Your reply broke off. \(runner.count) steps of it ran.\n\(runner.report())"))
            }
            stats.steps += runner.count
            Agent.record("turn \(stats.turns): \(runner.count) steps done after \(String(format: "%.2f", -asked.timeIntervalSinceNow)) s")
            try await check()
            for p in runner.photos {
                content += [text(Pixel.seen), ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": p.base64EncodedString()] as JSON]]
            }
            content += [text("Screenshot now:")] + (try await shot(setup.style, stats.trace))
            messages.append(["role": "user", "content": content])
        }
        throw PhoneError.failed("stopped: not done after 25 turns")
    }
}
