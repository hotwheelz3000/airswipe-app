import AVFoundation
import AudioToolbox
import Network
import Speech

/// Listens and turns speech into tasks, on the phone. While a task runs, what you say goes to the model as well.
@MainActor final class Voice: ObservableObject {
    static let shared = Voice()
    /// The microphone runs, and what is said becomes a task or goes to the running one. Only the owner ends it:
    /// with the button, by saying stop, or by closing the app.
    @Published var on = false
    /// What is being heard right now, before it is sent.
    @Published var hearing = ""
    /// Whether the person allows the microphone. After a no, iOS never asks again, so only Settings can change it.
    @Published private(set) var permission = AVAudioApplication.shared.recordPermission
    private var asking = false

    private var engine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var reading: Task<Void, Never>?
    private var done = "", partial = ""
    private var sentUpTo = CMTime.zero, lastEnd = CMTime.zero
    /// When it last heard words, or was turned on.
    private(set) var heardAt = Date.distantPast

    /// Said while a task runs, for the model to read before its next turn.
    nonisolated(unsafe) private static var inbox: [(text: String, at: Date)] = []
    private nonisolated static let lock = NSLock()
    nonisolated static func putBack(_ s: [String]) { let now = Date(); lock.lock(); inbox = s.map { ($0, now) } + inbox; lock.unlock() }
    /// Changed in hotwheelz3000/airswipe-app: what waited too long is dropped, as the owner may not want it any more.
    nonisolated static func take() -> [String] {
        lock.lock(); let all = inbox; inbox = []; lock.unlock()
        let fresh = all.filter { -$0.at.timeIntervalSinceNow <= 15 }
        if fresh.count < all.count { record("dropped \(all.count - fresh.count) that waited for more than 15 s") }
        return fresh.map(\.text)
    }

    nonisolated static func record(_ s: String) { Agent.record("voice: \(s)") }

    /// When the audio was last louder than quiet.
    nonisolated(unsafe) static var lastLoud = Date()
    nonisolated(unsafe) static var loudest = -100.0

    /// How loud it is now, from 0 to 1, to show.
    nonisolated(unsafe) static var loudness = 0.0

    /// Notes whether the audio holds sound, from its level.
    nonisolated static func level(_ b: AVAudioPCMBuffer) {
        guard let d = b.floatChannelData?[0], b.frameLength > 0 else { return }
        var sum: Float = 0
        for i in 0..<Int(b.frameLength) { sum += d[i] * d[i] }
        let db = 10 * log10(Double(sum) / Double(b.frameLength) + 1e-12)
        loudest = max(loudest, db)
        loudness = min(max((db + 52) / 37, 0), 1)
        if db > -45 { lastLoud = Date() }
        if sum > 0 { gotSound = true }
    }
    func toggle() { if on { stop() } else { Task { await start() } } }

    /// The Action button was pressed while it listens already: says so with a sound.
    /// If the microphone was lost, takes it back first.
    func confirm() {
        heardAt = Date(); called()
        if hears { return Self.play(1113) }
        Self.record("asked for while the microphone is lost")
        tellBack = true; fresh = true
        retry()
    }

    private static func play(_ sound: SystemSoundID) { if UserDefaults.standard.object(forKey: "sounds") as? Bool ?? true { AudioServicesPlaySystemSound(sound) } }

    /// The language of this session. A change in Settings counts from the next one.
    private var spoken = Voice.language

    /// What the owner speaks. English unless they chose another language.
    static var language: String {
        get { UserDefaults.standard.string(forKey: "language") ?? "en-US" }
        set { UserDefaults.standard.set(newValue, forKey: "language") }
    }

    /// The person may have changed it in Settings.
    func refresh() { permission = AVAudioApplication.shared.recordPermission }

    /// Asks for the microphone if it wasn't asked before.
    @discardableResult func microphoneAllowed() async -> Bool {
        if AVAudioApplication.shared.recordPermission == .undetermined {
            // iOS only shows its question over the app in front.
            guard Hand.selfInFront else { Self.record("can't ask for the microphone in the background"); return false }
            asking = true
            let ok = await AVAudioApplication.requestRecordPermission()
            asking = false
            Self.record("microphone allowed: \(ok)")
        }
        refresh()
        return permission == .granted
    }

    /// source: an audio file to play in as if spoken, for tests. Without it, the microphone.
    func start(file: URL? = nil) async {
        guard !on, !asking else { return }
        if file == nil { guard await microphoneAllowed() else { return } }
        on = true
        spoken = Self.language
        Agent.shared.outcome = nil
        // Each session counts its time from zero. An old value here would drop the first words.
        done = ""; partial = ""; hearing = ""; sentUpTo = .zero; lastEnd = .zero
        do {
            let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: spoken)) ?? Locale(identifier: "en-US")
            // The keyboard's dictation, made for short things said to the phone.
            let transcriber = DictationTranscriber(locale: locale, contentHints: [.shortForm], transcriptionOptions: [.punctuation], reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [])
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                Self.record("downloading the speech model")
                try await request.downloadAndInstall()
            }
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { throw PhoneError.failed("no audio format") }
            guard on else { return } // turned off meanwhile
            let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
            self.input = input
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            self.analyzer = analyzer
            let context = AnalysisContext(), words = Vocabulary.all(spoken) + Phrases.shared.all.map(\.name) + ["mic off", "Hey Siri"]
            context.contextualStrings[.general] = words
            // It can listen without them too.
            do { try await analyzer.setContext(context); Self.record("expecting \(words.count) words") } catch { Self.record("can't use the words: \(error.localizedDescription)") }
            try await analyzer.start(inputSequence: stream)
            reading = Task { [weak self] in
                do {
                    for try await r in transcriber.results {
                        guard let self, self.analyzer === analyzer else { return } // a late result of a closed session
                        self.heard(String(r.text.characters), final: r.isFinal, range: r.range)
                    }
                } catch { Self.record("results ended: \(error.localizedDescription)") }
            }
            // The page of Claude Code must record first. See Claude.record.
            if file == nil, Agent.shared.usesClaude { await Claude.shared.record() }
            guard self.analyzer === analyzer else { return } // stopped meanwhile
            if let file { try feed(file, format: format) } else { try listen(format: format); live = true }
            heardAt = Date()
            if Agent.shared.provider?.setup.style == .quick { Eyes.start() }
            called()
            Self.play(1113)
            Self.record("listening (\(locale.identifier))")
            Task { await watch(analyzer) }
        } catch {
            Self.record("could not start: \(error.localizedDescription)")
            stop()
        }
    }

    func stop() {
        guard on else { return }
        on = false; live = false; lent = false
        Eyes.stop()
        engine?.stop(); engine?.inputNode.removeTap(onBus: 0); engine = nil
        input?.finish(); input = nil
        reading?.cancel(); reading = nil
        if !Agent.shared.running { Claude.shared.quiet() }
        let a = analyzer; analyzer = nil
        Task { await a?.cancelAndFinishNow() }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        hearing = ""
        Self.loudness = 0
        Self.play(1114)
        Self.record("stopped listening")
    }

    private func listen(format: AVAudioFormat) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
        watchSession()
        try startEngine(format)
    }

    // Changed in hotwheelz3000/airswipe-app: iOS takes what this phone plays, such as a podcast, out of what the microphone hears.
    static let echoKey = "cancelEcho"
    /// It gave no sound in this run of the app, so the plain microphone is used.
    private var echoFailed = false
    /// Whether the running engine has given any sound that isn't pure silence.
    nonisolated(unsafe) private static var gotSound = false
    private var restarts: [Date] = []

    private func startEngine(_ format: AVAudioFormat) throws {
        guard UserDefaults.standard.object(forKey: Self.echoKey) as? Bool ?? true, !echoFailed else { return try startEngine(format, echo: false) }
        do { try startEngine(format, echo: true) } catch {
            // If the microphone is taken, the plain one doesn't start either. See recover.
            try startEngine(format, echo: false)
            return Self.record("echo cancellation can't start, using the plain microphone: \(error.localizedDescription)")
        }
        let started = engine
        Task {
            try? await Task.sleep(for: .seconds(4))
            guard on, live, !recovering, let started, engine === started, started.isRunning, !Self.gotSound else { return }
            Self.record("no sound with echo cancellation, using the plain microphone")
            echoFailed = true
            retry()
        }
    }

    private func startEngine(_ format: AVAudioFormat, echo: Bool) throws {
        let engine = AVAudioEngine()
        if echo {
            do {
                try engine.inputNode.setVoiceProcessingEnabled(true)
                engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            } catch { Self.record("no echo cancellation: \(error.localizedDescription)") }
        }
        Self.gotSound = false
        let mic = engine.inputNode.outputFormat(forBus: 0)
        Self.record("microphone format \(Int(mic.sampleRate)) Hz, \(mic.channelCount) ch\(engine.inputNode.isVoiceProcessingEnabled ? ", echo cancelled" : "")")
        let input = self.input
        var convert: AVAudioConverter?
        var seen: AVAudioFormat?
        engine.inputNode.installTap(onBus: 0, bufferSize: 2048, format: nil) { buffer, _ in
            if seen != buffer.format {
                Self.record("audio arrives as \(Int(buffer.format.sampleRate)) Hz, \(buffer.format.channelCount) ch")
                seen = buffer.format
                convert = AVAudioConverter(from: buffer.format, to: format)
                // With echo cancellation there can be more channels. The first is the voice.
                if buffer.format.channelCount > 1 { convert?.channelMap = [0] }
            }
            Self.level(buffer)
            guard let c = convert, let out = Self.converted(buffer, c, format) else { return }
            input?.yield(AnalyzerInput(buffer: out))
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
        self.format = format
    }

    private var format: AVAudioFormat?
    private var watching = false
    private func watchSession() {
        guard !watching else { return }
        watching = true
        let c = NotificationCenter.default
        c.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { n in
            let t = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            Self.record("audio interrupted: \(t == .began ? "began" : "ended")")
            Task { @MainActor in
                // The end of an interruption is when iOS gives the microphone back.
                if t == .ended { if !Voice.shared.hears { Voice.shared.retry() } } else { await Voice.shared.recover() }
            }
        }
        c.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { n in
            let r = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            let i = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portType.rawValue ?? "none"
            Self.record("audio route changed (reason \(r)), input \(i), \(Int(AVAudioSession.sharedInstance().sampleRate)) Hz")
        }
        c.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { n in
            let changed = (n.object as? AVAudioEngine).map(ObjectIdentifier.init)
            Task { @MainActor in
                let v = Voice.shared
                // Turning echo cancellation on is a change too. The engine only has to start again if it stopped.
                guard v.on, !v.recovering, !v.lent, let f = v.format, let e = v.engine, changed == ObjectIdentifier(e), !e.isRunning else { return }
                Self.record("audio setup changed, restarting the microphone")
                v.restarts = v.restarts.filter { -$0.timeIntervalSinceNow < 10 } + [Date()]
                if v.restarts.count > 4, !v.echoFailed { v.echoFailed = true; Self.record("too many changes, using the plain microphone") }
                v.engine?.inputNode.removeTap(onBus: 0); v.engine?.stop(); v.engine = nil
                do { try v.startEngine(f) } catch { Self.record("restart failed: \(error.localizedDescription)"); v.retry() }
            }
        }
    }

    /// Changed in hotwheelz3000/airswipe-app: how the microphone is taken back.
    /// Whether this session's microphone worked once, so it can be taken back.
    private var live = false
    private(set) var recovering = false
    /// Something changed that makes another try worth it now, such as the end of a call.
    private var nudged = false
    /// The person came back to the app, so the page of Claude Code can record again as well.
    private var fresh = false
    /// The person asked for the microphone again, and wants to hear when it is back.
    private var tellBack = false
    /// Whether the microphone really runs now, not only whether it should.
    var hears: Bool { on && !recovering && (!live || engine?.isRunning == true) }

    /// The app came to the front, the only place where iOS always lets the microphone start.
    /// If the page of Claude Code was silenced, it records again too, so that it doesn't have to be woken later.
    func returned() { if live, !hears || Agent.shared.usesClaude && Claude.shared.muted { fresh = true; retry() } }

    /// Starts the page's recording again, and then the microphone. Only in front.
    func renew() async {
        guard on, live else { return await Claude.shared.recordAgain() }
        fresh = true
        retry()
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(100))
            if hears, !fresh { return }
        }
    }

    /// Brings this app to the front for a moment, where iOS lets everything record again, and goes back.
    /// before: the app to go back to if Siri is in front.
    nonisolated static func renewInFront(before: String? = nil) async throws {
        try await Agent.phone {
            var back: String?
            let away = !Hand.selfInFront
            if away {
                let s = try Hand.read()
                guard s.app != "a system alert" else { throw PhoneError.failed("an alert is open") }
                back = Hand.bundle(s.pid) ?? Phone.bundle(ofProcess: s.pid)
                // Siri may still show its answer over the app.
                if back?.lowercased().contains("siri") == true { back = before }
                guard back != nil else { throw PhoneError.failed("can't tell which app to go back to") }
                try Hand.open(Hand.me)
            }
            let done = DispatchSemaphore(value: 0)
            Task { @MainActor in await Voice.shared.renew(); done.signal() }
            _ = done.wait(timeout: .now() + 5)
            if away, let back { if back == Hand.home { Hand.goHome() } else { try Hand.open(back) } }
        }
    }

    /// Siri has the microphone, and nothing here may take it.
    private var lent = false
    /// When this app last came to the front by itself for the microphone.
    private var broughtBack = Date.distantPast

    /// Lets go of the microphone, so that Siri can speak and listen, and takes it back when Siri is done.
    func lendToSiri(_ words: String) async throws -> Bool {
        let had = on && live
        func pids() async -> Set<Int32> { Set((try? await Agent.phone { Phone.activeApps().map(\.int32Value) }) ?? []) }
        let old = await pids()
        let before = try? await Agent.phone { () -> String? in
            if Hand.selfInFront { return Hand.me }
            guard let pid = Phone.activeApps().map(\.int32Value).first(where: { $0 > 0 && $0 != getpid() && Hand.bundle($0) != Hand.home }) else { return Hand.home }
            return Hand.bundle(pid) ?? Phone.bundle(ofProcess: pid)
        }
        if had {
            lent = true
            for _ in 0..<20 where recovering { try? await Task.sleep(for: .milliseconds(100)) }
            engine?.inputNode.removeTap(onBus: 0); engine?.stop(); engine = nil
            Claude.shared.quiet()
            try? await Task.sleep(for: .milliseconds(200))
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            Self.record("lent the microphone to Siri")
        }
        let from = Date() // asking can take several seconds, in which Siri already answers
        let problem = try await Agent.phone { Phone.askSiri(words) }
        // XCTest mostly complains that it can't see Siri on the screen, but Siri got the words.
        let asked = problem?.contains("unrecognized selector") != true
        Self.record("Siri asked: \(asked) (\(problem ?? "no problem")), after \(Int(-from.timeIntervalSinceNow * 1000)) ms")
        var seen = false
        if asked {
            // Siri shows over the app until it is done, or the person closes it.
            var gone = 0
            while -from.timeIntervalSinceNow < 60, !Task.isCancelled, on == had || !had {
                try? await Task.sleep(for: .milliseconds(500))
                let shows = (try? await Agent.phone { Phone.isInFront("com.apple.siri") }) ?? false
                let new = await pids().subtracting(old)
                if shows || !new.isEmpty { seen = true; gone = 0 } else { gone += 1 }
                // Without a sign of Siri, a short answer has ended after a while.
                if seen ? gone >= 3 : -from.timeIntervalSinceNow > 15 { break }
            }
            Self.record("Siri \(seen ? "was in front" : "wasn't noticed"), waited \(Int(-from.timeIntervalSinceNow)) s")
        }
        guard had else { return asked }
        lent = false
        guard on, live else { return asked } // turned off meanwhile
        do { try await Self.renewInFront(before: before ?? nil) } catch {
            Self.record("can't come to the front after Siri: \(error.localizedDescription)")
            retry()
        }
        Self.record("microphone after Siri: \(hears ? "back" : "not back yet")")
        if hears { Self.play(1113) }
        return asked
    }

    private func retry() {
        nudged = true
        if !recovering { Task { await recover() } }
    }

    /// Another recording, a call or Siri took the microphone. Takes it back as soon as iOS allows it, and tries until then.
    private func recover() async {
        guard !recovering, !lent, on, live, let f = format else { return }
        recovering = true
        defer { recovering = false; nudged = false; tellBack = false; fresh = false }
        let session = analyzer // a new session has another one
        var tries = 0, due = Date().addingTimeInterval(0.3)
        // How often iOS gave the session but not the microphone, as it does behind another app.
        var refused = 0
        while true {
            try? await Task.sleep(for: .milliseconds(100))
            guard on, live, !lent, analyzer === session else { return }
            if nudged { nudged = false; tries = 0; due = min(due, Date().addingTimeInterval(0.2)) }
            guard Date() >= due else { continue }
            tries += 1
            engine?.inputNode.removeTap(onBus: 0); engine?.stop(); engine = nil
            var active = false
            do {
                try AVAudioSession.sharedInstance().setActive(true)
                active = true
                // The page of Claude Code must record first, as in start. Only in front can it start again.
                if Hand.selfInFront, Agent.shared.usesClaude, fresh || tries % 5 == 0 {
                    fresh = false
                    try? AVAudioSession.sharedInstance().setActive(false)
                    await Claude.shared.recordAgain()
                    guard on, live, analyzer === session else { return }
                    try AVAudioSession.sharedInstance().setActive(true)
                }
                try startEngine(f)
                if tellBack { Self.play(1113) }
                return Self.record("the microphone is back (try \(tries))")
            } catch {
                refused = active ? refused + 1 : 0
                if tries <= 5 || tries % 20 == 0 { Self.record("no microphone yet (try \(tries)): \(error.localizedDescription)") }
            }
            due = Date().addingTimeInterval([0.5, 1, 2][min(tries - 1, 2)])
            // Whatever took it is done, such as dictation. In front it comes back at once. Not in the middle of a task.
            if refused >= 4, !Hand.selfInFront, !Agent.shared.running, -broughtBack.timeIntervalSinceNow > 60 {
                broughtBack = Date()
                Self.record("coming to the front for the microphone")
                Task { do { try await Self.renewInFront() } catch { Self.record("can't come to the front: \(error.localizedDescription)") } }
            }
        }
    }

    /// Plays a file in at its real speed, as a test of the whole path.
    private func feed(_ url: URL, format: AVAudioFormat) throws {
        let file = try AVAudioFile(forReading: url)
        guard let convert = AVAudioConverter(from: file.processingFormat, to: format) else { throw PhoneError.failed("can't convert the file") }
        let input = self.input
        Task.detached {
            let chunk = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
            while let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk), (try? file.read(into: b, frameCount: chunk)) != nil, b.frameLength > 0 {
                Self.level(b)
                if let out = Self.converted(b, convert, format) { input?.yield(AnalyzerInput(buffer: out)) }
                try? await Task.sleep(for: .milliseconds(100))
            }
            // Silence after the file, so the last words end.
            if let quiet = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate / 10)) {
                quiet.frameLength = quiet.frameCapacity
                for _ in 0..<30 { input?.yield(AnalyzerInput(buffer: quiet)); try? await Task.sleep(for: .milliseconds(100)) }
            }
            Self.record("file played")
        }
    }

    private nonisolated static func converted(_ b: AVAudioPCMBuffer, _ c: AVAudioConverter, _ f: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(Double(b.frameLength) * f.sampleRate / b.format.sampleRate) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: frames) else { return nil }
        var given = false
        var error: NSError?
        c.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true; status.pointee = .haveData; return b
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }

    private func heard(_ text: String, final: Bool, range: CMTimeRange) {
        // Words already sent can be finalized again later.
        guard CMTimeCompare(range.start, sentUpTo) >= 0 else { return }
        // Noise can come out as only dots.
        let words = text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        if final { if words { done += (done.isEmpty || done.hasSuffix(" ") || text.hasPrefix(" ") ? "" : " ") + text }; partial = "" } else { partial = words ? text : "" }
        if final { Self.record("final: \"\(text)\"") }
        lastEnd = CMTimeMaximum(lastEnd, range.end)
        heardAt = Date()
        hearing = (done + partial).trimmingCharacters(in: .whitespaces)
    }

    /// A pause ends what was said.
    private func watch(_ session: SpeechAnalyzer) async {
        var offs = 0
        while true {
            try? await Task.sleep(for: .milliseconds(100))
            guard analyzer === session else { return }
            let text = (done + partial).trimmingCharacters(in: .whitespacesAndNewlines)
            // An off phrase doesn't wait for silence, which may not come while something plays. Only for a moment, as more words may follow.
            offs = Self.turnsOff(text) ? offs + 1 : 0
            if offs >= 4 {
                done = ""; partial = ""; sentUpTo = lastEnd; hearing = ""
                return send(text)
            }
            // A pause in the sound ends what was said. Then the last words are made final.
            if !text.isEmpty, -Self.lastLoud.timeIntervalSinceNow > 0.6 {
                try? await session.finalize(through: nil)
                try? await Task.sleep(for: .milliseconds(150))
                guard analyzer === session else { return }
                let all = (done + partial).trimmingCharacters(in: .whitespacesAndNewlines)
                done = ""; partial = ""; sentUpTo = lastEnd; hearing = ""
                send(all)
            }
        }
    }

    // MARK: While something plays
    // Changed in hotwheelz3000/airswipe-app: a show or a song in another app isn't a command. If the owner wants, then while one plays,
    // a command starts with "computer", or comes right after the Action button or "computer" alone.

    static let nameKey = "nameWhilePlaying"
    /// Whether another app played sound when something was heard last. The model is told. See Words.fromSpeech.
    nonisolated(unsafe) private(set) static var playing = false
    private var calledUntil = Date.distantPast
    /// The last command that did something, or touch in this app. Talk that led to nothing doesn't count.
    nonisolated(unsafe) static var usedAt = Date()
    static let closeKey = "closeUnused"
    func closeWhenUnused() {
        Task {
            while true {
                try? await Task.sleep(for: .seconds(10))
                guard UserDefaults.standard.object(forKey: Self.closeKey) as? Bool ?? true, Agent.shared.provider != nil else { continue }
                if Agent.shared.running || Phrases.shared.draft != nil { Self.usedAt = max(Self.usedAt, Date().addingTimeInterval(-240)); continue }
                guard -Self.usedAt.timeIntervalSinceNow >= 300 else { continue }
                Self.record("not used for 5 minutes")
                return quit()
            }
        }
    }

    /// After "Hey Siri" alone, the next words are for Siri.
    private var siriUntil = Date.distantPast

    private func called() { calledUntil = Date().addingTimeInterval(10); Self.usedAt = Date() }

    /// "Mic off" is often heard as "make off".
    /// It is the only phrase that closes the app. It counts whatever plays, as a show or a song hardly has it alone.
    nonisolated static func turnsOff(_ said: String) -> Bool {
        said.range(of: #"^\W*((ok|okay|hey|please|computer)\W+)*((turn |switch )?(the |your )?(mic|mike|mick|microphone) (off|of)|(turn|switch) off (the |your )?(mic|mike|mick|microphone)|(make|mark|mack|might|my) (off|of))(\W+(now|please))*\W*$"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// When something was heard that isn't like a command. Several in a short time are a show, or people talking.
    private var talk: [Date] = []

    /// Whether it starts like something to do on a phone, or is a phrase of the owner.
    private func likeCommand(_ said: String) -> Bool {
        if Words.of(spoken).command(said, spoken) != nil || Basics.move(said) != nil || Phrases.shared.match(said) != nil || Phrases.parse(said) != nil { return true }
        let words = Basics.plain(said)
        // The words below are English.
        guard spoken.hasPrefix("en") else { return false }
        return words.split(separator: " ").count <= 25 && words.range(of: "^(\(Self.verbs)) \\S", options: .regularExpression) != nil
    }
    static let verbs = "open|close|go to|go back|play|pause|turn|set|scroll|swipe|call|text|send|message|email|type|tap|press|click|search|find|check|read|start|show me|take a|add|delete|remove|forget|reply|answer|post|save|copy|share|switch|launch|remind me|put on|skip|mute|unmute"

    /// What is meant for this app, or nil.
    private func meant(_ said: String) -> String? {
        if Self.turnsOff(said) { return said }
        if Phrases.shared.draft != nil || Date() < siriUntil { return said }
        if case .siri = Basics.move(said) { return said }
        func command(_ s: String) -> Bool { Words.of(spoken).command(s, spoken) != nil }
        let must = Self.playing && UserDefaults.standard.bool(forKey: Self.nameKey)
        if let name = said.range(of: #"^\W*((hey|ok|okay)\W+)?computer\b\W*"#, options: [.regularExpression, .caseInsensitive]) {
            let rest = String(said[name.upperBound...])
            if !rest.contains(where: \.isLetter), !rest.contains(where: \.isNumber) {
                called(); Self.play(1113)
                return nil
            }
            // Otherwise it may belong to the task, as in "computer science".
            if must || command(rest) || said[name].contains(",") { calledUntil = .distantPast; return rest }
        }
        // Without the name, only what is like a command counts while something plays or people talk. Right after the Action button, anything does.
        let like = likeCommand(said)
        if !like { talk = talk.filter { -$0.timeIntervalSinceNow < 30 } + [Date()] }
        if !must, !like, Self.playing || talk.count >= 3, Date() >= calledUntil {
            Self.record("ignored, like talk\(Self.playing ? " while another app plays sound" : "")")
            return nil
        }
        guard must, Date() >= calledUntil else { calledUntil = .distantPast; return said }
        // A running task can always be ended.
        if Agent.shared.running, command(said) { return said }
        Self.record("ignored, as another app plays sound")
        return nil
    }

    /// Something said couldn't be done.
    static func failed() { play(1053) }

    func quit(byVoice: Bool = false) {
        Agent.shared.stop()
        stop()
        Self.record("closing the app")
        // The long one, so that it is felt that it worked.
        if byVoice { AudioServicesPlaySystemSound(kSystemSoundID_Vibrate) }
        Task { try? await Task.sleep(for: .milliseconds(byVoice ? 700 : 400)); exit(0) }
    }

    private func send(_ said: String) {
        Self.playing = AVAudioSession.sharedInstance().isOtherAudioPlaying
        Self.record("heard \"\(said)\" (\(said.count) characters, \(Int(-Self.lastLoud.timeIntervalSinceNow * 1000)) ms after the sound ended (loudest \(Int(Self.loudest)) dB)\(Self.playing ? ", another app plays sound" : ""))")
        if said.range(of: #"^\W*(hey|hi|ok|okay)\W+siri\W*$"#, options: [.regularExpression, .caseInsensitive]) != nil, !Agent.shared.running {
            siriUntil = Date().addingTimeInterval(8)
            return Self.play(1113)
        }
        guard var text = meant(said) else { return }
        AudioServicesPlaySystemSound(1519)
        let command = Words.of(spoken).command(text, spoken)
        // Ends everything: the task, the microphone and the app, with its "Automation Running".
        if Self.turnsOff(text) { return quit(byVoice: true) }
        if !Agent.shared.running, Phrases.shared.hear(text) { Self.usedAt = Date(); return }
        // "Stop" and "cancel" only end the task.
        if command != nil {
            siriUntil = .distantPast
            Agent.shared.stop()
            return
        }
        if Date() < siriUntil { siriUntil = .distantPast; text = "Hey Siri, " + text }
        if Agent.shared.running {
            Self.lock.lock(); Self.inbox.append((text, Date())); Self.lock.unlock()
            Agent.shared.add(.user, text)
        } else {
            Agent.shared.start(text, byVoice: true)
        }
    }

    // MARK: A switch for Shortcuts

    private var listener: NWListener?

    /// Shortcuts can call http://127.0.0.1:8723/voice without leaving the app you are in. Only this phone can reach it.
    func serve() {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 8723)
        guard let l = try? NWListener(using: p) else { return Self.record("no switch for Shortcuts") }
        l.newConnectionHandler = { c in
            c.start(queue: .main)
            c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                let line = String(decoding: data ?? Data(), as: UTF8.self).split(separator: "\r\n").first ?? ""
                // Answers "off" when the microphone is off, so the Shortcut can open the app to start it.
                func answer(_ body: String) {
                    let reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    c.send(content: Data(reply.utf8), completion: .contentProcessed { _ in c.cancel() })
                }
                // For a Shortcut that closes the app, and with it "Automation Running".
                if line.hasPrefix("GET /quit ") { answer("closed"); Task { @MainActor in Voice.shared.quit() }; return }
                guard line.hasPrefix("GET /voice") else { return answer("airswipe") }
                Task { @MainActor in
                    let v = Voice.shared
                    Self.record("called from Shortcuts")
                    if line.hasPrefix("GET /voice/off") { v.stop(); return answer("off") }
                    if line.hasPrefix("GET /voice/on") {
                        if !v.on {
                            // Called right after the Shortcut opened the app, which may not be in front yet.
                            for _ in 0..<20 where !Hand.selfInFront { try? await Task.sleep(for: .milliseconds(100)) }
                            await v.start()
                            return answer(v.on ? "listening" : "off")
                        }
                        v.confirm()
                        return answer("listening")
                    }
                    if !v.hears { return answer("off") } // also when it was lost: opening the app takes it back
                    v.confirm()
                    answer("listening")
                }
            }
        }
        l.start(queue: .main)
        listener = l
    }
}
