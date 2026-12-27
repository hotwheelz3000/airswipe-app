import SwiftUI

/// Words that the speech model should expect, such as names. It then hears them more often, but can still hear others.
/// They stay on this phone.
enum Vocabulary {
    /// Known to be said to a phone, and easy to mishear. The owner can remove them.
    static let included = ["WhatsApp"]

    /// Which of the owner's lists.
    enum List: Hashable {
        case every
        /// Such as "sv-SE". All kinds of a language share a list, so "en-US" and "en-GB" have the same.
        case only(String)
        fileprivate var key: String {
            switch self { case .every: "words"; case .only(let l): "words.\(l.prefix { $0 != "-" })" }
        }
    }
    static func added(_ list: List) -> [String] { UserDefaults.standard.stringArray(forKey: list.key) ?? [] }
    static func set(_ words: [String], _ list: List) { UserDefaults.standard.set(words, forKey: list.key) }

    /// Kept instead of what is left, so that an update can include more.
    static var removed: [String] {
        get { UserDefaults.standard.stringArray(forKey: "words.removed") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "words.removed") }
    }
    static var kept: [String] { let gone = Set(removed); return included.filter { !gone.contains($0) } }

    /// Everything to expect in this language.
    static func all(_ language: String) -> [String] { joined(joined(added(.only(language)), added(.every)), kept) }

    /// Adds what isn't there yet. Capitals don't make another word.
    static func joined(_ words: [String], _ more: [String]) -> [String] {
        var seen = Set(words.map { $0.lowercased() })
        return words + more.filter { seen.insert($0.lowercased()).inserted }
    }
    /// What was typed: one word or phrase, or several with commas.
    static func parse(_ typed: String) -> [String] {
        typed.components(separatedBy: CharacterSet(charactersIn: ",،、，\n")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

struct VocabularyPage: View {
    /// Observed, so that the list changes with it. The same default as Voice.language.
    @AppStorage("language") private var language = "en-US"
    @State private var kept = Vocabulary.kept

    /// "Swedish" for "sv-SE", because its kinds share a list.
    private var name: String {
        let code = String(language.prefix { $0 != "-" })
        return Locale.current.localizedString(forLanguageCode: code) ?? code
    }

    var body: some View {
        Form {
            Group {
                Section { Added(list: .every) } header: { Head("Your words") } footer: {
                    Foot("Names and words Airswipe gets wrong, such as Saoirse. Used in every language, from the next time you start talking.")
                }
                Section { Added(list: .only(language)).id(language) } header: { Head("Only in \(name)") } footer: {
                    Foot("Used while your language is \(name).")
                }
                Section {
                    ForEach(kept, id: \.self) { Text($0) }.onDelete { at in
                        Vocabulary.removed += at.map { kept[$0] }
                        kept = Vocabulary.kept
                    }
                    if kept.count < Vocabulary.included.count { Button("Restore removed words") { Vocabulary.removed = []; kept = Vocabulary.kept } }
                } header: { Head("Included") } footer: { Foot("Used in every language. Swipe a word to the left to remove it.") }
            }
            .listRowBackground(Look.surface).listRowSeparatorTint(Look.line)
        }
        .rows().page("Vocabulary")
    }
}

/// The owner's words in one list, with a field to add more.
private struct Added: View {
    let list: Vocabulary.List
    @State private var words: [String]
    @State private var typed = ""
    @FocusState private var typing: Bool

    init(list: Vocabulary.List) { self.list = list; _words = State(initialValue: Vocabulary.added(list)) }

    var body: some View {
        HStack {
            TextField("Add a word or name", text: $typed).autocorrectionDisabled().textInputAutocapitalization(.words).submitLabel(.done).focused($typing)
                .onSubmit { add(); typing = true }
            if !Vocabulary.parse(typed).isEmpty { Button("Add", action: add).font(.callout.weight(.semibold)).foregroundStyle(Look.work) }
        }
        ForEach(words, id: \.self) { Text($0) }.onDelete { words.remove(atOffsets: $0); Vocabulary.set(words, list) }
    }

    private func add() {
        words = Vocabulary.joined(words, Vocabulary.parse(typed))
        Vocabulary.set(words, list)
        typed = ""
    }
}
