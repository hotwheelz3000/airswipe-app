import SwiftUI

// Added in hotwheelz3000/airswipe-app.

/// A phrase of the owner, and what to do when they say it.
struct Phrase: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = ""
    /// In plain words, as the owner would say them, one after another.
    var steps: [String] = []
}

/// The owner's phrases. They are added in Settings, or by voice with "when I say good night, open Spotify, then go home".
@MainActor final class Phrases: ObservableObject {
    static let shared = Phrases()
    private static let key = "phrases"
    @Published private(set) var all: [Phrase] = UserDefaults.standard.data(forKey: Phrases.key).flatMap { try? JSONDecoder().decode([Phrase].self, from: $0) } ?? []
    /// The one being added or changed. What is said meanwhile goes into it.
    @Published var draft: Phrase?

    private func keep(_ new: [Phrase]) {
        all = new
        if let d = try? JSONEncoder().encode(new) { UserDefaults.standard.set(d, forKey: Self.key) }
    }

    func match(_ said: String) -> Phrase? {
        let s = Basics.plain(said)
        return s.isEmpty ? nil : all.first { Basics.plain($0.name) == s }
    }

    func remove(_ p: Phrase) { keep(all.filter { $0.id != p.id }) }

    // MARK: The draft

    private var steps: [String] { (draft?.steps ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } }
    /// Why the draft can't be kept, or nil.
    var problem: String? {
        guard let d = draft else { return "" }
        if Basics.plain(d.name).isEmpty { return "Add what you will say." }
        if Words.of(Voice.language).command(d.name, Voice.language) != nil || Voice.turnsOff(d.name) { return "“\(d.name)” already ends a task or closes Airswipe. Choose something else." }
        return steps.isEmpty ? "Add at least one step." : nil
    }

    @discardableResult func save() -> Bool {
        guard var d = draft, problem == nil else { return false }
        d.name = d.name.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)); d.steps = steps
        // The same phrase can't mean two things. The newer one counts.
        let others = all.filter { $0.id != d.id && Basics.plain($0.name) != Basics.plain(d.name) }
        if let i = all.firstIndex(where: { $0.id == d.id }) { var new = others; new.insert(d, at: min(i, new.count)); keep(new) } else { keep(others + [d]) }
        draft = nil
        Agent.shared.tell("Saved “\(d.name)”.")
        return true
    }

    // MARK: By voice

    /// Takes what is about the phrases themselves. False if it is something else.
    func hear(_ said: String) -> Bool {
        let s = Basics.plain(said)
        if draft != nil {
            if ["save", "save it", "save that", "yes", "yes save it", "done", "im done"].contains(s) {
                if !save() { Voice.failed() }
            } else if s == "discard" || Words.of(Voice.language).command(said, Voice.language) == .cancel {
                draft = nil
            } else if ["undo", "undo that", "remove that", "delete that", "remove the last one", "remove the last step"].contains(s) {
                if draft?.steps.isEmpty == false { draft?.steps.removeLast() }
            } else if draft?.name.isEmpty == true {
                draft?.name = said.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
            } else {
                draft?.steps += Self.split(said)
            }
            return true
        }
        if let d = Self.parse(said) {
            // Changing one that exists starts anew, but keeps its place.
            draft = Phrase(id: match(d.name)?.id ?? UUID(), name: d.name, steps: d.steps)
            Task { try? await Agent.phone { if !Hand.selfInFront { try Hand.open(Hand.me) } } }
            return true
        }
        if let r = s.range(of: "^(forget|delete|remove) (the phrase )?", options: .regularExpression), let p = match(String(s[r.upperBound...])) {
            remove(p)
            Agent.shared.tell("Forgot “\(p.name)”.")
            return true
        }
        return false
    }

    nonisolated static func split(_ s: String) -> [String] {
        s.replacingOccurrences(of: #"\s*([,;.](?=\s|$)(\s+(and then|then|and)\b)?|\b(and then|then)\b)\s*"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters)) }.filter { !$0.isEmpty }
    }

    /// "When I say good night, open Spotify, then go home". Without a comma, the steps start at the first word for something to do.
    nonisolated static func parse(_ said: String) -> (name: String, steps: [String])? {
        guard let r = said.range(of: #"^\W*when(ever)? i say\b\W*"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        var parts = split(String(said[r.upperBound...]))
        guard let first = parts.first else { return ("", []) }
        let verb = #"(?<=\S)\s+(?=(open|play|go|turn|set|scroll|pause|resume|call|text|send|close|start|show|launch|switch|message|type|tap|check|read|find|search|hey siri)\s+\S)"#
        if let v = first.range(of: verb, options: [.regularExpression, .caseInsensitive]) {
            parts.replaceSubrange(0...0, with: [String(first[..<v.lowerBound]), String(first[v.upperBound...])])
        }
        return (parts[0], Array(parts.dropFirst()))
    }
}

struct PhrasesPage: View {
    @ObservedObject var phrases = Phrases.shared
    var body: some View {
        Form {
            Group {
                Section {
                    ForEach(phrases.all) { p in
                        Button { phrases.draft = p } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.name).font(.headline)
                                Text(p.steps.joined(separator: ", ")).font(.subheadline).foregroundStyle(Look.soft).lineLimit(2)
                            }
                            .foregroundStyle(Look.ink).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                        }
                        .buttonStyle(.plain).accessibilityHint("Change it")
                    }
                    .onDelete { at in at.map { phrases.all[$0] }.forEach(phrases.remove) }
                    Button("Add a phrase") { phrases.draft = Phrase(steps: [""]) }.foregroundStyle(Look.work)
                } footer: {
                    Foot("Say a phrase by itself and Airswipe does its steps in order. You can add one by voice too: “When I say good night, open Spotify, play my sleep playlist, then go home.” To remove one, swipe it to the left, or say “forget good night”.")
                }
            }
            .listRowBackground(Look.surface).listRowSeparatorTint(Look.line)
        }
        .rows().page("Your phrases")
    }
}

/// Shows the draft, typed or said, before it is kept.
struct PhraseEditor: View {
    @ObservedObject var phrases = Phrases.shared
    @ObservedObject var voice = Voice.shared
    private var name: Binding<String> { Binding(get: { phrases.draft?.name ?? "" }, set: { phrases.draft?.name = $0 }) }
    private var steps: [String] { phrases.draft?.steps ?? [] }
    /// A row can be gone while its field still asks.
    private func step(_ i: Int) -> Binding<String> {
        Binding(get: { steps.indices.contains(i) ? steps[i] : "" }, set: { if steps.indices.contains(i) { phrases.draft?.steps[i] = $0 } })
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section { TextField("Such as good night", text: name).autocorrectionDisabled() } header: { Head("When I say") }
                    Section {
                        ForEach(Array(steps.indices), id: \.self) { i in TextField("Such as open Spotify", text: step(i), axis: .vertical) }
                            .onDelete { phrases.draft?.steps.remove(atOffsets: $0) }
                            .onMove { phrases.draft?.steps.move(fromOffsets: $0, toOffset: $1) }
                        Button("Add a step") { phrases.draft?.steps.append("") }.foregroundStyle(Look.work)
                    } header: { Head("Do this, in order") } footer: {
                        Foot((phrases.problem.map { $0 + " " } ?? "") + (voice.on ? "Say more steps, “undo”, “save” or “cancel”." : "Write each step as you would say it. If one fails, the rest isn’t done.")
                             + " A step that sends or buys something does it without asking you again.")
                    }
                }
                .listRowBackground(Look.surface).listRowSeparatorTint(Look.line)
            }
            .rows().page("Phrase", large: false)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { phrases.draft = nil } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { phrases.save() }.disabled(phrases.problem != nil) }
            }
        }
        .tint(Look.ink)
    }
}
