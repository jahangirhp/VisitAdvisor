import Foundation
import SQLite3
#if canImport(FoundationModels)
import FoundationModels
#endif
import VisitAdvisorKit

struct ExhibitContent: Identifiable, Sendable {
    struct Source: Sendable, Hashable { let title: String; let url: URL? }
    /// One of the venue's content topics (History, Fun facts, …) with its
    /// approved text; offered to the visitor as a spoken menu.
    struct Topic: Sendable, Hashable { let key: String; let label: String; let text: String }
    let id: String
    let name: String
    let type: String
    let creator: String?
    let year: String?
    let description: String?
    let sources: [Source]
    /// Short spoken intro (~5 s) after "This is … by …"; approved text only.
    var intro: String? = nil
    var topics: [Topic] = []
    /// Language of `intro` and `topics`: the visitor's guide language when the
    /// museum approved a translation for this object, else English ("en").
    var textLanguage = "en"
}

/// Offline exhibit content from the installed package's catalog.sqlite.
enum CatalogContent {
    static func exhibit(_ id: String, in package: VenuePackage) -> ExhibitContent? {
        guard let exhibit = package.index.exhibits[id] else { return nil }
        var sources: [ExhibitContent.Source] = []
        var db: OpaquePointer?
        let path = package.directory.appending(path: "catalog.sqlite").path
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db {
            defer { sqlite3_close(db) }
            var statement: OpaquePointer?
            let sql = "SELECT title, url FROM exhibit_sources WHERE exhibit_id = ? ORDER BY position"
            if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement {
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_text(statement, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                while sqlite3_step(statement) == SQLITE_ROW {
                    let title = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
                    let url = sqlite3_column_text(statement, 1).flatMap { URL(string: String(cString: $0)) }
                    sources.append(.init(title: title, url: url))
                }
            }
        }
        var intro: String?
        var topics: [ExhibitContent.Topic] = []
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db {
            defer { sqlite3_close(db) }
            // Packages prepared before topics existed have no guide tables.
            intro = query(db, "SELECT intro FROM exhibit_guide WHERE exhibit_id = ?", id) { statement in
                sqlite3_column_text(statement, 0).map { String(cString: $0) }
            }.first ?? nil
            topics = query(db, "SELECT key, label, text FROM exhibit_topics WHERE exhibit_id = ? ORDER BY position", id) { statement in
                guard let key = sqlite3_column_text(statement, 0), let label = sqlite3_column_text(statement, 1),
                      let text = sqlite3_column_text(statement, 2) else { return nil }
                return ExhibitContent.Topic(key: String(cString: key), label: String(cString: label), text: String(cString: text))
            }.compactMap { $0 }
        }
        var textLanguage = "en"
        let wanted = NarratorSettings.languageCode
        if wanted != "en", sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db {
            defer { sqlite3_close(db) }
            // Packages prepared before translations existed have no such tables.
            let otherTopics = query(db, "SELECT key, label, text FROM exhibit_topics_i18n WHERE exhibit_id = ? AND language = '\(wanted)' ORDER BY position", id) { statement in
                guard let key = sqlite3_column_text(statement, 0), let label = sqlite3_column_text(statement, 1),
                      let text = sqlite3_column_text(statement, 2) else { return nil as ExhibitContent.Topic? }
                return ExhibitContent.Topic(key: String(cString: key), label: String(cString: label), text: String(cString: text))
            }.compactMap { $0 }
            let otherIntro = query(db, "SELECT intro FROM exhibit_guide_i18n WHERE exhibit_id = ? AND language = '\(wanted)'", id) { statement in
                sqlite3_column_text(statement, 0).map { String(cString: $0) }
            }
            if !otherIntro.isEmpty || !otherTopics.isEmpty {
                intro = otherIntro.first ?? nil
                topics = otherTopics
                textLanguage = wanted
            }
        }
        return ExhibitContent(
            id: id, name: exhibit.name, type: exhibit.type, creator: exhibit.creator,
            year: exhibit.year, description: exhibit.description, sources: sources,
            intro: intro, topics: topics, textLanguage: textLanguage)
    }

    /// Label/plaque text per exhibit, read from the admin's photo (packages
    /// prepared before this have no such table: empty).
    static func labels(in package: VenuePackage) -> [String: String] {
        var db: OpaquePointer?
        let path = package.directory.appending(path: "catalog.sqlite").path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { return [:] }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT exhibit_id, text FROM exhibit_labels", -1, &statement, nil) == SQLITE_OK,
              let statement else { return [:] }
        defer { sqlite3_finalize(statement) }
        var labels: [String: String] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            if let id = sqlite3_column_text(statement, 0), let text = sqlite3_column_text(statement, 1) {
                labels[String(cString: id)] = String(cString: text)
            }
        }
        return labels
    }

    private static func query<T>(_ db: OpaquePointer, _ sql: String, _ id: String,
                                 _ row: (OpaquePointer) -> T) -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return [] }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var rows: [T] = []
        while sqlite3_step(statement) == SQLITE_ROW { rows.append(row(statement)) }
        return rows
    }
}

// MARK: - Interactive questions (offline)

/// Everything the guide may answer from: the approved texts of every object
/// in the installed venue download. Questions are answered by Apple's
/// on-device model (iOS 26, Apple Intelligence) when available, otherwise by
/// reading the best-matching approved sentence. Nothing leaves the phone.
final class VenueKnowledge: @unchecked Sendable {  // immutable after init
    struct Entry: Sendable {
        let exhibit: ExhibitContent
        /// Name, creator, year, type, intro, topics and description.
        let text: String
        let words: Set<String>
    }

    let venueName: String
    let entries: [Entry]

    init(package: VenuePackage) {
        venueName = package.manifest.venueName
        entries = package.index.exhibits.keys.sorted().compactMap { id in
            guard let exhibit = CatalogContent.exhibit(id, in: package) else { return nil }
            let text = Self.fullText(exhibit)
            return Entry(exhibit: exhibit, text: text, words: Self.keywords(text))
        }
    }

    static func fullText(_ exhibit: ExhibitContent) -> String {
        var parts = ["Name: \(exhibit.name)."]
        if let creator = exhibit.creator { parts.append("Made by: \(creator).") }
        if let year = exhibit.year { parts.append("Date: \(year).") }
        parts.append("Type: \(exhibit.type).")
        if let intro = exhibit.intro { parts.append(intro) }
        for topic in exhibit.topics { parts.append("\(topic.label): \(topic.text)") }
        if exhibit.topics.isEmpty, let description = exhibit.description { parts.append(description) }
        return parts.joined(separator: "\n")
    }

    private static let stopWords: Set<String> = [
        "the", "a", "an", "is", "are", "was", "were", "be", "of", "to", "in", "on", "at", "for", "and", "or",
        "it", "this", "that", "these", "those", "what", "who", "whom", "which", "when", "where", "why", "how",
        "did", "does", "do", "can", "could", "would", "you", "me", "tell", "about", "there", "here", "with",
        "from", "by", "its", "has", "have", "had", "i", "we", "they", "he", "she", "his", "her", "their",
        "any", "some", "much", "many", "please", "guide", "hey", "know",
    ]

    static func keywords(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count > 2 && !stopWords.contains($0) }
            .map { $0.hasSuffix("s") && $0.count > 4 ? String($0.dropLast()) : $0 })
    }

    /// Objects best matching a query (venue-wide questions).
    func search(_ query: String, limit: Int = 4) -> [Entry] {
        let wanted = Self.keywords(query)
        guard !wanted.isEmpty else { return [] }
        return entries
            .map { ($0, $0.words.intersection(wanted).count) }
            .filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
            .prefix(limit).map(\.0)
    }

    /// Without the on-device model: the approved sentence(s) that best match
    /// the question, or nil when nothing matches.
    func bestSentences(for question: String, in exhibit: ExhibitContent?) -> String? {
        let wanted = Self.keywords(question)
        guard !wanted.isEmpty else { return nil }
        let texts = exhibit.map { [Self.fullText($0)] } ?? search(question).map(\.text)
        let sentences = texts.flatMap { NaturalVoice.sentences($0.replacingOccurrences(of: "\n", with: " ")) }
        let scored = sentences.map { ($0, Self.keywords($0).intersection(wanted).count) }
            .filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
        guard let best = scored.first else { return nil }
        return scored.prefix(2).filter { $0.1 == best.1 }.map(\.0).joined(separator: " ")
    }
}

#if canImport(FoundationModels)
@available(iOS 26.0, *)
@Generable
struct GuideAnswer {
    @Guide(description: "The spoken answer: at most three short sentences, plain words, no lists or symbols.")
    var answer: String
    @Guide(description: "true only if the supplied museum texts contain the answer.")
    var supported: Bool
}

/// Lets the model look up other objects of the venue ("what else is by …").
@available(iOS 26.0, *)
struct SearchCollectionTool: Tool {
    let knowledge: VenueKnowledge
    let name = "searchCollection"
    let description = "Searches this venue's collection. Use it for questions about other objects, artists, periods or what else can be seen here."

    @Generable
    struct Arguments {
        @Guide(description: "A few keywords, e.g. an artist, material, period or kind of object.")
        var query: String
    }

    func call(arguments: Arguments) async throws -> String {
        let hits = knowledge.search(arguments.query)
        guard !hits.isEmpty else { return "No objects in this venue match." }
        return hits.map { String($0.text.prefix(700)) }.joined(separator: "\n---\n")
    }
}
#endif

/// Answers a visitor's spoken question from approved offline texts only.
enum QuestionAnswering {
    /// Whether this iPhone can use Apple's on-device model (else: matching sentences).
    static var onDeviceModelAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    /// Why the on-device model can't be used, for the settings screen.
    static var onDeviceModelStatus: String {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return "On-device AI is ready."
            case .unavailable(.appleIntelligenceNotEnabled):
                return "Turn on Apple Intelligence for better answers."
            case .unavailable(.modelNotReady):
                return "On-device AI is still downloading."
            case .unavailable:
                return "Simple answers on this iPhone."
            }
        }
        #endif
        return "Simple answers on this iOS version."
    }

    static var unknown: String {
        switch NarratorSettings.languageCode {
        case "nl": "Die informatie heb ik niet."
        case "de": "Diese Information habe ich nicht."
        case "fr": "Je n'ai pas cette information."
        default: "I don't have that information."
        }
    }

    private static var hereIsWhatIKnow: String {
        switch NarratorSettings.languageCode {
        case "nl": "Dit is wat ik weet. "
        case "de": "Das weiß ich darüber. "
        case "fr": "Voici ce que je sais. "
        default: "Here is what I know. "
        }
    }

    static func answer(_ question: String, about exhibit: ExhibitContent?, knowledge: VenueKnowledge) async -> String {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *), onDeviceModelAvailable {
            if let answer = await modelAnswer(question, about: exhibit, knowledge: knowledge) { return answer }
        }
        #endif
        if let sentences = knowledge.bestSentences(for: question, in: exhibit) {
            return hereIsWhatIKnow + sentences
        }
        return unknown
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, *)
    private static func modelAnswer(_ question: String, about exhibit: ExhibitContent?,
                                    knowledge: VenueKnowledge) async -> String? {
        let instructions = """
        You are the audio guide of \(knowledge.venueName). Answer the visitor's question using ONLY \
        the museum texts given to you and the searchCollection tool. Never use outside knowledge, \
        never guess. If the texts do not contain the answer, set supported to false. Answer in at \
        most three short spoken sentences, in \(["nl": "Dutch", "de": "German", "fr": "French"][NarratorSettings.languageCode] ?? "English").
        """
        // The object in view: its approved texts (bounded to stay well inside
        // the model's ~4,000-token window). Venue questions use the tool.
        var context = "No object is in view right now."
        if let exhibit {
            context = "The object the visitor is looking at:\n" + String(VenueKnowledge.fullText(exhibit).prefix(7_000))
        }
        let session = LanguageModelSession(tools: [SearchCollectionTool(knowledge: knowledge)],
                                           instructions: instructions)
        do {
            let response = try await session.respond(
                to: "\(context)\n\nVisitor's question: \(question)",
                generating: GuideAnswer.self)
            let result = response.content
            guard result.supported, !result.answer.isEmpty else { return unknown }
            return result.answer
        } catch {
            return nil  // e.g. context too long or guardrail: fall back to sentences
        }
    }
    #endif
}
