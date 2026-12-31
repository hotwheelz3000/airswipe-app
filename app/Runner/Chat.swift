import AVFoundation
import SwiftUI

enum Page: Hashable { case settings, model, account, language, words, phrases, commands, help, key(Provider), claude }

/// The whole app: sign in, allow the microphone, talk.
struct Root: View {
    @ObservedObject var agent = Agent.shared
    @ObservedObject var voice = Voice.shared
    @ObservedObject var signIn = SignInState.shared
    @ObservedObject var phrases = Phrases.shared
    @State private var path: [Page]
    @State private var typing: Bool
    private let show: String?

    /// show: a page to start with, for tests from a computer.
    init(show: String? = nil) {
        self.show = show
        let pages: [String: [Page]] = ["settings": [.settings], "model": [.settings, .model], "account": [.settings, .account], "language": [.settings, .language], "words": [.settings, .words], "key": [.key(.openai)], "claude": [.claude]]
        _path = State(initialValue: show.flatMap { pages[$0] } ?? [])
        _typing = State(initialValue: show == "conversation")
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if show == "signin" || show == nil && agent.provider == nil { SignIn(path: $path).toolbarVisibility(.hidden, for: .navigationBar) }
                else if show == "mic" || show == nil && voice.permission == .undetermined { AskMicrophone().toolbarVisibility(.hidden, for: .navigationBar) }
                else if show == "micoff" || show == nil && voice.permission == .denied { NoMicrophone(typing: $typing).toolbarVisibility(.hidden, for: .navigationBar) }
                else { Talk(path: $path, typing: $typing) }
            }
            .navigationDestination(for: Page.self) { p in
                switch p {
                case .settings: SettingsPage()
                case .model: ModelPage()
                case .account: AccountPage(path: $path)
                case .language: LanguagePage()
                case .words: VocabularyPage()
                case .phrases: PhrasesPage()
                case .commands: CommandsPage()
                case .help: HelpPage()
                case .key(let p): KeyPage(provider: p)
                case .claude: ClaudeSetup()
                }
            }
        }
        .tint(Look.ink)
        .sheet(isPresented: $typing) { Conversation() }
        // One sheet at a time.
        .sheet(isPresented: Binding(get: { phrases.draft != nil && !typing }, set: { if !$0 { phrases.draft = nil } })) { PhraseEditor() }
        .onChange(of: phrases.draft != nil) { if phrases.draft != nil { typing = false } }
        // Signed in, or changed to another account.
        .onChange(of: agent.provider) { path = [] }
        // A question must be seen.
        .onChange(of: agent.question?.id) { if agent.question != nil { path = []; typing = false } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in voice.refresh() }
        .alert("You're using your ChatGPT plan", isPresented: $signIn.welcome) { Button("Got it") {} } message: {
            Text("Tasks in Airswipe use your ChatGPT plan. You can manage this in ChatGPT's settings.")
        }
    }
}

struct Talk: View {
    @ObservedObject var agent = Agent.shared
    @ObservedObject var voice = Voice.shared
    @ObservedObject var claude = Claude.shared
    @Binding var path: [Page]
    @Binding var typing: Bool
    @State private var reply = ""
    /// Observed, so that the text changes with it. The same default as Voice.language.
    @AppStorage("language") private var language = "en-US"
    private var words: Words { Words.of(language) }

    private var mode: Rings.Mode { agent.question != nil ? .asking : agent.running ? .working : voice.on ? .listening : .idle }
    private var task: String { agent.lines.last { $0.kind == .user }?.text ?? "" }

    /// The last task failed because Claude is signed out.
    private var signedOut: Bool { !agent.running && agent.usesClaude && claude.state == .signedOut && agent.outcome?.kind == .problem }

    private var big: String {
        switch mode {
        case .asking: agent.question?.text ?? ""
        case .working: agent.lines.last.flatMap { $0.kind == .step ? $0.text : nil } ?? words.working
        case .listening: voice.hearing.isEmpty ? agent.outcome?.text ?? words.listening : voice.hearing
        case .idle: agent.outcome?.text ?? words.ask
        }
    }
    private var small: String {
        switch mode {
        case .working: voice.hearing.isEmpty ? task : voice.hearing
        case .listening: voice.hearing.isEmpty && agent.outcome != nil ? words.still : ""
        default: ""
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                Text(big).font(.title.weight(.semibold)).tracking(-0.4).foregroundStyle(Look.ink).minimumScaleFactor(0.5)
                if !small.isEmpty { Text(small).foregroundStyle(Look.soft).lineLimit(2) }
                if agent.limited { Link("Manage usage", destination: Provider.chatgpt.usage).font(.headline).foregroundStyle(Look.work).frame(minHeight: 44) }
                if signedOut { Button("Sign in to Claude") { voice.stop(); path = [.claude] }.font(.headline).foregroundStyle(Look.work).frame(minHeight: 44) }
            }
            .multilineTextAlignment(.center).padding(.horizontal, 24).padding(.top, 20)
            .frame(maxWidth: .infinity, minHeight: 130, maxHeight: 200, alignment: .top)
            .accessibilityElement(children: .combine).accessibilityAddTraits(.updatesFrequently)
            ZStack {
                Rings(mode: mode)
                if mode == .idle {
                    Button { Task { await voice.start() } } label: {
                        Image(systemName: "mic").font(.system(size: 46)).foregroundStyle(Look.onDisk).frame(width: Rings.disc, height: Rings.disc).contentShape(.circle)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Talk")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            controls.frame(minHeight: 60, alignment: .center).padding(.horizontal, 24).padding(.bottom, 18)
        }
        .background(Look.ground.ignoresSafeArea())
        // In the real bar: when it is hidden or empty here, the title of the next page also slides down while it comes in.
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { icon("text.alignleft", "Conversation") { typing = true } }.sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .topBarTrailing) { icon("slider.horizontal.3", "Settings") { path = [.settings] } }.sharedBackgroundVisibility(.hidden)
        }
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.impact, trigger: voice.on)
    }

    private func icon(_ image: String, _ label: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { Image(systemName: image).font(.title3).foregroundStyle(Look.ink).frame(width: 44, height: 44).contentShape(.rect) }.buttonStyle(.plain).accessibilityLabel(label)
    }

    @ViewBuilder private var controls: some View {
        switch mode {
        case .idle: Text(words.tap).foregroundStyle(Look.soft).accessibilityHidden(true)
        case .listening, .working:
            Button { voice.stop(); agent.reset() } label: { Label(words.stop, systemImage: "stop.fill") }.buttonStyle(Filled()).frame(width: 150)
        case .asking:
            if let q = agent.question {
                if q.yesNo {
                    HStack(spacing: 12) {
                        Button("Don’t allow") { answer(q, "no") }.buttonStyle(Outlined())
                        Button("Allow") { answer(q, "yes") }.buttonStyle(Filled())
                    }
                } else {
                    VStack(spacing: 12) {
                        TextField("Answer", text: $reply, axis: .vertical).lineLimit(1...3).modifier(Outline())
                        HStack(spacing: 12) {
                            Button("No answer") { answer(q, nil) }.buttonStyle(Outlined())
                            Button("Answer") { answer(q, reply) }.buttonStyle(Filled()).disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
            }
        }
    }

    private func answer(_ q: Question, _ a: String?) { agent.question = nil; reply = ""; q.answer(a) }
}
