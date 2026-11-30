import Foundation
import SQLite3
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
        return ExhibitContent(
            id: id, name: exhibit.name, type: exhibit.type, creator: exhibit.creator,
            year: exhibit.year, description: exhibit.description, sources: sources,
            intro: intro, topics: topics)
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
