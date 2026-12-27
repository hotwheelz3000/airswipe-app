import CryptoKit
import Foundation
import Network
import Security

/// How to reach the model.
enum Access {
    /// An OpenAI key.
    case key(String)
    case anthropic(String)
    /// The owner's ChatGPT plan, through Sign in with ChatGPT.
    case plan
    /// Claude Code on this phone, with its own sign-in.
    case claude

    static var current: Access? {
        switch Provider.current {
        case .claude: .claude
        case .chatgpt: .plan
        case .openai: Key.load(.openai).map { .key($0) }
        case .anthropic: Key.load(.anthropic).map { .anthropic($0) }
        case nil: nil
        }
    }
}

/// The plan's limit, or the one the owner set for this app in ChatGPT.
struct UsageLimit: LocalizedError { var errorDescription: String? { "Your ChatGPT plan's usage limit is reached." } }

/// Sign in with ChatGPT for open-source and locally run apps:
/// https://developers.openai.com/siwc/token-sharing-open-source
actor Login {
    static let shared = Login()
    /// Closes the browser sheet when the sign-in is done. Carries nothing.
    static let done = "airswipe"

    /// One registration of this app with a ChatGPT account. Kept without its tokens after signing out.
    struct Account: Codable {
        var client: String
        var subject: String
        var email: String
        var id = "", access = "", refresh = ""
        var expires = Date.distantPast
        /// The owner signed in, but didn't allow the use of the plan.
        var declined = false
        var signedIn: Bool { !refresh.isEmpty }
        mutating func clear() { id = ""; access = ""; refresh = ""; expires = .distantPast }
    }

    static var saved: Account? { Vault.load("chatgpt").flatMap { try? JSONDecoder().decode(Account.self, from: $0) } }
    private static func save(_ a: Account) throws {
        guard Vault.save("chatgpt", try JSONEncoder().encode(a)) else { throw PhoneError.failed("couldn't save the ChatGPT sign-in") }
    }
    /// Forgets the registration, so that another account can sign in.
    static func forget() { Vault.delete("chatgpt") }

    /// OpenAI's name for this phone. Stays the same through every sign-in.
    private static func host() throws -> String {
        if let d = Vault.load("chatgpt-host") { return String(decoding: d, as: UTF8.self) }
        let new = "urn:uuid:\(UUID().uuidString.lowercased())"
        guard Vault.save("chatgpt-host", Data(new.utf8)) else { throw PhoneError.failed("couldn't save this phone's ID") }
        return new
    }

    private let issuer: String, keys: String
    init(issuer: String = "https://auth.openai.com") { self.issuer = issuer; keys = "\(issuer)/.well-known/jwks.json" }

    // MARK: Signing in

    /// Shows OpenAI's page with browse, which returns when the owner closes it. True if this is a new registration.
    func signIn(browse: @escaping @Sendable (URL) async throws -> Void) async throws -> Bool {
        let old = Self.saved
        let state = Self.random(), nonce = Self.random(), verifier = Self.random()
        let callback = try await Callback(state: state)
        defer { callback.close() }

        var ask = [
            "client_id": old?.client ?? "dynamic_agent_client", "ext_agent_host_id": try Self.host(), "response_type": "code", "redirect_uri": callback.uri,
            "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct", "resource": "https://api.openai.com/v1",
            "state": state, "nonce": nonce, "code_challenge_method": "S256", "code_challenge": Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8))))]
        if let old {
            if old.signedIn { ask["id_token_hint"] = old.id }
            if !old.email.isEmpty { ask["login_hint"] = old.email }
            if old.declined { ask["prompt"] = "consent" }
        } else { ask["agent_name_hint"] = "Airswipe" }
        let page = URL(string: "\(issuer)/api/accounts/authorize?\(Self.form(ask))")!

        // Whichever comes first: the answer, or the owner closing the page.
        let answer = try await withThrowingTaskGroup(of: [String: String].self) { g in
            g.addTask { try await callback.answer() }
            g.addTask {
                try await browse(page)
                // The page also closes by itself, just after the answer.
                try await Task.sleep(for: .seconds(1))
                throw CancellationError()
            }
            defer { g.cancelAll() }
            return try await g.next()!
        }
        if let from = answer["iss"], from != issuer { throw PhoneError.failed("ChatGPT sign-in failed: the answer has another issuer") }
        if let e = answer["error"] { throw PhoneError.failed(e == "access_denied" ? "ChatGPT sign-in was declined." : "ChatGPT sign-in failed: \(e)") }
        guard let code = answer["code"] else { throw PhoneError.failed("ChatGPT sign-in failed: no code") }
        guard let client = old?.client ?? answer["client_id"], client != "dynamic_agent_client" else { throw PhoneError.failed("ChatGPT sign-in failed: no client ID") }
        if let c = answer["client_id"], c != client { throw PhoneError.failed("ChatGPT sign-in failed: it was for another registration") }

        let t = try await post("token", ["grant_type": "authorization_code", "client_id": client, "code": code, "code_verifier": verifier,
                                         "redirect_uri": callback.uri, "resource": "https://api.openai.com/v1"])
        let id = t["id_token"] as? String ?? ""
        let who = try await check(id, client: client, nonce: nonce)
        if let old, old.subject != who.subject { throw PhoneError.failed("That is another ChatGPT account. Choose \"Use another account\" first.") }

        var a = Account(client: client, subject: who.subject, email: who.email)
        guard (t["scope"] as? String ?? "").split(separator: " ").contains("chatgpt.tokens.use.direct") else {
            a.declined = true
            try Self.save(a)
            throw PhoneError.failed("You signed in, but didn't allow Airswipe to use your ChatGPT plan.")
        }
        a.id = id
        try Self.take(t, into: &a)
        try Self.save(a)
        return old == nil
    }

    /// Ends the session at OpenAI too. False if that couldn't be confirmed; the phone forgets the tokens either way.
    func signOut() async -> Bool {
        // A refresh would replace the token that is about to be revoked.
        _ = try? await refreshing?.value
        guard var a = Self.saved, a.signedIn else { return true }
        var revoked = false
        for wait in [0, 1, 3] where !revoked {
            try? await Task.sleep(for: .seconds(wait))
            revoked = (try? await post("revoke", ["token": a.refresh, "token_type_hint": "refresh_token", "client_id": a.client])) != nil
        }
        a.clear()
        do { try Self.save(a) } catch { Self.forget() }
        return revoked
    }

    // MARK: Tokens

    private var refreshing: Task<String, Error>?

    /// A token for the API. refused is one that the API didn't accept.
    func token(refused: String? = nil) async throws -> String {
        if let t = refreshing { return try await t.value }
        guard let a = Self.saved, a.signedIn else { throw Ended() }
        if a.access != refused, a.expires.timeIntervalSinceNow > 120 { return a.access }
        // Each refresh token works once. So there is only one refresh at a time, and stopping a task doesn't stop it.
        let t = Task { try await refresh(a) }
        refreshing = t
        defer { refreshing = nil }
        return try await t.value
    }

    /// The owner has to sign in again.
    struct Ended: LocalizedError { var errorDescription: String? { "Sign in with ChatGPT again, in Settings." } }

    private func refresh(_ old: Account) async throws -> String {
        var a = old
        do {
            let t = try await post("token", ["grant_type": "refresh_token", "client_id": a.client, "refresh_token": a.refresh, "resource": "https://api.openai.com/v1"])
            if let s = t["scope"] as? String, !s.split(separator: " ").contains("chatgpt.tokens.use.direct") { throw Refused(code: "invalid_grant") }
            try Self.take(t, into: &a)
            if let id = t["id_token"] as? String { a.id = id }
            try Self.save(a)
            return a.access
        } catch let e as Refused where ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused"].contains(e.code) {
            a.clear()
            try? Self.save(a)
            throw Ended()
        }
    }

    private static func take(_ t: JSON, into a: inout Account) throws {
        guard let access = t["access_token"] as? String, let refresh = t["refresh_token"] as? String else { throw PhoneError.failed("ChatGPT sign-in failed: no tokens") }
        a.access = access; a.refresh = refresh
        a.expires = Date(timeIntervalSinceNow: (t["expires_in"] as? NSNumber)?.doubleValue ?? 3600)
    }

    struct Refused: LocalizedError {
        let code: String
        var errorDescription: String? { "ChatGPT sign-in failed: \(code)" }
    }

    private func post(_ path: String, _ fields: [String: String]) async throws -> JSON {
        var req = URLRequest(url: URL(string: "\(issuer)/api/accounts/oauth/\(path)")!, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(Self.form(fields).utf8)
        let (data, res) = try await URLSession.shared.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? JSON ?? [:], status = (res as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Refused(code: json["error"] as? String ?? (json["error"] as? JSON)?["code"] as? String ?? "HTTP \(status)") }
        return json
    }

    // MARK: The ID token

    /// Checks that OpenAI signed the token, for this app and this sign-in.
    private func check(_ token: String, client: String, nonce: String) async throws -> (subject: String, email: String) {
        func bad(_ why: String) -> PhoneError { .failed("ChatGPT sign-in failed: the ID token \(why)") }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let h = Self.data(parts[0]), let p = Self.data(parts[1]), let signature = Self.data(parts[2]),
              let head = (try? JSONSerialization.jsonObject(with: h)) as? JSON, let claims = (try? JSONSerialization.jsonObject(with: p)) as? JSON,
              head["alg"] as? String == "RS256", let kid = head["kid"] as? String else { throw bad("can't be read") }
        let (data, _) = try await URLSession.shared.data(from: URL(string: keys)!)
        let all = ((try? JSONSerialization.jsonObject(with: data)) as? JSON)?["keys"] as? [JSON] ?? []
        guard let k = all.first(where: { $0["kid"] as? String == kid && $0["kty"] as? String == "RSA" }),
              let n = (k["n"] as? String).flatMap(Self.data), let e = (k["e"] as? String).flatMap(Self.data),
              let key = SecKeyCreateWithData(Self.der(n, e) as CFData, [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, nil)
        else { throw bad("has an unknown key") }
        guard SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data("\(parts[0]).\(parts[1])".utf8) as CFData, signature as CFData, nil) else { throw bad("has a wrong signature") }
        let audience = claims["aud"] as? [String] ?? (claims["aud"] as? String).map { [$0] } ?? []
        guard claims["iss"] as? String == issuer else { throw bad("has another issuer") }
        guard audience.contains(client) else { throw bad("is for another app") }
        guard claims["nonce"] as? String == nonce else { throw bad("is from another sign-in") }
        // A minute for clocks that differ.
        guard let exp = (claims["exp"] as? NSNumber)?.doubleValue, exp > Date().timeIntervalSince1970 - 60 else { throw bad("has expired") }
        guard let subject = claims["sub"] as? String, !subject.isEmpty else { throw bad("has no account") }
        return (subject, claims["email"] as? String ?? "")
    }

    /// An RSA public key as SecKey wants it: a DER sequence of two integers.
    private static func der(_ n: Data, _ e: Data) -> Data {
        func field(_ tag: UInt8, _ d: Data) -> Data {
            var size = Data(), left = d.count
            while left > 0 { size.insert(UInt8(left & 255), at: 0); left >>= 8 }
            return Data([tag]) + (d.count < 128 ? Data([UInt8(d.count)]) : Data([0x80 | UInt8(size.count)]) + size) + d
        }
        // Without a zero in front, a first bit of 1 would make it negative.
        func int(_ d: Data) -> Data { field(2, (d.first ?? 0) & 0x80 != 0 ? Data([0]) + d : d) }
        return field(0x30, int(n) + int(e))
    }

    // MARK: Encoding

    private static func random() -> String { base64url(Data((0..<32).map { _ in UInt8.random(in: 0...255) })) }
    private static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    private static func data(_ s: String) -> Data? {
        let t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: t + String(repeating: "=", count: (4 - t.count % 4) % 4))
    }
    private static func form(_ fields: [String: String]) -> String {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: plain) ?? "")" }.joined(separator: "&")
    }
}

/// Waits on this phone's own address for the browser to bring the answer. OpenAI accepts no other kind of address.
private final class Callback: @unchecked Sendable {
    private let listener: NWListener, queue = DispatchQueue(label: "login"), state: String
    private var result: Result<[String: String], Error>?, waiting: CheckedContinuation<[String: String], Error>?
    var uri: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)/auth/callback" }

    init(state: String) async throws {
        self.state = state
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: p)
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return c.cancel() }
            c.start(queue: self.queue)
            self.read(c, Data())
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            var told = false
            listener.stateUpdateHandler = { s in
                guard !told else { return }
                switch s {
                case .ready: told = true; c.resume()
                case .failed(let e): told = true; c.resume(throwing: e)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func close() { queue.async { self.end(.failure(CancellationError())); self.listener.cancel() } }

    func answer() async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                queue.async { if let r = self.result { c.resume(with: r) } else { self.waiting = c } }
            }
        } onCancel: { queue.async { self.end(.failure(CancellationError())) } }
    }

    private func end(_ r: Result<[String: String], Error>) {
        guard result == nil else { return }
        result = r
        waiting?.resume(with: r)
        waiting = nil
    }

    private func read(_ c: NWConnection, _ got: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, end, error in
            guard let self else { return c.cancel() }
            let got = got + (data ?? Data())
            guard got.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if end || error != nil || got.count > 1 << 16 { c.cancel() } else { self.read(c, got) }
                return
            }
            let line = String(decoding: got.prefix { $0 != 13 }, as: UTF8.self).split(separator: " ")
            let url = line.count > 1 && line[0] == "GET" ? URLComponents(string: String(line[1])) : nil
            let fields = Dictionary((url?.queryItems ?? []).map { ($0.name, ($0.value ?? "").replacingOccurrences(of: "+", with: " ")) }) { a, _ in a }
            // Other apps can call this address too, but they don't know the state.
            let ours = url?.path == "/auth/callback" && fields["state"] == self.state
            let head = ours ? "302 Found\r\nLocation: \(Login.done)://signed-in" : "404 Not Found"
            c.send(content: Data("HTTP/1.1 \(head)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { _ in
                c.cancel()
                if ours { self.queue.async { self.end(.success(fields)) } }
            })
        }
    }
}
