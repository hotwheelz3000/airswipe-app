import Network
import UIKit
import XCTest

/// Answers WDA's HTTP API, so the airswipe computer daemon can use this app in place of WebDriverAgent.
/// Like WDA it has no password: the daemon tells it to listen on the address of its encrypted tunnel to the
/// phone (USE_IP, USE_PORT), which nothing else can reach.
final class Server {
    static let shared = Server()
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "server")
    /// The last screen read for /element, so element IDs stay valid until the next read.
    private var seen: Screen?

    func start() {
        let env = ProcessInfo.processInfo.environment
        guard let ip = env["USE_IP"], let port = env["USE_PORT"].flatMap(UInt16.init) else { return }
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!)
        p.allowLocalEndpointReuse = true
        do { listener = try NWListener(using: p) } catch { return Agent.record("server: can't listen: \(error.localizedDescription)") }
        listener?.newConnectionHandler = { [weak self] c in self?.serve(c) }
        listener?.stateUpdateHandler = { s in if case .ready = s { Agent.record("server: listening for a computer") } }
        listener?.start(queue: queue)
    }

    // MARK: HTTP

    private func serve(_ c: NWConnection) {
        c.start(queue: queue)
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ got: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, end, error in
            guard let self else { return }
            var got = got
            if let data { got.append(data) }
            if let head = got.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(decoding: got[..<head.lowerBound], as: UTF8.self)
                let length = header.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
                let body = got[head.upperBound...]
                if body.count >= length {
                    let first = header.split(separator: "\r\n").first?.split(separator: " ") ?? []
                    let method = first.count > 0 ? String(first[0]) : "", path = first.count > 1 ? String(first[1]) : "/"
                    Task.detached { await self.reply(c, method, path, Data(body.prefix(length))) }
                    return
                }
            }
            if end || error != nil { c.cancel(); return }
            self.read(c, got)
        }
    }

    private func reply(_ c: NWConnection, _ method: String, _ path: String, _ body: Data) async {
        let args = (try? JSONSerialization.jsonObject(with: body)) as? JSON ?? [:]
        var status = 200, value: Any = NSNull()
        do { value = try await handle(method, path.split(separator: "?").first.map(String.init) ?? path, args) ?? NSNull() }
        catch let e as WDAError { status = e.status; value = ["error": e.name, "message": e.message] }
        catch { status = 500; value = ["error": "unknown error", "message": error.localizedDescription] }
        let json: JSON = ["value": value, "sessionId": Self.session]
        let out = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: application/json\r\nContent-Length: \(out.count)\r\nConnection: close\r\n\r\n"
        c.send(content: Data(head.utf8) + out, completion: .contentProcessed { _ in c.cancel() })
    }

    struct WDAError: Error {
        var status: Int
        var name: String
        var message: String
        init(status: Int = 400, name: String = "invalid argument", message: String) { self.status = status; self.name = name; self.message = message }
    }

    static let session = "airswipe"

    // MARK: Endpoints

    private func handle(_ method: String, _ path: String, _ a: JSON) async throws -> Any? {
        // Requests under /session/ID/ are the same as without it.
        var parts = path.split(separator: "/").map(String.init)
        if parts.first == "session", parts.count >= 2 { parts.removeFirst(2) }
        let route = "\(method) /\(parts.joined(separator: "/"))"
        // A computer is using the phone: a task started on the phone gives way.
        if method == "POST", await Agent.shared.running { await Agent.shared.stop(); Agent.record("server: the computer took over from a task") }

        switch route {
        case "GET /status":
            return ["ready": true, "message": "airswipe is ready", "state": "success", "build": ["productBundleIdentifier": Hand.me]]
        case "POST /session", "POST /":
            return ["sessionId": Self.session, "capabilities": [:] as JSON]
        case "GET /", "DELETE /":
            return [:] as JSON
        case "GET /appium/settings", "POST /appium/settings":
            return (a["settings"] as? JSON) ?? [:] as JSON
        case "GET /wda/locked":
            return await MainActor.run { !UIApplication.shared.isProtectedDataAvailable }
        case "GET /wda/activeAppInfo":
            let s = try await Agent.phone { try Hand.read() }
            let id = Hand.bundle(s.pid) ?? Phone.bundle(ofProcess: s.pid) ?? ""
            return ["pid": Int(s.pid), "bundleId": id, "name": s.app, "processArguments": [:] as JSON]
        case "GET /wda/screen":
            let size = Hand.size
            return ["screenSize": ["width": size.width, "height": size.height], "statusBarSize": ["width": size.width, "height": 54], "scale": await MainActor.run { UIScreen.main.scale }]
        case "GET /window/size", "GET /window/rect":
            return ["x": 0, "y": 0, "width": Hand.size.width, "height": Hand.size.height]
        case "GET /screenshot":
            return try await Agent.phone { XCUIScreen.main.screenshot().pngRepresentation.base64EncodedString() }
        case "GET /source", "GET /wda/accessibleSource":
            let s = try await Agent.phone { try Hand.read() }
            seen = s
            return route.hasSuffix("accessibleSource") ? s.text : s.xml
        case "POST /wda/homescreen":
            // Answers once the Home Screen is in front, as WDA does.
            try await Agent.phone {
                Hand.goHome()
                // Each look takes about 0.3 s; at most about 2 s.
                for _ in 0..<6 {
                    if let s = try? Hand.read(), Hand.bundle(s.pid) == "com.apple.springboard" { break }
                }
            }
        case "POST /wda/apps/launch", "POST /wda/apps/activate", "POST /wda/apps/launchUnattached":
            guard let id = a["bundleId"] as? String else { throw WDAError(message: "bundleId is required") }
            try await Agent.phone { try Hand.open(id) }
        case "POST /wda/apps/terminate":
            guard let id = a["bundleId"] as? String else { throw WDAError(message: "bundleId is required") }
            Phone.closeApp(id)
            return true
        case "POST /wda/tap", "POST /wda/tap/0":
            let p = try point(a)
            try await Agent.phone { try Hand.tap(p) }
        case "POST /wda/doubleTap":
            let p = try point(a)
            try await Agent.phone { try Hand.doubleTap(p) }
        case "POST /wda/touchAndHold":
            let p = try point(a)
            try await Agent.phone { try Hand.tap(p, hold: a["duration"] as? Double ?? 1) }
        case "POST /wda/dragfromtoforduration":
            guard let x0 = a["fromX"] as? Double, let y0 = a["fromY"] as? Double, let x1 = a["toX"] as? Double, let y1 = a["toY"] as? Double else { throw WDAError(message: "fromX, fromY, toX and toY are required") }
            try await Agent.phone { try Hand.swipe(from: CGPoint(x: x0, y: y0), to: CGPoint(x: x1, y: y1), pause: a["duration"] as? Double ?? 0.05) }
        case "POST /wda/swipe":
            let w = Hand.size.width, h = Hand.size.height
            let (from, to): (CGPoint, CGPoint)
            switch a["direction"] as? String {
            case "up": (from, to) = (CGPoint(x: w / 2, y: h * 0.7), CGPoint(x: w / 2, y: h * 0.3))
            case "down": (from, to) = (CGPoint(x: w / 2, y: h * 0.3), CGPoint(x: w / 2, y: h * 0.7))
            case "left": (from, to) = (CGPoint(x: w * 0.8, y: h / 2), CGPoint(x: w * 0.2, y: h / 2))
            case "right": (from, to) = (CGPoint(x: w * 0.2, y: h / 2), CGPoint(x: w * 0.8, y: h / 2))
            default: throw WDAError(message: "direction must be up, down, left or right")
            }
            try await Agent.phone { try Hand.swipe(from: from, to: to) }
        case "POST /wda/keys", "POST /keys":
            let text = (a["value"] as? [String])?.joined() ?? a["text"] as? String ?? ""
            try await Agent.phone { try Hand.type(text) }
        case "POST /actions":
            let paths = try Self.pointerPaths(a)
            try await Agent.phone { try Hand.touch(paths) }
        case "DELETE /actions":
            return nil
        case "POST /element", "POST /elements":
            let s = try await Agent.phone { try Hand.read() }
            seen = s
            let found = try find(s, a)
            if route.hasSuffix("elements") { return found.map { ["ELEMENT": "e\($0)", "element-6066-11e4-a52e-4f735466cecf": "e\($0)"] } }
            guard let i = found.first else { throw WDAError(status: 404, name: "no such element", message: "No element matches \(a["value"] ?? "")") }
            return ["ELEMENT": "e\(i)", "element-6066-11e4-a52e-4f735466cecf": "e\(i)"]
        default:
            if parts.count >= 2, parts[0] == "element" { return try await element(method, parts, a) }
            throw WDAError(status: 404, name: "unknown command", message: "airswipe doesn't do \(method) \(path)")
        }
        return nil
    }

    private func point(_ a: JSON) throws -> CGPoint {
        guard let x = a["x"] as? Double, let y = a["y"] as? Double else { throw WDAError(message: "x and y are required") }
        return CGPoint(x: x, y: y)
    }

    /// Finds elements by their label, as WDA's "accessibility id", "name" and "id" do. A predicate may use label or name.
    private func find(_ s: Screen, _ a: JSON) throws -> [Int] {
        let using = a["using"] as? String ?? "", value = a["value"] as? String ?? ""
        switch using {
        case "accessibility id", "name", "id", "link text":
            return s.elements.indices.filter { s.elements[$0].label == value }
        case "partial link text":
            return s.elements.indices.filter { s.elements[$0].label.contains(value) }
        case "predicate string":
            // Only the common forms: label == 'X', name == "X", label CONTAINS 'X'.
            let quoted = value.split(whereSeparator: { $0 == "'" || $0 == "\"" })
            guard quoted.count >= 2 else { throw WDAError(message: "This predicate isn't supported: \(value)") }
            let text = String(quoted[1])
            return s.elements.indices.filter { value.uppercased().contains("CONTAINS") ? s.elements[$0].label.contains(text) : s.elements[$0].label == text }
        default:
            throw WDAError(message: "airswipe finds elements by \"accessibility id\" or a simple \"predicate string\", not \"\(using)\"")
        }
    }

    private func element(_ method: String, _ parts: [String], _ a: JSON) async throws -> Any? {
        guard let s = seen, parts[1].hasPrefix("e"), let i = Int(parts[1].dropFirst()), s.elements.indices.contains(i) else {
            throw WDAError(status: 404, name: "stale element reference", message: "Find the element again: the screen was read again since")
        }
        let e = s.elements[i]
        switch (method, parts.count > 2 ? parts[2] : "") {
        case ("POST", "click"):
            try await Agent.phone { try Hand.tap(e.center) }
        case ("POST", "value"):
            let text = (a["value"] as? [String])?.joined() ?? a["text"] as? String ?? ""
            try await Agent.phone { try Hand.tap(e.center); usleep(300_000); try Hand.type(text) }
        case ("POST", "clear"):
            let count = max(e.value.count, 1)
            try await Agent.phone { try Hand.tap(e.center); usleep(300_000); try Hand.type(String(repeating: "\u{8}", count: count + 5)) }
        case ("GET", "rect"):
            return ["x": e.frame.minX, "y": e.frame.minY, "width": e.frame.width, "height": e.frame.height]
        case ("GET", "text"), ("GET", "name"):
            return e.label
        case ("GET", "attribute"):
            switch parts.count > 3 ? parts[3] : "" {
            case "value": return e.value
            case "label", "name": return e.label
            case "enabled", "visible": return true
            default: return NSNull()
            }
        case ("GET", "displayed"), ("GET", "enabled"):
            return true
        default:
            throw WDAError(status: 404, name: "unknown command", message: "airswipe doesn't do \(method) on elements: \(parts.dropFirst(2).joined(separator: "/"))")
        }
        return nil
    }

    /// W3C pointer actions to touch paths, one per finger, with their real timing.
    static func pointerPaths(_ a: JSON) throws -> [XCPointerEventPath] {
        var out: [XCPointerEventPath] = []
        for source in a["actions"] as? [JSON] ?? [] where source["type"] as? String == "pointer" {
            var t = 0.0, at = CGPoint.zero
            var path: XCPointerEventPath?
            for act in source["actions"] as? [JSON] ?? [] {
                let ms = (act["duration"] as? Double ?? 0) / 1000
                switch act["type"] as? String {
                case "pointerMove":
                    let to = CGPoint(x: act["x"] as? Double ?? at.x, y: act["y"] as? Double ?? at.y)
                    if let p = path {
                        // Moves in steps, so apps see a drag rather than a jump.
                        let steps = max(1, Int(ms * 60))
                        for k in 1...steps {
                            let f = Double(k) / Double(steps)
                            p.move(to: CGPoint(x: at.x + (to.x - at.x) * f, y: at.y + (to.y - at.y) * f), atOffset: t + ms * f)
                        }
                    }
                    at = to; t += ms
                case "pointerDown":
                    let p = XCPointerEventPath(forTouchAt: at, offset: t)
                    path = p
                case "pointerUp":
                    t = max(t, 0.01)
                    path?.liftUp(atOffset: t)
                    if let p = path { out.append(p) }
                    path = nil
                case "pause":
                    t += ms
                default: break
                }
            }
            if let p = path { p.liftUp(atOffset: t + 0.01); out.append(p) }
        }
        guard !out.isEmpty else { throw WDAError(message: "No pointer actions with a pointerDown") }
        return out
    }
}
