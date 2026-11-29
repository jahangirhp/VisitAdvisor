import SwiftUI

// MARK: - Models (GET /admin/venues/{id}/objects/{id}/content)

struct ContentState: Decodable {
    struct Candidate: Decodable, Identifiable, Hashable {
        let id: String
        let url: String
        let title: String
        let publisher: String
        let reason: String?
        let passages: [String]
        let decision: String
        let sourceID: String?
        enum CodingKeys: String, CodingKey {
            case id, url, title, publisher, reason, passages, decision
            case sourceID = "source_id"
        }
    }

    struct Research: Decodable {
        let status: String
        let researchedAt: String?
        let error: String?
        let candidates: [Candidate]
        enum CodingKeys: String, CodingKey {
            case status, error, candidates
            case researchedAt = "researched_at"
        }
    }

    struct Citation: Decodable, Hashable {
        let sourceID: String
        let quote: String
        enum CodingKeys: String, CodingKey {
            case quote
            case sourceID = "source_id"
        }
    }

    struct Text: Decodable, Hashable {
        let text: String
        let citations: [Citation]
    }

    struct Sections: Decodable {
        let summary: Text?
        let introduction: Text?
        let facts: [Text]
        let story: Text?
        let history: Text?
        let interestingFact: Text?
        enum CodingKeys: String, CodingKey {
            case summary, introduction, facts, story, history
            case interestingFact = "interesting_fact"
        }
    }

    struct Content: Decodable {
        let sections: Sections
        let reviewStatus: String
        let edited: Bool
        enum CodingKeys: String, CodingKey {
            case sections, edited
            case reviewStatus = "review_status"
        }
        var approved: Bool { reviewStatus == "approved" }
    }

    let research: Research
    let acceptedSourceIDs: [String]
    let content: Content?
    enum CodingKeys: String, CodingKey {
        case research, content
        case acceptedSourceIDs = "accepted_source_ids"
    }

    /// The text a visitor hears: introduction, story (or history).
    var narration: String? {
        guard let sections = content?.sections else { return nil }
        let parts = [(sections.summary ?? sections.introduction)?.text, (sections.story ?? sections.history)?.text].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

// MARK: - Content sections on the object page

/// Find content → review sources → write → edit → approve.
struct ObjectContentSections: View {
    let api: AdminAPI
    let venueID: String
    let objectID: String
    @Binding var state: ContentState?
    @State private var working: String?
    @State private var error: String?
    @State private var editing: EditTarget?

    struct EditTarget: Identifiable {
        let id: String  // section key, or "fact-N"
        let title: String
        let text: String
    }

    var body: some View {
        Section {
            statusRow
            Button {
                run("Searching the web… this can take a minute") {
                    try await api.findContent(venue: venueID, object: objectID)
                }
            } label: {
                Label(state?.research.candidates.isEmpty == false ? "Find more content" : "Find content",
                      systemImage: "magnifyingglass")
            }
            .disabled(working != nil)
            if let working { HStack { ProgressView(); Text(working).font(.caption) } }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        } header: {
            Text("Content")
        } footer: {
            Text("OpenAI searches the web; the server downloads each page and keeps only passages about this object. Accept the sources that are really about it, then write the visitor text.")
        }

        if let candidates = state?.research.candidates, !candidates.isEmpty {
            Section("Sources found") {
                ForEach(candidates) { candidate in
                    SourceRow(candidate: candidate,
                              accept: { decide(candidate, accept: true) },
                              reject: { decide(candidate, accept: false) })
                }
                Button {
                    run("Writing visitor text… this can take a minute") {
                        try await api.writeContent(venue: venueID, object: objectID)
                    }
                } label: {
                    Label(state?.content == nil ? "Write content from accepted sources" : "Rewrite from accepted sources",
                          systemImage: "text.badge.star")
                }
                .disabled(working != nil || (state?.acceptedSourceIDs.isEmpty ?? true))
            }
        }

        if let content = state?.content {
            Section {
                HStack {
                    Label(content.approved ? "Approved" : "Not yet reviewed",
                          systemImage: content.approved ? "checkmark.seal.fill" : "exclamationmark.bubble")
                        .foregroundStyle(content.approved ? .green : .orange)
                    if content.edited { Text("· edited").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    if !content.approved {
                        Button("Approve") {
                            run("Approving…") { try await api.approveContent(venue: venueID, object: objectID) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            } header: {
                Text("Visitor text")
            } footer: {
                Text("Every part cites the accepted sources. Tap a part to edit its wording. Edited or new text needs approval again.")
            }
            Section {
                section("Summary", key: "summary", content.sections.summary,
                        missing: "Not written yet. Tap Rewrite from accepted sources (needs the latest server). Until then the guide reads the introduction.")
            } header: {
                Text("1 · Summary")
            } footer: {
                Text("Spoken after “This is … by …” when the visitor says yes. About 15 seconds.")
            }
            Section {
                section("Story", key: "story", content.sections.story,
                        missing: content.sections.history == nil
                            ? "No story: the accepted sources don't tell one. Accept more sources (Find content) and rewrite."
                            : "No story: the guide tells the history instead.")
                section("History", key: "history", content.sections.history)
                section("Interesting fact", key: "interesting_fact", content.sections.interestingFact)
            } header: {
                Text("2 · Content (detailed story)")
            } footer: {
                Text("Spoken when the visitor asks to hear more.")
            }
            Section("On screen only") {
                section("Introduction", key: "introduction", content.sections.introduction)
                ForEach(Array(content.sections.facts.enumerated()), id: \.offset) { index, fact in
                    section("Fact \(index + 1)", key: "fact-\(index)", fact)
                }
            }
            .sheet(item: $editing) { target in
                EditSectionView(target: target) { newText in save(target, newText) }
            }
        }
    }

    @ViewBuilder private var statusRow: some View {
        switch state?.research.status {
        case "failed":
            Text("Last search failed (\(state?.research.error ?? "unknown")).").font(.caption).foregroundStyle(.orange)
        case "done":
            let accepted = state?.acceptedSourceIDs.count ?? 0
            Text("\(state?.research.candidates.count ?? 0) sources found, \(accepted) accepted").font(.caption)
        default:
            Text("No content yet").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func section(_ title: String, key: String, _ text: ContentState.Text?,
                                      missing: String? = nil) -> some View {
        if text == nil, let missing {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.caption.bold()).foregroundStyle(.secondary)
                Text(missing).font(.caption).foregroundStyle(.orange)
            }
        }
        if let text {
            Button {
                editing = EditTarget(id: key, title: title, text: text.text)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.caption.bold()).foregroundStyle(.secondary)
                    Text(text.text).foregroundStyle(.primary).lineLimit(2)
                    Text("\(text.citations.count) citation\(text.citations.count == 1 ? "" : "s")")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func decide(_ candidate: ContentState.Candidate, accept: Bool) {
        run(nil) { try await api.decideSource(venue: venueID, object: objectID, candidate: candidate.id, accept: accept) }
    }

    private func save(_ target: EditTarget, _ text: String) {
        var changes: [String: Any] = [:]
        if target.id.hasPrefix("fact-"), let index = Int(target.id.dropFirst(5)),
           let facts = state?.content?.sections.facts {
            var texts = facts.map(\.text)
            texts[index] = text
            changes["facts"] = texts
        } else {
            changes[target.id] = text
        }
        run("Saving…") { try await api.editContent(venue: venueID, object: objectID, changes: changes) }
    }

    private func run(_ message: String?, _ action: @escaping () async throws -> ContentState) {
        working = message ?? "Saving…"
        error = nil
        Task {
            do { state = try await action() } catch { self.error = error.localizedDescription }
            working = nil
        }
    }
}

struct SourceRow: View {
    let candidate: ContentState.Candidate
    let accept: () -> Void
    let reject: () -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.title).font(.subheadline.bold()).lineLimit(2)
                    Text(candidate.publisher).font(.caption).foregroundStyle(.secondary)
                    if let reason = candidate.reason, !reason.isEmpty {
                        Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer()
                Text(candidate.decision.capitalized)
                    .font(.caption2.bold())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(color.opacity(0.2), in: Capsule())
                    .foregroundStyle(color)
            }
            DisclosureGroup("\(candidate.passages.count) passages", isExpanded: $expanded) {
                ForEach(candidate.passages, id: \.self) { passage in
                    Text("“\(passage)”").font(.caption).padding(.vertical, 2)
                }
                if let url = URL(string: candidate.url) { Link("Open page", destination: url).font(.caption) }
            }
            .font(.caption)
            HStack {
                Button("Accept", action: accept).disabled(candidate.decision == "accepted")
                Button("Reject", role: .destructive, action: reject).disabled(candidate.decision == "rejected")
            }
            .buttonStyle(.bordered).controlSize(.small)
        }
    }

    private var color: Color {
        switch candidate.decision {
        case "accepted": .green
        case "rejected": .red
        default: .orange
        }
    }
}

struct EditSectionView: View {
    let target: ObjectContentSections.EditTarget
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField(target.title, text: $text, axis: .vertical).lineLimit(4...20)
            }
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(text.trimmingCharacters(in: .whitespacesAndNewlines)); dismiss() }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { text = target.text }
        }
    }
}

/// A few words of a long text, with a button that opens all of it in a sheet.
struct TextPreview: View {
    let title: String
    let text: String
    var lines = 2
    @State private var showing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).font(.callout).lineLimit(lines)
            Button("Show full \(title.lowercased())") { showing = true }
                .font(.caption).buttonStyle(.borderless)
        }
        .sheet(isPresented: $showing) {
            NavigationStack {
                ScrollView {
                    Text(text).frame(maxWidth: .infinity, alignment: .leading).padding()
                        .textSelection(.enabled)
                }
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showing = false } } }
            }
            .presentationDetents([.medium, .large])
        }
    }
}
