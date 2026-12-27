import CryptoKit
import Foundation
import Network

/// Serves the page that Claude Code runs in, on this phone only. Everything needs a secret, as other apps can reach the port.
/// Linux in the page has no network of its own. Its connections come here over the Wisp protocol
/// (https://github.com/MercuryWorkshop/wisp-protocol) and go on as they are, so TLS stays between Claude Code and Anthropic.
final class Local: @unchecked Sendable {
    /// Fixed, as the page's disk belongs to its address.
    static let port: UInt16 = 8724
    let secret = Data((0..<24).map { _ in UInt8.random(in: 0...255) }).map { String(format: "%02x", $0) }.joined()
    var page: String { "http://localhost:\(Self.port)/\(secret)/index.html" }

    /// The only servers that Linux can reach: Anthropic's, and Alpine's for packages.
    static let hosts = ["anthropic.com", "claude.ai", "claude.com", "alpinelinux.org"]
    static func allowed(_ host: String, _ port: UInt16) -> Bool {
        let h = host.lowercased()
        return (port == 443 || port == 80) && hosts.contains { h == $0 || h.hasSuffix(".\($0)") }
    }

    private let root: URL
    private let mcp: (JSON) async -> JSON?
    private let refused: (String) -> Void
    /// Only for tests: other names, and where they go on this computer.
    var also: [String: UInt16] = [:]
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "local", qos: .userInitiated)

    /// mcp answers one JSON-RPC message, or nil if it needs no answer.
    init(root: URL, refused: @escaping (String) -> Void, mcp: @escaping (JSON) async -> JSON?) { self.root = root; self.refused = refused; self.mcp = mcp }

    func start() throws {
        guard listener == nil else { return }
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!)
        p.allowLocalEndpointReuse = true
        let l = try NWListener(using: p)
        l.newConnectionHandler = { [weak self] c in guard let self else { return c.cancel() }; c.start(queue: self.queue); self.read(c, Data()) }
        l.stateUpdateHandler = { [weak self] s in if case .failed = s { self?.listener?.cancel(); self?.listener = nil } }
        l.start(queue: queue)
        listener = l
    }

    // MARK: HTTP

    private func read(_ c: NWConnection, _ got: Data) {
        if let end = got.range(of: Data("\r\n\r\n".utf8)) {
            let lines = String(decoding: got[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            var head: [String: String] = [:]
            for l in lines.dropFirst() { if let i = l.firstIndex(of: ":") { head[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) } }
            let length = Int(head["content-length"] ?? "") ?? 0
            guard length >= 0, length < 1 << 24 else { return c.cancel() }
            let body = got[end.upperBound...]
            if body.count >= length {
                let first = lines[0].split(separator: " ")
                guard first.count == 3 else { return c.cancel() }
                return answer(c, String(first[0]), String(first[1].split(separator: "?")[0]), head, Data(body.prefix(length)), rest: Data(body.dropFirst(length)))
            }
        } else if got.count > 1 << 16 { return c.cancel() }
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, error in
            guard let d, !d.isEmpty else { return c.cancel() }
            self.read(c, got + d)
        }
    }

    private func reply(_ c: NWConnection, _ status: String, _ head: [String] = [], _ body: Data = Data(), rest: Data) {
        let h = (["HTTP/1.1 \(status)", "Content-Length: \(body.count)"] + head).joined(separator: "\r\n") + "\r\n\r\n"
        c.send(content: Data(h.utf8) + body, completion: .contentProcessed { e in if e == nil { self.read(c, rest) } else { c.cancel() } })
    }

    private func answer(_ c: NWConnection, _ method: String, _ path: String, _ head: [String: String], _ body: Data, rest: Data) {
        if path == "/mcp" {
            guard head["authorization"] == "Bearer \(secret)" else { return reply(c, "401 Unauthorized", rest: rest) }
            guard method == "POST" else { return reply(c, "405 Method Not Allowed", rest: rest) }
            guard let m = (try? JSONSerialization.jsonObject(with: body)) as? JSON else { return reply(c, "400 Bad Request", rest: rest) }
            Task {
                guard let a = await mcp(m), let out = try? JSONSerialization.data(withJSONObject: a) else { return self.reply(c, "202 Accepted", rest: rest) }
                self.reply(c, "200 OK", ["Content-Type: application/json"], out, rest: rest)
            }
            return
        }
        let mine = "/\(secret)/"
        guard path.hasPrefix(mine), !path.contains("..") else { return reply(c, "404 Not Found", rest: rest) }
        let name = String(path.dropFirst(mine.count))
        if name == "wisp/", let key = head["sec-websocket-key"] {
            let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
            c.send(content: Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8), completion: .contentProcessed { _ in })
            return Relay(c, queue, refused, also).start(rest)
        }
        guard method == "GET" || method == "HEAD", let f = try? FileHandle(forReadingFrom: root.appendingPathComponent(name)), let size = try? Int(f.seekToEnd()) else { return reply(c, "404 Not Found", rest: rest) }
        defer { try? f.close() }
        var a = 0, z = size - 1, status = "200 OK"
        // The isolation headers let the page share memory with its workers, which Linux needs.
        var h = ["Accept-Ranges: bytes", "Cache-Control: no-cache", "Cross-Origin-Opener-Policy: same-origin", "Cross-Origin-Embedder-Policy: require-corp", "Cross-Origin-Resource-Policy: same-origin"]
        h.append("Content-Type: " + (["html": "text/html", "js": "text/javascript", "mjs": "text/javascript", "wasm": "application/wasm"][(name as NSString).pathExtension] ?? "application/octet-stream"))
        if let r = head["range"], r.hasPrefix("bytes=") {
            let n = r.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard n.count == 2, let from = Int(n[0]), from < size else { return reply(c, "416 Range Not Satisfiable", rest: rest) }
            a = from; z = min(Int(n[1]) ?? size - 1, size - 1)
            guard z >= a else { return reply(c, "416 Range Not Satisfiable", rest: rest) }
            status = "206 Partial Content"; h.append("Content-Range: bytes \(a)-\(z)/\(size)")
        }
        if method == "HEAD" {
            return c.send(content: Data((["HTTP/1.1 \(status)", "Content-Length: \(z - a + 1)"] + h).joined(separator: "\r\n").utf8) + Data("\r\n\r\n".utf8), completion: .contentProcessed { _ in self.read(c, rest) })
        }
        try? f.seek(toOffset: UInt64(a))
        reply(c, status, h, (try? f.read(upToCount: z - a + 1)) ?? Data(), rest: rest)
    }
}

/// One WebSocket from the page, with all connections of Linux in it.
private final class Relay: @unchecked Sendable {
    private let ws: NWConnection, queue: DispatchQueue, refused: (String) -> Void, also: [String: UInt16]
    private var streams: [UInt32: NWConnection] = [:]
    private var got = Data(), message = Data()
    private static let window: UInt32 = 128

    init(_ ws: NWConnection, _ queue: DispatchQueue, _ refused: @escaping (String) -> Void, _ also: [String: UInt16]) { self.ws = ws; self.queue = queue; self.refused = refused; self.also = also }

    func start(_ rest: Data) { got = rest; grant(0); frames(); receive() }

    private func close() { for s in streams.values { s.cancel() }; streams = [:]; ws.cancel() }

    private func receive() {
        ws.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { d, _, _, _ in
            guard let d, !d.isEmpty else { return self.close() }
            self.got.append(d)
            self.frames()
            self.receive()
        }
    }

    private func send(_ opcode: UInt8, _ body: Data, then: @escaping () -> Void = {}) {
        var h = Data([0x80 | opcode])
        if body.count < 126 { h.append(UInt8(body.count)) }
        else if body.count < 1 << 16 { h.append(126); h.append(contentsOf: [UInt8(body.count >> 8), UInt8(body.count & 255)]) }
        else { h.append(127); for i in (0..<8).reversed() { h.append(UInt8(body.count >> (8 * i) & 255)) } }
        ws.send(content: h + body, completion: .contentProcessed { e in if e == nil { then() } else { self.close() } })
    }

    private func frames() {
        while got.count >= 2 {
            let b = [UInt8](got.prefix(14))
            var at = 2, n = Int(b[1] & 127)
            if n == 126 { guard b.count >= 4 else { return }; n = Int(b[2]) << 8 | Int(b[3]); at = 4 }
            else if n == 127 { guard b.count >= 10 else { return }; n = b[2..<10].reduce(0) { ($0 & 0xffffff) << 8 | Int($1) }; at = 10 }
            guard b[1] & 128 != 0, n < 1 << 24 else { return close() } // a page always masks what it sends
            guard got.count >= at + 4 + n else { return }
            let mask = [UInt8](got.dropFirst(at).prefix(4))
            var body = [UInt8](got.dropFirst(at + 4).prefix(n))
            for i in body.indices { body[i] ^= mask[i & 3] }
            got = Data(got.dropFirst(at + 4 + n))
            switch b[0] & 15 {
            case 0, 1, 2:
                message.append(contentsOf: body)
                if b[0] & 128 != 0 { let m = message; message = Data(); packet(m) }
            case 8: return close()
            case 9: send(10, Data(body))
            default: break
            }
        }
    }

    private func wisp(_ type: UInt8, _ id: UInt32, _ body: Data, then: @escaping () -> Void = {}) {
        send(2, Data([type]) + withUnsafeBytes(of: id.littleEndian) { Data($0) } + body, then: then)
    }
    private func grant(_ id: UInt32) { wisp(3, id, withUnsafeBytes(of: Self.window.littleEndian) { Data($0) }) }
    private func end(_ id: UInt32, _ why: UInt8) { if let s = streams.removeValue(forKey: id) { s.cancel(); wisp(4, id, Data([why])) } }

    private func packet(_ m: Data) {
        let b = [UInt8](m)
        guard b.count >= 5 else { return }
        let id = UInt32(b[1]) | UInt32(b[2]) << 8 | UInt32(b[3]) << 16 | UInt32(b[4]) << 24, body = b[5...]
        switch b[0] {
        case 1:
            guard body.count > 3, streams[id] == nil else { return wisp(4, id, Data([0x41])) }
            let port = UInt16(b[6]) | UInt16(b[7]) << 8, host = String(decoding: b[8...], as: UTF8.self)
            let to: NWEndpoint
            if b[5] == 1, host == "phone.airswipe", port == 80 { to = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Local.port)!) }
            else if b[5] == 1, let p = also[host] { to = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: p)!) }
            else if b[5] == 1, Local.allowed(host, port) { to = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!) }
            else { refused("\(host):\(port)"); return wisp(4, id, Data([0x48])) }
            let s = NWConnection(to: to, using: .tcp)
            streams[id] = s
            s.stateUpdateHandler = { [weak self, weak s] st in
                guard let self, let s, self.streams[id] === s else { return }
                switch st { case .failed, .waiting: self.end(id, 0x42); default: break }
            }
            s.start(queue: queue)
            pull(id, s)
        case 2:
            guard let s = streams[id] else { return }
            s.send(content: Data(body), completion: .contentProcessed { [weak self] e in
                guard let self, self.streams[id] === s else { return }
                if e == nil { self.sent[id, default: 0] += 1; if self.sent[id]! >= Self.window / 2 { self.sent[id] = 0; self.grant(id) } } else { self.end(id, 0x03) }
            })
        case 4: streams.removeValue(forKey: id)?.cancel(); sent[id] = nil
        default: break
        }
    }
    private var sent: [UInt32: UInt32] = [:]

    private func pull(_ id: UInt32, _ s: NWConnection) {
        s.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] d, _, done, error in
            guard let self, self.streams[id] === s else { return }
            // The next piece waits until the page has taken this one.
            if let d, !d.isEmpty { self.wisp(2, id, d) { if done || error != nil { self.end(id, 2) } else { self.pull(id, s) } } } else { self.end(id, 2) }
        }
    }
}

/// The tools that Claude Code gets, as an MCP server (https://modelcontextprotocol.io).
enum MCP {
    static func answer(_ m: JSON, tools: () -> [JSON], call: (String, JSON) async -> [JSON]) async -> JSON? {
        guard let id = m["id"], let method = m["method"] as? String else { return nil } // a notification
        func result(_ r: JSON) -> JSON { ["jsonrpc": "2.0", "id": id, "result": r] }
        let p = m["params"] as? JSON ?? [:]
        switch method {
        case "initialize": return result(["protocolVersion": p["protocolVersion"] as? String ?? "2025-06-18", "capabilities": ["tools": JSON()], "serverInfo": ["name": "airswipe", "version": "1"]])
        case "ping": return result([:])
        case "tools/list": return result(["tools": tools()])
        case "tools/call": return result(["content": await call(p["name"] as? String ?? "", p["arguments"] as? JSON ?? [:])])
        default: return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "unknown method"] as JSON]
        }
    }
}
