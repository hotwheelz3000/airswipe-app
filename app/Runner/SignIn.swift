import SwiftUI
import WebKit

/// Signing in with ChatGPT, from the first page or from Settings.
@MainActor final class SignInState: ObservableObject {
    static let shared = SignInState()
    @Published var busy = false
    @Published var problem = ""
    /// A new registration: tell the owner what is used.
    @Published var welcome = false

    func chatGPT(another: Bool = false) {
        problem = ""
        if another { Login.forget(); Agent.shared.account = nil } else if Provider.chatgpt.ready { return Agent.shared.choose(.chatgpt) }
        busy = true
        Task {
            do {
                let new = try await Login.shared.signIn { try await Browser.show($0) }
                Agent.shared.choose(.chatgpt)
                welcome = new
            } catch is CancellationError {} catch { problem = error.localizedDescription }
            Agent.shared.account = Login.saved
            busy = false
        }
    }
}

struct SignIn: View {
    @Binding var path: [Page]
    @ObservedObject var state = SignInState.shared
    @ObservedObject var agent = Agent.shared

    static var claudeWorks: Bool { if #available(iOS 27, *) { true } else { false } }

    var body: some View {
        GeometryReader { g in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Trail().frame(maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
                    VStack(alignment: .leading, spacing: 28) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Airswipe").font(.system(size: 46, weight: .semibold)).tracking(-2).accessibilityAddTraits(.isHeader)
                            Text("Say what you want done on this phone.").foregroundStyle(Look.soft)
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            option("Continue with ChatGPT", state.busy ? "Signing in…" : Provider.chatgpt.about) { state.chatGPT() }
                            option("Continue with Claude Code", Self.claudeWorks ? Provider.claude.about : "Needs iOS 27") {
                                if Provider.claude.ready { agent.choose(.claude) } else { path = [.claude] }
                            }
                            .disabled(!Self.claudeWorks)
                            option("Use an API key", "OpenAI or Anthropic, billed by use", filled: false) { path = [.key(.openai)] }
                            if let email = agent.account?.email, !email.isEmpty, !Provider.chatgpt.ready {
                                Button("Use another ChatGPT account than \(email)") { state.chatGPT(another: true) }.font(.footnote).foregroundStyle(Look.soft).frame(minHeight: 44)
                            }
                            if !state.problem.isEmpty { Text(state.problem).font(.footnote).foregroundStyle(Look.danger) }
                        }
                        .disabled(state.busy)
                    }
                    .padding(.horizontal, 24).padding(.bottom, 16)
                }
                .frame(minHeight: g.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .foregroundStyle(Look.ink).background(Look.ground.ignoresSafeArea())
    }

    private func option(_ name: String, _ about: String, filled: Bool = true, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { Option(name: name, about: about, filled: filled) }.buttonStyle(Bare())
    }

    /// The plain style would dim a disabled option until it can't be read.
    private struct Bare: ButtonStyle {
        func makeBody(configuration c: Configuration) -> some View { c.label.opacity(c.isPressed ? 0.75 : 1) }
    }

    private struct Option: View {
        let name: String, about: String, filled: Bool
        @Environment(\.isEnabled) private var enabled
        private var dark: Bool { filled && enabled }
        var body: some View {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.headline)
                    Text(about).font(.subheadline).foregroundStyle(dark ? Look.softOnInk : Look.soft)
                }
                Spacer()
                if enabled { Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)) }
            }
            .foregroundStyle(dark ? Look.onInk : enabled ? Look.ink : Look.soft).padding(.leading, 24).padding(.trailing, 20).padding(.vertical, 10).frame(minHeight: 68)
            .background { if dark { Capsule().fill(Look.ink) } else if enabled { Capsule().strokeBorder(Look.ink, lineWidth: 1.5) } else { Capsule().fill(Look.track) } }
            .contentShape(.capsule)
        }
    }
}

/// Adds a key, of OpenAI or Anthropic.
struct KeyPage: View {
    @State var provider: Provider
    @State private var text = ""
    @State private var problem = ""
    @State private var busy = false
    private var key: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Segments(label: "Provider", all: [(.openai, "OpenAI"), (.anthropic, "Anthropic")], picked: $provider)
                VStack(alignment: .leading, spacing: 10) {
                    Text("\(provider.company) API key").font(.subheadline.weight(.semibold))
                    SecureField(provider == .openai ? "sk-…" : "sk-ant-…", text: $text)
                        .textContentType(.password).autocorrectionDisabled().textInputAutocapitalization(.never)
                        .submitLabel(.done).onSubmit { if !key.isEmpty { save() } }.modifier(Outline())
                        .accessibilityLabel("\(provider.company) API key")
                    Text("Kept in the Keychain on this phone. \(provider.company) bills you for what you use.").font(.subheadline).foregroundStyle(Look.soft)
                    if !problem.isEmpty { Text(problem).font(.subheadline).foregroundStyle(Look.danger) }
                }
                VStack(spacing: 12) {
                    Button(busy ? "Checking…" : "Continue", action: save).buttonStyle(Filled()).disabled(key.isEmpty || busy)
                    if Agent.shared.provider != provider, provider.ready { Button("Use the saved key") { Agent.shared.choose(provider) }.buttonStyle(Outlined()) }
                }
            }
            .padding(24)
        }
        .background { Horizon() }
        .page("Use an API key")
        .onChange(of: provider) { text = ""; problem = "" }
    }

    private func save() {
        let (key, p) = (key, provider)
        busy = true; problem = ""
        Task {
            defer { busy = false }
            // Only a clear no counts. Some keys may not list models, and the phone may be offline.
            do { _ = try await p.models(key: key) } catch let e as Provider.Refused where e.code == 401 {
                problem = "\(p.company) didn't accept this key."
                return
            } catch {}
            guard Key.save(key, p) else { problem = "Couldn't save the key."; return }
            text = ""
            if Agent.shared.provider == p { Agent.shared.objectWillChange.send() }
            Agent.shared.choose(p)
        }
    }
}

/// Gets Claude Code ready, then shows its own sign-in.
struct ClaudeSetup: View {
    @ObservedObject var claude = Claude.shared
    @Environment(\.dismiss) private var dismiss

    private var waits: Bool { claude.state == .signedOut }
    private var stuck: Bool { !claude.problem.isEmpty && claude.state != .signedOut || claude.state == .unsupported }

    var body: some View {
        Group {
            if claude.signingIn { ClaudeSignIn().ignoresSafeArea(.container, edges: .bottom) } else {
                VStack(spacing: 0) {
                    VStack(spacing: 10) {
                        Text(waits ? "Claude is ready" : stuck ? "Claude couldn’t start" : "Getting Claude ready").font(.title.weight(.semibold)).tracking(-0.4)
                        Text(waits ? "Next, sign in on Anthropic’s page." : claude.state == .unsupported ? "Needs iOS 27." : stuck ? claude.problem
                            : "Installing Claude Code from Anthropic. This only happens once.").foregroundStyle(Look.soft)
                    }
                    .multilineTextAlignment(.center).padding(.horizontal, 24).padding(.top, 20).accessibilityElement(children: .combine)
                    Rings(mode: waits || stuck ? .idle : .working).frame(maxWidth: .infinity, maxHeight: .infinity)
                    Group {
                        if waits {
                            VStack(spacing: 4) {
                                Button("Sign in to Claude") { claude.signIn() }.buttonStyle(Filled())
                                // The other ways that claude auth login has. Anthropic doesn't allow leaving any out.
                                Menu("Other ways to sign in") {
                                    Button("Anthropic Console, billed by use") { claude.signIn("--console") }
                                    Button("Single sign-on (SSO)") { claude.signIn("--sso") }
                                }
                                .font(.subheadline.weight(.semibold)).foregroundStyle(Look.soft).frame(minHeight: 44)
                            }
                        }
                        else if stuck, claude.state != .unsupported { Button("Try again") { claude.prepare() }.buttonStyle(Filled()) }
                        else { Button("Cancel") { dismiss() }.buttonStyle(Outlined()) }
                    }
                    .padding(.horizontal, 24).padding(.bottom, 18)
                }
            }
        }
        .page("", large: false)
        .onAppear { claude.prepare() }
        .onChange(of: claude.state, initial: true) {
            if claude.state == .missing, claude.problem.isEmpty { claude.install() }
            // It was signed in already.
            if claude.state == .ready { Agent.shared.choose(.claude); if Agent.shared.provider == .claude { dismiss() } }
        }
        .onDisappear { claude.signingIn = false }
    }
}

/// Claude Code's own sign-in, from the page. What is typed there stays there.
struct ClaudeSignIn: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        if let web = Claude.shared.web { web.frame = v.bounds; web.autoresizingMask = [.flexibleWidth, .flexibleHeight]; v.addSubview(web) }
        return v
    }
    func updateUIView(_ v: UIView, context: Context) {}
    static func dismantleUIView(_ v: UIView, coordinator: ()) { Claude.shared.park() }
}

struct AskMicrophone: View {
    var body: some View {
        MicrophonePage(on: true, title: "Airswipe works by listening") {
            Text("Your speech is turned into text on this phone. The microphone stays on until you stop it, also while you use other apps.")
            Text("iOS asks for permission next.")
        } buttons: {
            Button("Continue") { Task { await Voice.shared.microphoneAllowed() } }.buttonStyle(Filled())
        }
    }
}

struct NoMicrophone: View {
    @Binding var typing: Bool
    @ObservedObject var agent = Agent.shared
    var body: some View {
        MicrophonePage(on: false, title: "Airswipe can’t hear you") {
            Text("It isn’t allowed to use the microphone. Turn on Microphone for Airswipe in Settings, then come back.")
        } buttons: {
            // Tasks can still be typed, and must be stoppable and answerable here too.
            if agent.running { Button("Stop the task") { agent.stop() }.buttonStyle(Filled()) } else {
                Button("Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }.buttonStyle(Filled())
                Button("Type instead") { typing = true }.buttonStyle(Outlined())
            }
        }
    }
}

private struct MicrophonePage<Words: View, Buttons: View>: View {
    let on: Bool, title: String
    @ViewBuilder let words: Words
    @ViewBuilder let buttons: Buttons

    var body: some View {
        GeometryReader { g in
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    // The rings may be cut off, but not the circle.
                    MicrophoneDisk(on: on)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 160, maxHeight: .infinity).padding(.horizontal, -24)
                    VStack(alignment: .leading, spacing: 14) {
                        Text(title).font(.largeTitle.weight(.semibold)).tracking(-0.8).accessibilityAddTraits(.isHeader)
                        words.foregroundStyle(Look.soft)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    VStack(spacing: 12) { buttons }
                }
                .padding(.horizontal, 24).padding(.bottom, 18).frame(minHeight: g.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .foregroundStyle(Look.ink).background(Look.ground.ignoresSafeArea())
    }
}

extension View {
    /// A page with a way back.
    /// iOS draws the title, so that it moves with its page. A view in the bar would stay until the next page is in.
    func page(_ title: String, large: Bool = true) -> some View {
        foregroundStyle(Look.ink).frame(maxWidth: .infinity, maxHeight: .infinity).background(Look.ground.ignoresSafeArea())
            .navigationTitle(title).navigationBarTitleDisplayMode(large ? .large : .inline)
    }
}
