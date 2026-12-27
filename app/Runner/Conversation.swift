import SwiftUI

/// What was said and done, and a field for those who'd rather type.
struct Conversation: View {
    @ObservedObject var agent = Agent.shared
    @Environment(\.dismiss) private var dismiss
    @AppStorage("details") private var details = false
    @State private var text = ""
    @State private var open: Set<UUID> = []
    @FocusState private var writing: Bool
    private var task: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Conversation").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                // Without the microphone there is no Stop button after a task, which otherwise does this.
                if !agent.lines.isEmpty { Button("Clear") { agent.reset() }.frame(minHeight: 44).padding(.trailing, 16).accessibilityLabel("Clear the conversation") }
                Button("Done") { dismiss() }.font(.headline).frame(minHeight: 44)
            }
            .padding(.horizontal, 24).padding(.top, 16)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if agent.lines.isEmpty { Text("Nothing yet. What you say and what Airswipe does shows up here.").foregroundStyle(Look.soft).padding(.horizontal, 8) }
                    ForEach(Array(agent.lines.enumerated()), id: \.element.id) { i, l in
                        row(l)
                        // Below the last line of its task.
                        if details, let t = trace(i) { Details(trace: t, open: open.contains(t.id)) { open.formSymmetricDifference([t.id]) } }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 20)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            // Not when details open: they should unfold below the finger.
            .defaultScrollAnchor(open.isEmpty ? .bottom : .top, for: .sizeChanges)
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Type a task", text: $text, axis: .vertical).focused($writing).lineLimit(1...4).padding(.vertical, 11)
                // Stays open, so that the answer is here when airswipe comes back after the task.
                Button { open = []; agent.start(task); text = ""; writing = false } label: {
                    Image(systemName: "arrow.up").font(.headline).foregroundStyle(Look.onInk).frame(width: 44, height: 44).background(Look.ink, in: .circle)
                }
                .accessibilityLabel("Start").disabled(agent.running || task.isEmpty).opacity(agent.running || task.isEmpty ? 0.4 : 1)
            }
            .padding(6).padding(.leading, 14).background(Look.ground, in: .rect(cornerRadius: 28)).padding(.horizontal, 16).padding(.bottom, agent.provider == .chatgpt ? 0 : 12)
            if agent.provider == .chatgpt {
                HStack(spacing: 12) {
                    Text("Using ChatGPT plan").foregroundStyle(Look.soft)
                    Link("Manage usage", destination: Provider.chatgpt.usage).fontWeight(.semibold).foregroundStyle(Look.work).frame(minHeight: 44)
                }
                .font(.footnote)
            }
        }
        .foregroundStyle(Look.ink).tint(Look.ink)
        .presentationBackground(Look.surface).presentationCornerRadius(32).presentationDragIndicator(.visible)
    }

    private func trace(_ i: Int) -> Trace? {
        guard let id = agent.lines[i].task, i + 1 == agent.lines.count || agent.lines[i + 1].task != id else { return nil }
        return agent.traces.first { $0.id == id }
    }

    /// The owner on the right, airswipe on the left.
    @ViewBuilder private func row(_ l: Line) -> some View {
        switch l.kind {
        case .user:
            Text(l.text).foregroundStyle(Look.onInk).textSelection(.enabled).bubble(Look.ink)
                .padding(.leading, 56).frame(maxWidth: .infinity, alignment: .trailing).padding(.top, 10).accessibilityLabel("You: \(l.text)")
        case .agent, .problem:
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Orb().frame(width: 18, height: 18).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                Text(l.text).foregroundStyle(l.kind == .agent ? Look.ink : Look.danger).textSelection(.enabled)
            }
            .padding(.leading, 8).padding(.trailing, 40).padding(.vertical, 4).accessibilityElement(children: .combine).accessibilityLabel("Airswipe: \(l.text)")
        case .step: Text(l.text).font(.subheadline).foregroundStyle(Look.soft).padding(.leading, 36).padding(.trailing, 16)
        }
    }
}

private extension View {
    func bubble(_ color: Color) -> some View { padding(.horizontal, 16).padding(.vertical, 11).background(color, in: .rect(cornerRadius: 22)) }
}

/// How a task went, for debugging: its times, and when open, each turn and what it did.
private struct Details: View {
    let trace: Trace
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        // Counts on while the task runs.
        TimelineView(.periodic(from: trace.began, by: trace.ended == nil ? 0.5 : 3600)) { c in
            let now = trace.ended ?? max(c.date, trace.turns.last?.asked ?? trace.began)
            VStack(alignment: .leading, spacing: 14) {
                Button(action: toggle) {
                    HStack(spacing: 14) {
                        figure("Total", Trace.time(trace.total(now)))
                        figure("Model", Trace.time(trace.thinking(now)))
                        figure("Tools", Trace.time(trace.tools))
                        figure("Turns", "\(trace.turns.count)")
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(Look.soft).rotationEffect(.degrees(open ? 180 : 0))
                    }
                    .frame(minHeight: 44).contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityAddTraits(.isButton).accessibilityHint(open ? "Hides the turns" : "Shows the turns")
                if open {
                    VStack(alignment: .leading, spacing: 4) {
                        if trace.both(now) >= 0.05 { Text("Saved by overlapping: \(Trace.time(trace.both(now)))") }
                        Text("Starting and waiting: \(Trace.time(trace.other(now)))")
                    }
                    .foregroundStyle(Look.soft)
                    if !trace.start.isEmpty { part("Before turn 1", "") { actions(trace.start) } }
                    ForEach(Array(trace.turns.enumerated()), id: \.offset) { i, t in
                        part("Turn \(i + 1)", t.calls.joined(separator: ", ")) {
                            line(t.by ?? trace.model, t.model(now))
                            if let first = t.first { line("first step after", first.timeIntervalSince(t.asked), soft: true) }
                            if t.sent > 0 { Text("\(Trace.count(t.sent)) tokens in (\(Trace.count(t.cached)) cached), \(Trace.count(t.received)) out").foregroundStyle(Look.soft) }
                            actions(t.actions)
                        }
                    }
                }
            }
            .font(.footnote).monospacedDigit().padding(.horizontal, 16).padding(.vertical, open ? 10 : 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(Look.line, lineWidth: 1) }
        }
    }

    private func figure(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) { Text(name).font(.caption2).foregroundStyle(Look.soft); Text(value).fontWeight(.semibold).lineLimit(1) }
    }
    private func part(_ name: String, _ calls: String, @ViewBuilder _ rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider().overlay(Look.line).padding(.bottom, 5)
            HStack { Text(name).fontWeight(.semibold); Spacer(); Text(calls).foregroundStyle(Look.soft) }
            rows()
        }
    }
    private func line(_ what: String, _ seconds: Double, soft: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline) { Text(what); Spacer(); Text(Trace.time(seconds)) }.foregroundStyle(soft ? Look.soft : Look.ink)
    }
    /// Touches that ran together have one time.
    private func actions(_ all: [Trace.Action]) -> some View {
        ForEach(Array(all.enumerated()), id: \.offset) { _, a in
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(a.what.enumerated()), id: \.offset) { Text($1) }
                    if let p = a.problem { Text(p).foregroundStyle(Look.danger) }
                }
                Spacer()
                Text(Trace.time(a.seconds))
            }
        }
    }
}
