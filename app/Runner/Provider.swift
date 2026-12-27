import Foundation

/// What pays for the model. The owner picks one, and tasks never move to another by themselves.
enum Provider: String, CaseIterable, Identifiable {
    case claude, chatgpt, openai, anthropic
    var id: String { rawValue }

    var name: String {
        switch self {
        case .claude: "Claude"
        case .chatgpt: "ChatGPT"
        case .openai: "OpenAI key"
        case .anthropic: "Anthropic key"
        }
    }
    var about: String {
        switch self {
        case .claude: "Uses your Claude account"
        case .chatgpt: "Uses your ChatGPT plan"
        case .openai, .anthropic: "Billed by use"
        }
    }
    /// Who sells the key.
    var company: String { self == .anthropic || self == .claude ? "Anthropic" : "OpenAI" }
    var usage: URL {
        let s = switch self {
        case .claude: UserDefaults.standard.bool(forKey: "claudeConsole") ? "https://platform.claude.com/usage" : "https://claude.ai/settings/usage"
        case .chatgpt: "https://chatgpt.com/settings/usage"
        case .openai: "https://platform.openai.com/usage"
        case .anthropic: "https://platform.claude.com/usage"
        }
        return URL(string: s)!
    }

    /// Whether it can be used without signing in or adding a key first.
    var ready: Bool {
        switch self {
        case .claude: Claude.signedIn
        case .chatgpt: Login.saved?.signedIn == true
        case .openai, .anthropic: Key.load(self) != nil
        }
    }

    private static let chosen = "provider"
    /// Nil until the owner signs in, and after signing out of the one in use.
    static var current: Provider? {
        // For tests: only for this run.
        if let s = ProcessInfo.processInfo.environment["AIRSWIPE_PROVIDER"] { return Provider(rawValue: s) }
        let d = UserDefaults.standard
        if let s = d.string(forKey: chosen) { return Provider(rawValue: s) }
        // From versions before 5, which kept two switches.
        if d.bool(forKey: "useClaude") { return .claude }
        let key = openai.ready
        if chatgpt.ready, !(key && d.bool(forKey: "useKey")) { return .chatgpt }
        return key ? .openai : nil
    }
    static func choose(_ p: Provider?) { UserDefaults.standard.set(p?.rawValue ?? "none", forKey: chosen) }

    // MARK: The model

    /// What works best for controlling a phone, as far as we know.
    var standard: Choice {
        switch self {
        case .claude, .anthropic: Choice(id: "claude-sonnet-5-6", name: "Claude Sonnet 5.6")
        case .chatgpt, .openai: Choice(id: "gpt-6.2-sol", name: "GPT-6.2 Sol")
        }
    }
    /// The owner's own choice. Nil means the standard one, also when an update changes it.
    var picked: Choice? {
        get { UserDefaults.standard.data(forKey: "model.\(rawValue)").flatMap { try? JSONDecoder().decode(Choice.self, from: $0) } }
        nonmutating set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "model.\(rawValue)") }
    }
    static var effort: String {
        get { UserDefaults.standard.string(forKey: "effort") ?? "low" }
        set { UserDefaults.standard.set(newValue, forKey: "effort") }
    }
    static var byName: Bool { UserDefaults.standard.bool(forKey: "byName") }
    static var quick: Bool { byName && UserDefaults.standard.bool(forKey: "quick") && Key.load(.openai) != nil }
    var setup: Setup { Setup(model: (picked ?? standard).id, effort: Self.effort, style: Self.byName ? Self.quick && company == "OpenAI" ? .quick : .listed : .mix) }

    struct Choice: Codable, Hashable, Identifiable { var id: String; var name: String }

    struct Refused: LocalizedError {
        let code: Int
        let why: String
        var errorDescription: String? { why }
    }

    /// The models that this account can use now, so that new ones don't need an update of the app.
    func models(key: String? = nil) async throws -> [Choice] {
        var req: URLRequest
        switch self {
        case .claude:
            // Claude Code has no list to ask for. These names move to newer versions by themselves.
            return ["Fable", "Opus", "Sonnet", "Haiku"].map { Choice(id: $0.lowercased(), name: $0) }
        case .chatgpt:
            req = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
            req.setValue("Bearer \(try await Login.shared.token())", forHTTPHeaderField: "Authorization")
        case .openai:
            req = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
            req.setValue("Bearer \(key ?? Key.load(self) ?? "")", forHTTPHeaderField: "Authorization")
        case .anthropic:
            req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=1000")!)
            req.setValue(key ?? Key.load(self) ?? "", forHTTPHeaderField: "x-api-key")
            req.setValue(Messages.version, forHTTPHeaderField: "anthropic-version")
        }
        req.timeoutInterval = 20
        let (data, res) = try await URLSession.shared.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? JSON ?? [:], code = (res as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw Refused(code: code, why: (json["error"] as? JSON)?["message"] as? String ?? "\(company) answered with HTTP \(code).") }
        return choices(json)
    }

    func choices(_ json: JSON) -> [Choice] {
        let all = (json["models"] ?? json["data"]) as? [JSON] ?? []
        switch self {
        case .claude: return []
        case .chatgpt:
            return all.filter { $0["visibility"] as? String == "list" }.compactMap { m in
                (m["slug"] as? String).map { Choice(id: $0, name: m["display_name"] as? String ?? $0) }
            }
        case .openai:
            // OpenAI doesn't say what a model can do, so go by its name: general GPT models from 5 on, without dated copies.
            return all.filter { m in
                guard let id = m["id"] as? String, m["shutdown_date"] as? String == nil else { return false }
                return id.range(of: #"^gpt-([5-9]|\d\d)"#, options: .regularExpression) != nil
                    && id.range(of: #"audio|realtime|image|transcribe|tts|search|codex|chat|instruct|-\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) == nil
            }
            .sorted { ($0["created"] as? Int ?? 0) > ($1["created"] as? Int ?? 0) }
            .map { Choice(id: $0["id"] as! String, name: $0["id"] as! String) }
        case .anthropic:
            func can(_ m: JSON, _ what: String) -> Bool { ((m["capabilities"] as? JSON)?[what] as? JSON)?["supported"] as? Bool == true }
            return all.filter { can($0, "image_input") && can($0, "effort") && $0["lifecycle"] as? String ?? "active" == "active" }.compactMap { m in
                (m["id"] as? String).map { Choice(id: $0, name: m["display_name"] as? String ?? $0) }
            }
        }
    }
}
