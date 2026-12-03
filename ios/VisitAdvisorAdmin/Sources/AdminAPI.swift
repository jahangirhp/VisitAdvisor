import Foundation

// MARK: - Models (shapes of /api/v1/admin and /live responses)

struct AdminVenue: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let city: String?
}

/// One of a venue's content topics (History, Fun facts, …), in menu order.
struct VenueTopic: Codable, Hashable, Identifiable {
    var key: String?
    var label: String
    var guidance: String
    /// In an object's content: a topic for this object only, not the venue's.
    var objectOnly: Bool? = nil
    var id: String { key ?? label }
    enum CodingKeys: String, CodingKey {
        case key, label, guidance
        case objectOnly = "object_only"
    }
}

/// Who deleted which venue and when (`GET /admin/venue-deletions`).
struct VenueDeletionRecord: Codable, Identifiable, Hashable {
    let locationID: String
    let name: String
    let deletedBy: String
    let deletedAt: String
    let objectCount: Int
    var id: String { locationID + deletedAt }

    enum CodingKeys: String, CodingKey {
        case name
        case locationID = "location_id", deletedBy = "deleted_by", deletedAt = "deleted_at", objectCount = "object_count"
    }

    var deletedDate: Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: deletedAt) ?? ISO8601DateFormatter().date(from: deletedAt)
    }
}

/// One row of `GET /admin/venues/{id}/objects` (photo coverage per object).
struct AdminObjectRow: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let type: String
    let target: Int
    let prepared: Int
    let pending: Int
    let missing: Int
    let needsPhotos: Bool
    let firstPhotoID: String?
    let recognitionDisabled: Bool?

    var isDisabled: Bool { recognitionDisabled == true }

    enum CodingKeys: String, CodingKey {
        case id, name, type, target, prepared, pending, missing
        case needsPhotos = "needs_photos"
        case firstPhotoID = "first_photo_id"
        case recognitionDisabled = "recognition_disabled"
    }
}

struct AdminInventory: Codable {
    let objects: [AdminObjectRow]
}

struct AdminPhoto: Codable, Identifiable, Hashable {
    struct Mask: Codable, Hashable { let sha256: String? }
    struct Capture: Codable, Hashable {
        struct Selection: Codable, Hashable { let method: String }
        let requestedView: String?
        let selection: Selection?
        let viewpointVerified: Bool?
        enum CodingKeys: String, CodingKey {
            case requestedView = "requested_view"
            case selection
            case viewpointVerified = "viewpoint_verified"
        }
    }

    let id: String
    let viewpoint: String?
    let sha256: String?
    let foregroundMask: Mask?
    let captureMetadata: Capture?
    let disabled: Bool?

    var isDisabled: Bool { disabled == true }

    enum CodingKeys: String, CodingKey {
        case id = "_id"
        case viewpoint, sha256, disabled
        case foregroundMask = "foreground_mask"
        case captureMetadata = "capture_metadata"
    }

    var hasMask: Bool { foregroundMask != nil }

    /// The angle recognition counts this photo as: a guided photo's angle only
    /// once staff confirmed it (3D objects need two different ones).
    var countedAngle: String? {
        if let capture = captureMetadata, capture.viewpointVerified != true { return nil }
        return viewpoint
    }

    /// A guided photo whose angle can be confirmed or withdrawn.
    var hasRequestedAngle: Bool { captureMetadata != nil && viewpoint != nil }

    /// How recognition uses this photo (see reference_focus.py).
    var preparationLabel: String {
        if hasMask { return "Background removed" }
        if let method = captureMetadata?.selection?.method, method != "full-frame" { return "Box crop" }
        return "Full photo (background kept)"
    }
}

struct AdminObjectDetail: Codable {
    struct Source: Codable, Hashable { let id: String; let title: String }
    let id: String
    let name: String
    let type: String
    let target: Int
    let prepared: Int
    let pending: Int
    let missing: Int
    let stale: Bool
    let sources: [Source]
    let photos: [AdminPhoto]
    let recognitionDisabled: Bool?
    let description: String?
    let creator: String?
    let year: String?

    var isDisabled: Bool { recognitionDisabled == true }

    enum CodingKeys: String, CodingKey {
        case id, name, type, target, prepared, pending, missing, stale, sources, photos, description, creator, year
        case recognitionDisabled = "recognition_disabled"
    }
}

struct CreatedObject: Codable {
    let id: String
    let name: String
    let type: String
    let sourceIDs: [String]
    enum CodingKeys: String, CodingKey {
        case id, name, type
        case sourceIDs = "source_ids"
    }
}

/// `GET /live/bundle/catalog.json?location_id=` — what the visitor camera matches against.
struct LiveCatalog: Codable {
    struct Object: Codable, Hashable { let id: String; let name: String; let type: String }
    struct Policy: Codable {
        let candidateFloor: Double?
        let candidateMargin: Double?
        let frameSize: Int?
        enum CodingKeys: String, CodingKey {
            case candidateFloor = "candidate_floor"
            case candidateMargin = "candidate_margin"
            case frameSize = "frame_size"
        }
    }
    let referenceVersion: String
    let policy: Policy
    let objects: [Object]
    enum CodingKeys: String, CodingKey {
        case referenceVersion = "reference_version"
        case policy, objects
    }
}

/// `POST /live/venues/{id}/package/prepare` (admin token).
struct PreparedPackage: Codable {
    let packageVersion: String
    let exhibitCount: Int
    let viewCount: Int
    let totalBytes: Int
    let createdAt: String
    enum CodingKeys: String, CodingKey {
        case packageVersion = "package_version"
        case exhibitCount = "exhibit_count"
        case viewCount = "view_count"
        case totalBytes = "total_bytes"
        case createdAt = "created_at"
    }
}

struct LiveResult: Codable {
    struct Candidate: Codable, Hashable { let id: String; let score: Double }
    let candidates: [Candidate]
    let inferenceMs: Double?
}

// MARK: - Client

enum AdminError: LocalizedError {
    case server(code: String, message: String, status: Int)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .server(_, let message, _): message
        case .badResponse: "The server returned an unexpected response."
        }
    }

    var code: String? { if case .server(let code, _, _) = self { code } else { nil } }
    var status: Int? { if case .server(_, _, let status) = self { status } else { nil } }
}

/// Admin API client. The token stays in the Keychain and is only sent as a
/// Bearer header to the configured VisitAdvisor server.
struct AdminAPI: Sendable {
    let baseURL: URL
    let token: String

    static var configuredBaseURL: URL {
        (Bundle.main.object(forInfoDictionaryKey: "VisitAdvisorAPIBaseURL") as? String)
            .flatMap(URL.init(string:)) ?? URL(string: "https://visitadvisor-api-t4ckjib5aq-ez.a.run.app")!
    }

    private func adminURL(_ path: String) -> URL { baseURL.appending(path: "api/v1/admin/" + path) }

    private func send(_ request: URLRequest) async throws -> Data {
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AdminError.badResponse }
        guard (200..<300).contains(http.statusCode) else { throw Self.error(data, status: http.statusCode) }
        return data
    }

    static func error(_ data: Data, status: Int) -> AdminError {
        struct Envelope: Decodable {
            struct Body: Decodable { let code: String; let message: String }
            let error: Body?
        }
        struct Flat: Decodable { let error: String; let reason: String? }
        if let envelope = try? JSONDecoder().decode(Envelope.self, from: data), let body = envelope.error {
            return .server(code: body.code, message: body.message, status: status)
        }
        if let flat = try? JSONDecoder().decode(Flat.self, from: data) {
            let readable = (flat.reason ?? flat.error).replacingOccurrences(of: "_", with: " ").capitalized
            return .server(code: flat.error, message: readable, status: status)
        }
        return .server(code: "HTTP_\(status)", message: "Server error \(status).", status: status)
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await send(URLRequest(url: adminURL(path))))
    }

    // Venues & objects

    func venues() async throws -> [AdminVenue] { try await get("venues") }

    /// Hides the venue everywhere (admin, visitor app, downloads). The server
    /// keeps the data and records who deleted it. `confirmName` must match.
    /// New name (and city) for a venue; its objects, photos and id stay.
    func renameVenue(venue: String, name: String, city: String?) async throws -> AdminVenue {
        var request = URLRequest(url: adminURL("venues/\(venue)"))
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body = ["name": name]
        if let city { body["city"] = city }
        request.httpBody = try JSONEncoder().encode(body)
        do {
            return try JSONDecoder().decode(AdminVenue.self, from: try await send(request))
        } catch let failure as AdminError where failure.status == 405 || (failure.status == 404 && failure.code == "HTTP_ERROR") {
            throw AdminError.server(code: "NOT_DEPLOYED", message: "The server cannot rename venues yet. Deploy the latest server code first.", status: 404)
        }
    }

    func deleteVenue(venue: String, confirmName: String, deletedBy: String) async throws {
        var request = URLRequest(url: adminURL("venues/\(venue)/delete"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["confirm_name": confirmName, "deleted_by": deletedBy])
        do {
            _ = try await send(request)
        } catch let failure as AdminError where failure.status == 405 || (failure.status == 404 && failure.code == "HTTP_ERROR") {
            throw AdminError.server(code: "NOT_DEPLOYED", message: "The server cannot delete venues yet. Deploy the latest server code first.", status: 404)
        }
    }

    func venueDeletions() async throws -> [VenueDeletionRecord] { try await get("venue-deletions") }

    /// The venue's content topics (the server's defaults if none were set).
    func venueTopics(venue: String) async throws -> [VenueTopic] {
        struct Body: Decodable { let topics: [VenueTopic] }
        do {
            let body: Body = try await get("venues/\(venue)/topics")
            return body.topics
        } catch let failure as AdminError where failure.status == 405 || (failure.status == 404 && failure.code == "HTTP_ERROR") {
            throw AdminError.server(code: "NOT_DEPLOYED", message: "The server does not have content topics yet. Deploy the latest server code first.", status: 404)
        }
    }

    /// Order is the order of the visitor's spoken menu.
    func setVenueTopics(venue: String, topics: [VenueTopic]) async throws -> [VenueTopic] {
        struct Body: Codable { let topics: [VenueTopic] }
        var request = URLRequest(url: adminURL("venues/\(venue)/topics"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Body(topics: topics))
        return try JSONDecoder().decode(Body.self, from: try await send(request)).topics
    }

    func objects(venue: String) async throws -> [AdminObjectRow] {
        let inventory: AdminInventory = try await get("venues/\(venue)/objects")
        return inventory.objects
    }

    func detail(venue: String, object: String) async throws -> AdminObjectDetail {
        try await get("venues/\(venue)/objects/\(object)")
    }

    func createObject(venue: String, name: String, type: String, creator: String? = nil, year: String?,
                      description: String?) async throws -> CreatedObject {
        var body: [String: String] = ["name": name, "type": type]
        if let creator, !creator.isEmpty { body["creator"] = creator }
        if let year, !year.isEmpty { body["year"] = year }
        if let description, !description.isEmpty { body["description"] = description }
        var request = URLRequest(url: adminURL("venues/\(venue)/objects"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try JSONDecoder().decode(CreatedObject.self, from: try await send(request))
    }

    /// Suggested object details from a label's text (read on the phone).
    struct LabelSuggestion: Decodable {
        let name: String?
        let creator: String?
        let year: String?
        let type: String
        let description: String?
        let confidence: String
    }

    func readLabel(venue: String, text: String) async throws -> LabelSuggestion {
        var request = URLRequest(url: adminURL("venues/\(venue)/label/read"))
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["text": String(text.prefix(4000))])
        do {
            return try JSONDecoder().decode(LabelSuggestion.self, from: try await send(request))
        } catch let failure as AdminError where failure.status == 404 && failure.code == "HTTP_ERROR" {
            throw AdminError.server(code: "NOT_DEPLOYED", message: "The server can't read labels yet. Deploy the latest server code first.", status: 404)
        }
    }

    /// The object's label photo and text (never used for recognition).
    func saveLabel(venue: String, object: String, jpeg: Data, text: String) async throws {
        var form = MultipartForm()
        form.add(field: "text", String(text.prefix(4000)))
        form.add(file: "image", filename: "label.jpg", type: "image/jpeg", data: jpeg)
        var request = URLRequest(url: adminURL("venues/\(venue)/objects/\(object)/label"))
        request.httpMethod = "PUT"
        request.timeoutInterval = 60
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = form.finished
        _ = try await send(request)
    }

    func deleteObject(venue: String, object: String) async throws {
        var request = URLRequest(url: adminURL("venues/\(venue)/objects/\(object)"))
        request.httpMethod = "DELETE"
        _ = try await send(request)
    }

    /// Name, type and visitor text; empty optional text clears it.
    func editObject(venue: String, object: String, name: String, type: String,
                    description: String, creator: String, year: String) async throws {
        var request = URLRequest(url: adminURL("venues/\(venue)/objects/\(object)"))
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode([
            "name": name, "type": type, "description": description, "creator": creator, "year": year,
        ])
        do {
            _ = try await send(request)
        } catch let failure as AdminError where failure.status == 405 {
            throw AdminError.server(code: failure.code ?? "", message: "The server does not support editing yet. Deploy the latest server code first.", status: 405)
        }
    }

    // MARK: Content (find sources → accept → write → edit → approve)

    private func contentURL(_ venue: String, _ object: String, _ tail: String = "") -> URL {
        adminURL("venues/\(venue)/objects/\(object)/content" + tail)
    }

    private func contentRequest(_ url: URL, method: String, body: Any? = nil, timeout: TimeInterval = 30) async throws -> ContentState {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        do {
            return try JSONDecoder().decode(ContentState.self, from: try await send(request))
        } catch let failure as AdminError where failure.status == 404 && failure.code == "HTTP_ERROR" || failure.status == 405 {
            throw AdminError.server(code: "NOT_DEPLOYED", message: "The server does not have content search yet. Deploy the latest server code first.", status: 404)
        }
    }

    func content(venue: String, object: String) async throws -> ContentState {
        try await contentRequest(contentURL(venue, object), method: "GET")
    }

    /// Web search for pages about the object (can take a minute).
    func findContent(venue: String, object: String) async throws -> ContentState {
        try await contentRequest(contentURL(venue, object, "/research"), method: "POST", timeout: 180)
    }

    func decideSource(venue: String, object: String, candidate: String, accept: Bool) async throws -> ContentState {
        try await contentRequest(contentURL(venue, object, "/candidates/\(candidate)"), method: "POST",
                                 body: ["decision": accept ? "accepted" : "rejected"])
    }

    /// Visitor text from the accepted sources (can take a minute).
    func writeContent(venue: String, object: String) async throws -> ContentState {
        try await contentRequest(contentURL(venue, object, "/generate"), method: "POST", timeout: 180)
    }

    /// One tap: web search by name, accept the pages about the object, write
    /// the visitor text (1–2 minutes). The text still needs approval.
    func writeWithAI(venue: String, object: String) async throws -> ContentState {
        do {
            return try await contentRequest(contentURL(venue, object, "/auto"), method: "POST", timeout: 300)
        } catch let failure as AdminError where failure.code == "NOT_DEPLOYED" {
            throw AdminError.server(code: "NOT_DEPLOYED", message: "The server does not have Write with AI yet. Deploy the latest server code first.", status: 404)
        }
    }

    /// A web page staff found themselves: the server downloads it and accepts it as a source.
    func addSource(venue: String, object: String, url: String) async throws -> ContentState {
        do {
            return try await contentRequest(contentURL(venue, object, "/sources"), method: "POST", body: ["url": url], timeout: 60)
        } catch let failure as AdminError where failure.code == "NOT_DEPLOYED" {
            throw AdminError.server(code: "NOT_DEPLOYED", message: "The server cannot add pages yet. Deploy the latest server code first.", status: 404)
        }
    }

    /// AI translations of the English texts into Dutch, German and French.
    func translate(venue: String, object: String, approve: Bool = false) async throws -> ContentState {
        try await contentRequest(contentURL(venue, object, "/translate"), method: "POST", body: ["approve": approve], timeout: 300)
    }

    func editTranslation(venue: String, object: String, language: String, changes: [String: Any]) async throws -> ContentState {
        try await contentRequest(contentURL(venue, object, "/translations/\(language)"), method: "PATCH", body: changes)
    }

    func approveTranslation(venue: String, object: String, language: String) async throws -> ContentState {
        try await contentRequest(contentURL(venue, object, "/translations/\(language)/approve"), method: "POST")
    }

    /// This object's own extra topics (at most two), on top of the venue's.
    func setObjectTopics(venue: String, object: String, labels: [String]) async throws -> ContentState {
        try await contentRequest(contentURL(venue, object, "/topics"), method: "PUT", body: ["labels": labels])
    }

    /// New name for one of this object's own topics; its text stays.
    func renameObjectTopic(venue: String, object: String, key: String, label: String) async throws -> ContentState {
        try await contentRequest(contentURL(venue, object, "/topics/\(key)"), method: "PATCH", body: ["label": label])
    }

    func editContent(venue: String, object: String, changes: [String: Any]) async throws -> ContentState {
        try await contentRequest(contentURL(venue, object), method: "PATCH", body: changes)
    }

    func approveContent(venue: String, object: String) async throws -> ContentState {
        try await contentRequest(contentURL(venue, object, "/approve"), method: "POST")
    }

    /// Disabled objects stay in the collection but are not recognised.
    func setObjectEnabled(venue: String, object: String, enabled: Bool) async throws {
        try await patchEnabled(adminURL("venues/\(venue)/objects/\(object)/recognition"), enabled: enabled)
    }

    /// A disabled photo is kept but not used for recognition.
    func setPhotoEnabled(venue: String, object: String, photo: String, enabled: Bool) async throws {
        try await patchEnabled(adminURL("venues/\(venue)/objects/\(object)/photos/\(photo)"), enabled: enabled)
    }

    private func patchEnabled(_ url: URL, enabled: Bool) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["enabled": enabled])
        do {
            _ = try await send(request)
        } catch let failure as AdminError where failure.status == 404 || failure.status == 405 {
            if failure.code == "PHOTO_NOT_FOUND" || failure.code == "OBJECT_NOT_FOUND" { throw failure }
            throw AdminError.server(code: failure.code ?? "", message: "The server does not support enable/disable yet. Deploy the latest server code first.", status: failure.status ?? 0)
        }
    }

    func deletePhoto(venue: String, object: String, photo: String) async throws {
        var request = URLRequest(url: adminURL("venues/\(venue)/objects/\(object)/photos/\(photo)"))
        request.httpMethod = "DELETE"
        _ = try await send(request)
    }

    func photoData(venue: String, object: String, photo: String, mask: Bool = false) async throws -> Data {
        try await send(URLRequest(url: adminURL("venues/\(venue)/objects/\(object)/photos/\(photo)" + (mask ? "/mask" : ""))))
    }

    /// Uploads one original photo (JPEG) with its capture details and optional mask.
    func upload(venue: String, object: String, photo: CapturedPhoto, captureGroup: String, sourceID: String?) async throws {
        var form = MultipartForm()
        form.add(field: "viewpoint", photo.view.label)
        form.add(field: "capture_group", captureGroup)
        form.add(field: "rights", "Photo rights details not supplied.")
        form.add(field: "source_id", sourceID ?? "")
        form.add(field: "capture_metadata", String(decoding: try photo.metadataJSON(), as: UTF8.self))
        form.add(file: "image", filename: "photo.jpg", type: "image/jpeg", data: photo.jpeg)
        if photo.useMask, let mask = photo.maskPNG {
            form.add(file: "foreground_mask", filename: "foreground-mask.png", type: "image/png", data: mask)
        }
        var request = URLRequest(url: adminURL("venues/\(venue)/objects/\(object)/photos"))
        request.httpMethod = "POST"
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = form.finished
        _ = try await send(request)
    }

    /// Prepares fingerprints for newly uploaded photos ("Save" in the web admin).
    /// Confirms (or withdraws) a saved photo's angle; the server prepares the object again.
    func confirmAngle(venue: String, object: String, photo: String, confirmed: Bool) async throws {
        var request = URLRequest(url: adminURL("venues/\(venue)/objects/\(object)/photos/\(photo)/angle"))
        request.httpMethod = "PUT"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["confirmed": confirmed])
        do {
            _ = try await send(request)
        } catch let failure as AdminError where failure.status == 404 || failure.status == 405 {
            if failure.code == "PHOTO_NOT_FOUND" { throw failure }
            throw AdminError.server(code: "NOT_DEPLOYED", message: "The server cannot confirm angles yet. Deploy the latest server code first.", status: 404)
        }
    }

    func save(venue: String, object: String) async throws {
        var request = URLRequest(url: adminURL("venues/\(venue)/objects/\(object)/save"))
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        _ = try await send(request)
    }

    // Visitor camera endpoints (public, same as the website)

    func liveCatalog(venue: String) async throws -> LiveCatalog {
        var components = URLComponents(url: baseURL.appending(path: "live/bundle/catalog.json"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "location_id", value: venue)]
        let (data, response) = try await URLSession.shared.data(from: components.url!)
        guard let http = response as? HTTPURLResponse else { throw AdminError.badResponse }
        guard http.statusCode == 200 else { throw Self.error(data, status: http.statusCode) }
        return try JSONDecoder().decode(LiveCatalog.self, from: data)
    }

    /// Asks the server to build the venue's offline package now.
    func preparePackage(venue: String) async throws -> PreparedPackage {
        var request = URLRequest(url: baseURL.appending(path: "live/venues/\(venue)/package/prepare"))
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        do {
            return try JSONDecoder().decode(PreparedPackage.self, from: try await send(request))
        } catch let failure as AdminError {
            throw Self.packageError(failure)
        }
    }

    private static func packageError(_ failure: AdminError) -> AdminError {
        let message: String
        switch failure.code {
        case "OFFLINE_PACKAGES_DISABLED":
            message = "Offline downloads are switched off on the server (LIVE_CAMERA_OFFLINE_PACKAGES)."
        case "PACKAGE_UNAVAILABLE":
            message = "The server could not build this venue's package (\(failure.errorDescription ?? "unknown reason"))."
        case "READ_ONLY", "HTTP_404", "NOT_FOUND":
            message = "The server does not have this feature yet. Deploy the latest server code first."
        case "REFERENCES_EXPIRED", "REFERENCES_CHANGED":
            message = "The venue's references just changed. Try again in a moment."
        default:
            return failure
        }
        return .server(code: failure.code ?? "", message: message, status: failure.status ?? 0)
    }

    func recognize(venue: String, referenceVersion: String, jpeg: Data) async throws -> LiveResult {
        var components = URLComponents(url: baseURL.appending(path: "live/recognize"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "location_id", value: venue),
                                 URLQueryItem(name: "reference_version", value: referenceVersion)]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.httpBody = jpeg
        request.timeoutInterval = 8
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AdminError.badResponse }
        guard http.statusCode == 200 else { throw Self.error(data, status: http.statusCode) }
        return try JSONDecoder().decode(LiveResult.self, from: data)
    }
}

struct MultipartForm {
    let boundary = "VisitAdvisor-\(UUID().uuidString)"
    private(set) var body = Data()
    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    mutating func add(field name: String, _ value: String) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
    }

    mutating func add(file name: String, filename: String, type: String, data: Data) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: \(type)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n".utf8))
    }

    var finished: Data { body + Data("--\(boundary)--\r\n".utf8) }
}
