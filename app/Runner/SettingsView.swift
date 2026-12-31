import AuthenticationServices
import Speech
import SwiftUI

struct SettingsPage: View {
    @ObservedObject var agent = Agent.shared
    @AppStorage("listenOnOpen") private var listen = false
    @AppStorage(Voice.nameKey) private var name = false
    @AppStorage(Voice.echoKey) private var echo = true
    @AppStorage(Voice.closeKey) private var close = true
    @AppStorage("sounds") private var sounds = true
    @AppStorage("details") private var details = false
    @AppStorage("byName") private var byName = false
    @AppStorage("quick") private var quick = false
    /// Observed, so that the row changes with it. The same default as Voice.language.
    @AppStorage("language") private var language = "en-US"
    /// Where the list is, and the room above it: now, and with the large title.
    @State private var at = CGPoint.zero
    @State private var room: CGFloat = 0

    var body: some View {
        Form {
            Group {
            Section {
                if let p = agent.provider {
                    NavigationLink(value: Page.account) {
                        VStack(alignment: .leading, spacing: 2) { Text(p.name).font(.headline); Text(p.about).font(.subheadline).foregroundStyle(Look.soft) }
                    }
                    NavigationLink(value: Page.model) { LabeledContent("Model") { Text(p.picked?.name ?? "Default").foregroundStyle(Look.soft) } }
                }
            }
            Section {
                NavigationLink("What you can say", value: Page.commands)
                NavigationLink("Your phrases", value: Page.phrases)
                NavigationLink("Vocabulary", value: Page.words)
                NavigationLink(value: Page.language) { LabeledContent("Language") { Text(LanguagePage.name(language)).foregroundStyle(Look.soft) } }
            } header: { Head("Commands") }
            Section {
                Toggle("Listen when Airswipe opens", isOn: $listen)
                Toggle("Microphone sounds", isOn: $sounds)
                Toggle(isOn: $echo) { About("Echo cancellation", "Keeps what this phone plays out of the microphone, from the next time it starts.") }
                Toggle(isOn: $name) { About("Say “computer” while audio plays", "Then only what starts with it counts, as in “computer, pause”.") }
                Toggle(isOn: $close) { About("Close after 5 minutes unused", "Turns the microphone off too.") }
            } header: { Head("Listening") } footer: { Foot("Say “mic off” to turn the microphone off and close Airswipe.") }
            Section {
                // Opens airswipe://voice. Shared from Shortcuts as an iCloud link.
                Link(destination: URL(string: "https://www.icloud.com/shortcuts/7fc9b64d2b8043c1839059ade260a0a8")!) { Out("Add the shortcut") }
            } header: { Head("Action button and Siri") } footer: { Foot("Opens Airswipe and starts listening.") }
            Section {
                NavigationLink("Help", value: Page.help)
                ShareLink(item: Agent.log) { Out("Share activity log") }
            } header: { Head("Support") } footer: { Foot("The log holds what you said and how tasks ended.") }
            Section {
                Toggle(isOn: $details) { About("Show task details", "The time, turns and tool calls of each task, in the conversation.") }
                Toggle(isOn: $byName) { About("Tap by name", "Being tried out. Tasks may need fewer turns.") }.onChange(of: byName) { if agent.usesClaude { Claude.shared.configure() } }
                if byName, Key.load(.openai) != nil { Toggle(isOn: $quick) { About("Quick commands", "A faster OpenAI model does short ones such as “press plus”, billed to your key.") } }
            } header: { Head("Advanced") } footer: { Foot("Unofficial build of Airswipe 0.4.1.") }
            }.listRowBackground(Look.surface).listRowSeparatorTint(Look.line)
        }
        .toggleStyle(Switch()).rows()
        // Next to the title, and scrolls and fades away with it. In the page and not in the bar: see page.
        .onScrollGeometryChange(for: CGPoint.self) { CGPoint(x: $0.contentInsets.top, y: $0.contentOffset.y) } action: { at = $1; room = max(room, $1.x) }
        .overlay(alignment: .topTrailing) { Orb().frame(width: 44, height: 44).padding(.trailing, 24).offset(y: -48 - at.y - at.x).opacity(1.0 - Double(at.y + room) / 44).allowsHitTesting(false).accessibilityHidden(true) }
        .page("Settings")
    }
}

/// A row that leaves the app.
private struct Out: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { HStack { Text(text); Spacer(); Image(systemName: "arrow.up.right").foregroundStyle(Look.soft) }.foregroundStyle(Look.ink).contentShape(.rect) }
}

private struct Pick: View {
    let name: String
    var about = ""
    var strong = false
    let on: Bool
    let act: () -> Void
    var body: some View {
        Button(action: act) {
            HStack {
                VStack(alignment: .leading, spacing: 2) { Text(name).fontWeight(strong ? .semibold : .regular); if !about.isEmpty { Text(about).font(.subheadline).foregroundStyle(Look.soft) } }
                Spacer()
                if on { Image(systemName: "checkmark").fontWeight(.semibold) }
            }
            .foregroundStyle(Look.ink).contentShape(.rect)
        }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct ModelPage: View {
    @ObservedObject var agent = Agent.shared
    @State private var all: [Provider.Choice] = []
    @State private var picked: Provider.Choice?
    @State private var effort = Provider.effort
    @State private var loading = true
    @State private var problem = ""
    private var provider: Provider { agent.provider ?? .chatgpt }

    var body: some View {
        Form {
            Group {
            Section {
                Pick(name: "Default", about: "Picked for controlling a phone. Now \(provider.standard.name).", strong: true, on: picked == nil) { pick(nil) }
                // The owner's choice stays visible when the list can't be loaded, or no longer has it.
                if let p = picked, !all.contains(where: { $0.id == p.id }) { Pick(name: p.name, strong: true, on: true) {} }
                ForEach(all) { m in Pick(name: m.name, strong: true, on: picked?.id == m.id) { pick(m) } }
                if loading { HStack(spacing: 10) { ProgressView(); Text("Loading models…").foregroundStyle(Look.soft) } }
                if !problem.isEmpty { Button("Try again") { Task { await load() } } }
            } footer: {
                Foot(problem.isEmpty ? "These are the models for your \(provider.name == "Claude" || provider.name == "ChatGPT" ? provider.name + " account" : provider.name). Each account remembers its own choice." : problem)
            }
            Section {
                Segments(label: "Thinking", all: [("low", "Less"), ("medium", "Medium"), ("high", "More")], picked: $effort)
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            } header: { Head("Thinking") } footer: { Foot("More thinking makes each step slower and uses more.") }
            }.listRowBackground(Look.surface).listRowSeparatorTint(Look.line)
        }
        .rows().page("Model")
        .task { picked = provider.picked; await load() }
        .onChange(of: effort) { Provider.effort = effort; changed() }
    }

    private func load() async {
        loading = true; problem = ""
        do { all = try await provider.models() } catch is CancellationError {} catch { problem = "Couldn't load the models. \(error.localizedDescription)" }
        loading = false
    }
    private func pick(_ m: Provider.Choice?) { provider.picked = m; picked = m; agent.objectWillChange.send(); changed() }
    private func changed() { if provider == .claude { Claude.shared.configure() } }
}

struct AccountPage: View {
    @Binding var path: [Page]
    @ObservedObject var agent = Agent.shared
    @ObservedObject var claude = Claude.shared
    @ObservedObject var state = SignInState.shared

    var body: some View {
        Form {
            Group {
            Section {
                ForEach(Provider.allCases) { p in
                    let works = p != .claude || SignIn.claudeWorks
                    Button { use(p) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) { Text(p.name).font(.headline); Text(works ? about(p) : "Needs iOS 27").font(.subheadline).foregroundStyle(Look.soft) }
                            Spacer()
                            if agent.provider == p { Image(systemName: "checkmark").fontWeight(.semibold) }
                            else if works { Text(p.ready ? "Use" : p == .openai || p == .anthropic ? "Add" : "Sign in").font(.callout.weight(.semibold)).foregroundStyle(Look.work) }
                        }
                        .foregroundStyle(Look.ink).contentShape(.rect)
                    }
                    .disabled(!works || state.busy).accessibilityAddTraits(agent.provider == p ? .isSelected : [])
                }
                if let email = agent.account?.email, !email.isEmpty, !Provider.chatgpt.ready { Button("Use another ChatGPT account") { state.chatGPT(another: true) }.disabled(state.busy) }
                if !state.problem.isEmpty { Text(state.problem).foregroundStyle(Look.danger) }
            } header: { Head("Use for tasks") } footer: { Foot("Tasks only use the one you pick. Airswipe never switches by itself.") }
            if let p = agent.provider {
                Section {
                    Link(destination: p.usage) { Out("Manage usage") }
                    if p == .openai || p == .anthropic { NavigationLink("Replace the key", value: Page.key(p)) }
                    Button(p == .openai || p == .anthropic ? "Remove the key" : "Sign out", role: .destructive) { leave(p) }.foregroundStyle(Look.danger).disabled(state.busy)
                } header: { Head(p.name) } footer: {
                    if p == .claude { Foot("Runs Claude Code, by Anthropic, on this phone. The microphone stays on while it works, so that iOS doesn’t slow it down.") }
                }
            }
            }.listRowBackground(Look.surface).listRowSeparatorTint(Look.line)
        }
        .rows().page("Account")
        .onAppear { state.problem = "" }
    }

    private func about(_ p: Provider) -> String {
        if p == .chatgpt, p.ready, let email = agent.account?.email, !email.isEmpty { return email }
        return p.ready ? p == .claude ? "Signed in" : p == .chatgpt ? p.about : "Saved on this phone" : p.about
    }
    private func use(_ p: Provider) {
        if p.ready { return agent.choose(p) }
        switch p {
        case .chatgpt: state.chatGPT()
        case .claude: path.append(.claude)
        case .openai, .anthropic: path.append(.key(p))
        }
    }
    private func leave(_ p: Provider) {
        switch p {
        case .claude: claude.signOut()
        case .openai, .anthropic: Key.delete(p); agent.choose(nil)
        case .chatgpt:
            state.busy = true
            agent.stop()
            Task {
                if !(await Login.shared.signOut()) { state.problem = "Signed out on this phone, but ChatGPT couldn't be told. You can disconnect Airswipe in ChatGPT's settings." }
                agent.account = Login.saved
                state.busy = false
                agent.choose(nil)
            }
        }
    }
}

struct LanguagePage: View {
    @State private var all: [String] = []
    @State private var picked = Voice.language

    static func name(_ id: String) -> String { Locale.current.localizedString(forIdentifier: id) ?? id }

    var body: some View {
        Form {
            Group {
            Section {
                ForEach(all, id: \.self) { id in Pick(name: Self.name(id), on: id == picked) { picked = id; Voice.language = id } }
            } footer: { Foot("For speech, the main screen and answers. Speech changes the next time you start talking. To end a task, say “\(Words.of(picked).stop)”.") }
            }.listRowBackground(Look.surface).listRowSeparatorTint(Look.line)
        }
        .rows().page("Language")
        .task { all = Set(await DictationTranscriber.supportedLocales.map { $0.identifier(.bcp47) }).union([picked]).sorted { Self.name($0) < Self.name($1) } }
    }
}

extension View {
    func rows() -> some View { scrollContentBackground(.hidden).environment(\.defaultMinListRowHeight, 58).listSectionSpacing(22) }
}

/// Safari's sign-in sheet. The app stays in front, so it can take the answer.
@MainActor final class Browser: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var waiting: CheckedContinuation<Void, Error>?

    /// Returns when the sheet has closed. Throws CancellationError if the owner closed it.
    static func show(_ url: URL) async throws {
        let b = Browser()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                b.waiting = c
                let s = ASWebAuthenticationSession(url: url, callback: .customScheme(Login.done)) { _, error in
                    let closed = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                    Task { @MainActor in b.end(closed ? CancellationError() : error) }
                }
                s.presentationContextProvider = b
                b.session = s
                if !s.start() { b.end(PhoneError.failed("couldn't open the sign-in page")) }
            }
        } onCancel: { Task { @MainActor in b.session?.cancel(); b.end(CancellationError()) } }
    }

    /// Only the first end counts: the sheet doesn't always say that it was cancelled.
    private func end(_ error: Error?) {
        if let error { waiting?.resume(throwing: error) } else { waiting?.resume() }
        waiting = nil
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let all = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return all.first(where: \.isKeyWindow) ?? all.first ?? ASPresentationAnchor()
    }
}
