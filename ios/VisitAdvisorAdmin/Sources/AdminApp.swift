import SwiftUI
import UIKit
import Vision

@main
struct VisitAdvisorAdminApp: App {
    @StateObject private var session = AdminSession()

    var body: some Scene {
        WindowGroup {
            Group {
                if let api = session.api {
                    NavigationStack { VenuesView(api: api) }
                } else {
                    UnlockView()
                }
            }
            .environmentObject(session)
        }
    }
}

/// Holds the unlocked API client. The token is checked against the server
/// before it is kept.
@MainActor
final class AdminSession: ObservableObject {
    @Published private(set) var api: AdminAPI?
    @Published var error: String?
    @Published var checking = false

    init() {
        if let token = TokenStore.load() { api = AdminAPI(baseURL: AdminAPI.configuredBaseURL, token: token) }
    }

    func unlock(_ token: String) async {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        checking = true
        defer { checking = false }
        let candidate = AdminAPI(baseURL: AdminAPI.configuredBaseURL, token: token)
        do {
            _ = try await candidate.venues()
            TokenStore.save(token)
            error = nil
            api = candidate
        } catch {
            self.error = error.localizedDescription
        }
    }

    func lock() {
        TokenStore.clear()
        api = nil
    }
}

struct UnlockView: View {
    @EnvironmentObject private var session: AdminSession
    @State private var token = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Admin token", text: $token)
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button {
                        Task { await session.unlock(token) }
                    } label: {
                        HStack { Text("Unlock library"); if session.checking { Spacer(); ProgressView() } }
                    }
                    .disabled(token.isEmpty || session.checking)
                } footer: {
                    Text("Stored only in this iPhone's Keychain. Server: \(AdminAPI.configuredBaseURL.host() ?? "")")
                }
                if let error = session.error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("VisitAdvisor Admin")
        }
    }
}

// MARK: - Venues and objects

/// Deleting a venue: the admin retypes its name and gives their own name,
/// which the server records with the date (see "Deleted venues").
struct DeleteVenueView: View {
    let api: AdminAPI
    let venue: AdminVenue
    let deleted: () -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("admin.name") private var adminName = ""
    @State private var typed = ""
    @State private var working = false
    @State private var error: String?

    private var nameMatches: Bool { typed.trimmingCharacters(in: .whitespaces) == venue.name.trimmingCharacters(in: .whitespaces) }
    private var canDelete: Bool { nameMatches && !adminName.trimmingCharacters(in: .whitespaces).isEmpty && !working }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("“\(venue.name)” and all its objects will disappear from the admin app, the visitor app and offline downloads. Phones that already downloaded it stop getting updates.")
                    Text("The data is kept on the server and the deletion is recorded with your name, so it can be restored.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    TextField(venue.name, text: $typed)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Type the venue name to confirm")
                } footer: {
                    if !typed.isEmpty && !nameMatches { Text("The name does not match.").foregroundStyle(.red) }
                }
                Section("Your name") {
                    TextField("Name of the admin deleting", text: $adminName)
                        .textContentType(.name)
                }
                if let error { Text(error).foregroundStyle(.red) }
                Section {
                    Button(role: .destructive) { Task { await delete() } } label: {
                        if working { ProgressView() } else { Text("Delete venue").frame(maxWidth: .infinity) }
                    }
                    .disabled(!canDelete)
                }
            }
            .navigationTitle("Delete venue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    private func delete() async {
        working = true
        defer { working = false }
        do {
            try await api.deleteVenue(venue: venue.id,
                                      confirmName: typed.trimmingCharacters(in: .whitespaces),
                                      deletedBy: adminName.trimmingCharacters(in: .whitespaces))
            deleted()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// History of deleted venues: who deleted which venue and when.
struct VenueDeletionsView: View {
    let api: AdminAPI
    @State private var records: [VenueDeletionRecord] = []
    @State private var error: String?
    @State private var loaded = false

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            if loaded && records.isEmpty && error == nil { Text("No venues have been deleted.").foregroundStyle(.secondary) }
            ForEach(records) { record in
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.name).font(.headline)
                    Text("Deleted by \(record.deletedBy)").font(.subheadline)
                    HStack {
                        if let date = record.deletedDate { Text(date, format: .dateTime.day().month().year().hour().minute()) }
                        Text("· \(record.objectCount) objects")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Deleted venues")
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do { records = try await api.venueDeletions(); error = nil } catch { self.error = error.localizedDescription }
        loaded = true
    }
}

/// Change a venue's name and city. Objects, photos and recognition stay.
struct RenameVenueView: View {
    let api: AdminAPI
    let venue: AdminVenue
    let renamed: (AdminVenue) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var city = ""
    @State private var saving = false
    @State private var error: String?

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Venue name", text: $name)
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                    TextField("City (optional)", text: $city)
                        .textInputAutocapitalization(.words)
                } footer: {
                    Text("Only the name changes: objects, photos and recognition stay. Visitors see the new name with the venue's next download.")
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Rename venue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") { Task { await save() } }
                        .disabled(cleanName.isEmpty || saving)
                }
            }
            .onAppear {
                name = venue.name
                city = venue.city ?? ""
            }
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            let result = try await api.renameVenue(venue: venue.id, name: cleanName,
                                                    city: city.trimmingCharacters(in: .whitespacesAndNewlines))
            renamed(result)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct VenuesView: View {
    let api: AdminAPI
    @EnvironmentObject private var session: AdminSession
    @State private var venues: [AdminVenue] = []
    @State private var error: String?
    @State private var deleting: AdminVenue?
    @State private var renaming: AdminVenue?

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            ForEach(venues) { venue in
                NavigationLink(value: venue) {
                    VStack(alignment: .leading) {
                        Text(venue.name).font(.headline)
                        if let city = venue.city, !city.isEmpty { Text(city).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button("Delete", role: .destructive) { deleting = venue }
                }
                .contextMenu {
                    Button("Rename venue…", systemImage: "pencil") { renaming = venue }
                    Button("Delete venue…", systemImage: "trash", role: .destructive) { deleting = venue }
                }
            }
            Section {
                NavigationLink { VenueDeletionsView(api: api) } label: {
                    Label("Deleted venues", systemImage: "clock.arrow.circlepath")
                }
            }
        }
        .sheet(item: $deleting) { venue in
            DeleteVenueView(api: api, venue: venue) { Task { await load() } }
        }
        .sheet(item: $renaming) { venue in
            RenameVenueView(api: api, venue: venue) { _ in Task { await load() } }
        }
        .onAppear { Task { await load() } }  // picks up a rename made inside the venue
        .navigationTitle("Venues")
        .navigationDestination(for: AdminVenue.self) { ObjectsView(api: api, venue: $0) }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                NavigationLink { NarratorSettingsView() } label: { Label("Narrator", systemImage: "speaker.wave.2") }
            }
            ToolbarItem(placement: .topBarTrailing) { Button("Lock") { session.lock() } }
        }
        .refreshable { await load() }
    }

    private func load() async {
        do { venues = try await api.venues(); error = nil } catch { self.error = error.localizedDescription }
    }
}

struct ObjectsView: View {
    let api: AdminAPI
    let venue: AdminVenue
    @State private var title: String?
    @State private var renamingVenue = false
    @State private var objects: [AdminObjectRow] = []
    @State private var error: String?
    @State private var creating = false
    @State private var showGaps = false
    @State private var deleting: AdminObjectRow?
    @State private var preparing = false
    @State private var package: PreparedPackage?
    @State private var packageError: String?
    @State private var deletingVenue = false
    @State private var editingTopics = false
    @State private var venueDeleted = false
    @Environment(\.dismiss) private var dismiss

    private var shown: [AdminObjectRow] { showGaps ? objects.filter(\.needsPhotos) : objects }

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            Section {
                Button {
                    Task { await preparePackage() }
                } label: {
                    HStack {
                        Label("Prepare venue for download", systemImage: "arrow.down.app")
                        if preparing { Spacer(); ProgressView() }
                    }
                }
                .disabled(preparing)
                if let package {
                    Label("Ready: \(package.exhibitCount) objects, \(package.viewCount) photos, \(ByteCountFormatter.string(fromByteCount: Int64(package.totalBytes), countStyle: .file))",
                          systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(.green)
                    Text("Version \(package.packageVersion.prefix(12)). Visitors get it the next time they open this venue.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if let packageError {
                    Label(packageError, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
            } header: {
                Text("Offline download")
            } footer: {
                Text("Builds the visitor app's download from the current photos. Run it after adding or changing photos.")
            }
            Toggle("Only objects needing photos", isOn: $showGaps)
            ForEach(shown) { object in
                HStack {
                    NavigationLink(value: object) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(object.name).font(.headline)
                                    .foregroundStyle(object.isDisabled ? .secondary : .primary)
                                HStack(spacing: 6) {
                                    Text(object.type.capitalized)
                                    if object.isDisabled { Text("· Disabled").foregroundStyle(.orange) }
                                }
                                .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            PhotoProgress(row: object)
                        }
                    }
                    Menu {
                        Button(object.isDisabled ? "Enable for recognition" : "Disable for recognition",
                               systemImage: object.isDisabled ? "eye" : "eye.slash") {
                            Task { await setEnabled(object, enabled: object.isDisabled) }
                        }
                        Button("Delete object…", systemImage: "trash", role: .destructive) { deleting = object }
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.title3)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Actions for \(object.name)")
                }
                .swipeActions {
                    Button("Delete", role: .destructive) { deleting = object }
                    Button(object.isDisabled ? "Enable" : "Disable") {
                        Task { await setEnabled(object, enabled: object.isDisabled) }
                    }
                    .tint(.orange)
                }
            }
        }
        .navigationTitle(title ?? venue.name)
        .navigationDestination(for: AdminObjectRow.self) { ObjectDetailView(api: api, venue: venue, objectID: $0.id) }
        .toolbar {
            Button { creating = true } label: { Image(systemName: "plus") }
            NavigationLink { ScoreTestView(api: api, venue: venue, focusObjectID: nil) } label: { Image(systemName: "scope") }
            Menu {
                Button("Rename venue…", systemImage: "pencil") { renamingVenue = true }
                Button("Content topics…", systemImage: "list.number") { editingTopics = true }
                Button("Delete venue…", systemImage: "trash", role: .destructive) { deletingVenue = true }
            } label: { Image(systemName: "ellipsis.circle") }
        }
        .navigationDestination(isPresented: $editingTopics) { VenueTopicsView(api: api, venue: venue) }
        .sheet(isPresented: $deletingVenue, onDismiss: { if venueDeleted { dismiss() } }) {
            DeleteVenueView(api: api, venue: venue) { venueDeleted = true }  // then back to the venue list
        }
        .sheet(isPresented: $renamingVenue) {
            RenameVenueView(api: api, venue: AdminVenue(id: venue.id, name: title ?? venue.name, city: venue.city)) { renamed in
                title = renamed.name
            }
        }
        .sheet(isPresented: $creating, onDismiss: { Task { await load() } }) {
            NewObjectView(api: api, venue: venue)
        }
        .confirmationDialog("Delete \(deleting?.name ?? "this object") and all its photos? This cannot be undone.",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Delete permanently", role: .destructive) {
                if let object = deleting { Task { await delete(object) } }
            }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do { objects = try await api.objects(venue: venue.id); error = nil } catch { self.error = error.localizedDescription }
    }

    private func setEnabled(_ object: AdminObjectRow, enabled: Bool) async {
        do { try await api.setObjectEnabled(venue: venue.id, object: object.id, enabled: enabled); await load() }
        catch { self.error = error.localizedDescription }
    }

    private func delete(_ object: AdminObjectRow) async {
        deleting = nil
        do { try await api.deleteObject(venue: venue.id, object: object.id); await load() }
        catch { self.error = error.localizedDescription }
    }

    private func preparePackage() async {
        preparing = true
        defer { preparing = false }
        do {
            package = try await api.preparePackage(venue: venue.id)
            packageError = nil
        } catch {
            package = nil
            packageError = error.localizedDescription
        }
    }
}

struct PhotoProgress: View {
    let row: AdminObjectRow
    var body: some View {
        let have = row.prepared + row.pending
        Text("\(have)/\(row.target)")
            .font(.caption.monospacedDigit())
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(row.needsPhotos ? Color.orange.opacity(0.2) : Color.green.opacity(0.2), in: Capsule())
            .accessibilityLabel("\(have) of \(row.target) photos")
    }
}

struct NewObjectView: View {
    let api: AdminAPI
    let venue: AdminVenue
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var type = "artifact"
    @State private var creator = ""
    @State private var year = ""
    @State private var description = ""
    @State private var saving = false
    @State private var error: String?
    @State private var created: CreatedObject?
    @AppStorage("admin.newObjectAI") private var writeWithAI = true

    // The label: photographed, read on the phone, structured by the server's AI.
    @State private var takingLabel = false
    @State private var labelImage: UIImage?
    @State private var labelText = ""
    @State private var readingLabel = false
    @State private var labelNote: String?
    /// Fields filled from the label, shown with "from label – check".
    @State private var fromLabel: Set<String> = []

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let labelImage {
                        HStack(alignment: .top, spacing: 12) {
                            Image(uiImage: labelImage).resizable().scaledToFill()
                                .frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 8))
                            VStack(alignment: .leading, spacing: 4) {
                                if readingLabel {
                                    HStack { ProgressView(); Text("Reading the label…").font(.caption) }
                                } else if let labelNote {
                                    Text(labelNote).font(.caption).foregroundStyle(.secondary)
                                }
                                if !labelText.isEmpty {
                                    Text(labelText).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
                                }
                            }
                        }
                    }
                    Button {
                        takingLabel = true
                    } label: {
                        Label(labelImage == nil ? "Photograph the label" : "Photograph the label again",
                              systemImage: "text.viewfinder")
                    }
                    .disabled(readingLabel)
                } header: {
                    Text("Label")
                } footer: {
                    Text("Start here: the name, maker, year and type are filled in from the label. Check them before saving.")
                }
                Section {
                    field("Name", text: $name, key: "name")
                    if name.isEmpty {
                        Button("Name unknown – fill in later") { name = "Unnamed object" }
                            .font(.caption)
                    }
                    KindPicker(type: $type)
                    if fromLabel.contains("type") { checkNote }
                    field("Creator", text: $creator, key: "creator")
                    field("Year or period", text: $year, key: "year")
                    field("Short description (your own notes)", text: $description, key: "description", long: true)
                } footer: {
                    Text(ObjectKind.of(type).help + (name == "Unnamed object" ? " Without a name, AI suggests one from the photos on the object page." : ""))
                }
                Section {
                    Toggle(isOn: $writeWithAI) { Label("Write content with AI", systemImage: "sparkles") }
                } footer: {
                    Text("After the photos, AI uses the label, finds web pages about this object and drafts the visitor text. You approve it on the object page.")
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("New object")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create & photograph") { Task { await create() } }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || saving || readingLabel)
                }
            }
            .fullScreenCover(isPresented: $takingLabel) {
                LabelCamera { image in
                    takingLabel = false
                    if let image { Task { await read(image) } }
                }
                .ignoresSafeArea()
            }
            .navigationDestination(item: $created) { object in
                CaptureView(api: api, venue: venue, objectID: object.id, objectType: object.type,
                            sourceID: object.sourceIDs.last) {
                    if writeWithAI {
                        // After the photos, so the AI can read the label too. Runs on
                        // the server; the object page shows progress and the result.
                        let api = api, venueID = venue.id, objectID = object.id
                        Task.detached { _ = try? await api.writeWithAI(venue: venueID, object: objectID) }
                    }
                    dismiss()
                }
            }
        }
    }

    private var checkNote: some View {
        Text("from label – check").font(.caption2).foregroundStyle(.orange)
    }

    @ViewBuilder private func field(_ title: String, text: Binding<String>, key: String, long: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if long {
                TextField(title, text: text, axis: .vertical).lineLimit(3...6)
            } else {
                TextField(title, text: text)
            }
            if fromLabel.contains(key) { checkNote }
        }
        .onChange(of: text.wrappedValue) { _ = fromLabel.remove(key) }
    }

    /// Reads the label on the phone (Apple Vision, offline), then asks the server
    /// to turn the text into fields. Fields already typed by staff are kept.
    private func read(_ image: UIImage) async {
        labelImage = image
        readingLabel = true
        labelNote = nil
        defer { readingLabel = false }
        let text = await Task.detached(priority: .userInitiated) { LabelText.recognize(in: image) }.value
        labelText = text
        guard !text.isEmpty else {
            labelNote = "No text found. Try again closer, or fill in the fields."
            return
        }
        do {
            let found = try await api.readLabel(venue: venue.id, text: text)
            var filled: Set<String> = []
            func fill(_ value: String?, _ target: inout String, _ key: String) {
                guard let value, !value.isEmpty, target.isEmpty || fromLabel.contains(key) || target == "Unnamed object" else { return }
                target = value
                filled.insert(key)
            }
            fill(found.name, &name, "name")
            fill(found.creator, &creator, "creator")
            fill(found.year, &year, "year")
            fill(found.description, &description, "description")
            let exact = found.type.lowercased()
            if ObjectKind.allCases.contains(where: { $0.types.contains(exact) }), exact != "other" {
                type = exact
                filled.insert("type")
            }
            // Set after filling: editing a field afterwards clears its note.
            DispatchQueue.main.async { fromLabel = filled }
            labelNote = found.confidence == "low" ? "Unsure reading – check every field." : "Filled from the label – check before saving."
        } catch {
            // The server's AI couldn't help: fill what a simple reading finds.
            let guess = LabelText.guess(text)
            var filled: Set<String> = []
            func fill(_ value: String?, _ target: inout String, _ key: String) {
                guard let value, !value.isEmpty, target.isEmpty || target == "Unnamed object" else { return }
                target = value
                filled.insert(key)
            }
            fill(guess.name, &name, "name")
            fill(guess.creator, &creator, "creator")
            fill(guess.year, &year, "year")
            DispatchQueue.main.async { fromLabel = filled }
            let reason = (error as? AdminError)?.code.map { " (\($0))" } ?? ""
            labelNote = filled.isEmpty
                ? "Couldn't read the details\(reason). Fill in the fields."
                : "Simple reading – the AI wasn't available\(reason). Check every field."
        }
    }

    private func create() async {
        saving = true
        defer { saving = false }
        do {
            let object = try await api.createObject(venue: venue.id, name: name.trimmingCharacters(in: .whitespaces), type: type,
                                                    creator: creator.trimmingCharacters(in: .whitespaces),
                                                    year: year.trimmingCharacters(in: .whitespaces),
                                                    description: description.trimmingCharacters(in: .whitespaces))
            if let labelImage, let jpeg = labelImage.jpegData(compressionQuality: 0.8) {
                // Kept for the label text; never used as a recognition photo.
                try? await api.saveLabel(venue: venue.id, object: object.id, jpeg: jpeg, text: labelText)
            }
            created = object
        } catch { self.error = error.localizedDescription }
    }
}

/// On-device text recognition for labels (Apple Vision, offline).
enum LabelText {
    static func recognize(in image: UIImage) -> String {
        guard let cgImage = image.cgImage else { return "" }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["en-US", "nl-NL", "de-DE", "fr-FR"]
        let orientation = CGImagePropertyOrientation(image.imageOrientation)
        do { try VNImageRequestHandler(cgImage: cgImage, orientation: orientation).perform([request]) } catch { return "" }
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    /// Simple reading used when the server can't: a "by …" line is the maker,
    /// a line with a year is the date, the first other line is the name.
    static func guess(_ text: String) -> (name: String?, creator: String?, year: String?) {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var name: String?, creator: String?, year: String?
        let makerPrefixes = ["by ", "door ", "von ", "par ", "artist: ", "maker: "]
        let yearPattern = #/(c\.\s?|ca\.\s?|circa\s)?\b(1[0-9]{3}|20[0-9]{2})(\s?[–-]\s?(1[0-9]{3}|20[0-9]{2}))?\b|\b[0-9]{1,2}(st|nd|rd|th)\s+century\b/#
            .ignoresCase()
        for line in lines {
            let lower = line.lowercased()
            if creator == nil, let prefix = makerPrefixes.first(where: { lower.hasPrefix($0) }) {
                creator = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if year == nil, let match = line.firstMatch(of: yearPattern) {
                    year = String(line[match.range])
                    creator = creator?.replacingOccurrences(of: year!, with: "").trimmingCharacters(in: CharacterSet(charactersIn: " ,()"))
                }
                continue
            }
            if year == nil, let match = line.firstMatch(of: yearPattern) {
                year = String(line[match.range])
                let rest = line.replacingOccurrences(of: year!, with: "").trimmingCharacters(in: CharacterSet(charactersIn: " ,()"))
                if rest.count < 3 { continue }
            }
            let letters = line.filter(\.isLetter).count
            if name == nil, letters >= 2, letters * 2 >= line.count { name = line }
        }
        return (name, creator?.isEmpty == true ? nil : creator, year)
    }
}

extension CGImagePropertyOrientation {
    init(_ orientation: UIImage.Orientation) {
        switch orientation {
        case .up: self = .up
        case .down: self = .down
        case .left: self = .left
        case .right: self = .right
        case .upMirrored: self = .upMirrored
        case .downMirrored: self = .downMirrored
        case .leftMirrored: self = .leftMirrored
        case .rightMirrored: self = .rightMirrored
        @unknown default: self = .up
        }
    }
}

/// The system camera for one label photo.
struct LabelCamera: UIViewControllerRepresentable {
    let done: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let done: (UIImage?) -> Void
        init(done: @escaping (UIImage?) -> Void) { self.done = done }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            done(info[.originalImage] as? UIImage)
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { done(nil) }
    }
}

extension CreatedObject: Hashable, Identifiable {
    static func == (a: CreatedObject, b: CreatedObject) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

// MARK: - Object detail

struct ObjectDetailView: View {
    let api: AdminAPI
    let venue: AdminVenue
    let objectID: String
    @Environment(\.dismiss) private var dismiss
    @State private var detail: AdminObjectDetail?
    @State private var error: String?
    @State private var capturing = false
    @State private var confirmDelete = false
    @State private var working = false
    @State private var deletingPhoto: AdminPhoto?
    @State private var content: ContentState?
    @StateObject private var guide = AdminGuidePlayer()

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            if let detail {
                Section {
                    Toggle("Used for recognition", isOn: Binding(
                        get: { !detail.isDisabled },
                        set: { enabled in Task { await setObjectEnabled(enabled) } }))
                }
                ObjectDetailsFields(api: api, venueID: venue.id, detail: detail) { Task { await load() } }
                    .id("\(detail.id)|\(detail.name)|\(detail.creator ?? "")|\(detail.year ?? "")")
                Section {
                    Button {
                        guide.toggle(api: api, venueID: venue.id, venueName: venue.name, detail: detail)
                    } label: {
                        HStack {
                            Label(guide.isActive ? "Stop" : "Listen as a visitor",
                                  systemImage: guide.isActive ? "stop.fill" : "speaker.wave.2")
                            if guide.isLoading { Spacer(); ProgressView() }
                        }
                    }
                    if let problem = guide.problem { Text(problem).font(.caption).foregroundStyle(.orange) }
                    LabeledContent("Photos", value: "\(detail.prepared) ready, \(detail.pending) waiting · target \(detail.target)")
                    if detail.pending > 0 {
                        Button("Prepare waiting photos for recognition") { Task { await prepare() } }.disabled(working)
                    }
                    if detail.stale { Text("Details changed since the last preparation.").font(.caption).foregroundStyle(.orange) }
                }
                Section {
                    if detail.photos.isEmpty { Text("No photos yet.").foregroundStyle(.secondary) }
                    ForEach(detail.photos) { photo in
                        SavedPhotoRow(api: api, venueID: venue.id, objectID: objectID, photo: photo,
                                      toggle: { Task { await setPhotoEnabled(photo, enabled: photo.isDisabled) } },
                                      delete: { deletingPhoto = photo },
                                      confirmAngle: { confirmed in Task { await confirmAngle(photo, confirmed) } })
                    }
                } header: {
                    Text("Saved photos")
                } footer: {
                    if let warning = angleWarning(detail) {
                        Text(warning).foregroundStyle(.orange)
                    }
                }
                ObjectContentSections(api: api, venueID: venue.id, objectID: objectID, state: $content) { found in
                    Task { await useDetails(found) }
                }
                Section {
                    Button { capturing = true } label: { Label("Add photos", systemImage: "camera") }
                    NavigationLink {
                        ScoreTestView(api: api, venue: venue, focusObjectID: objectID)
                    } label: { Label("Test recognition score", systemImage: "scope") }
                }
                Section {
                    Button("Delete object", role: .destructive) { confirmDelete = true }
                }
            } else if error == nil {
                ProgressView()
            }
        }
        .navigationTitle(detail?.name ?? "Object")
        .overlay { if working { ProgressView("Working…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) } }
        .fullScreenCover(isPresented: $capturing, onDismiss: { Task { await load() } }) {
            if let detail {
                NavigationStack {
                    CaptureView(api: api, venue: venue, objectID: objectID, objectType: detail.type,
                                sourceID: detail.sources.last?.id,
                                existing: detail.prepared + detail.pending) { capturing = false }
                }
            }
        }
        .confirmationDialog("Delete \(detail?.name ?? "this object") and all its photos? This cannot be undone.",
                            isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete permanently", role: .destructive) { Task { await deleteObject() } }
        }
        .onDisappear { guide.stop() }
        .confirmationDialog("Delete this photo? It is also removed from recognition. This cannot be undone.",
                            isPresented: Binding(get: { deletingPhoto != nil }, set: { if !$0 { deletingPhoto = nil } }),
                            titleVisibility: .visible) {
            Button("Delete photo", role: .destructive) {
                if let photo = deletingPhoto { Task { await deletePhoto(photo) } }
            }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    /// The photo reading's title, maker and date fill only details that are
    /// empty, or a name still "Unnamed object"; staff wording is never replaced.
    private func useDetails(_ found: ContentState.Identification.Result) async {
        guard let detail else { return }
        let unnamed = detail.name.lowercased().hasPrefix("unnamed object")
        let name = unnamed ? (found.title ?? detail.name) : detail.name
        let creator = (detail.creator ?? "").isEmpty ? (found.maker ?? "") : detail.creator ?? ""
        let year = (detail.year ?? "").isEmpty ? (found.date ?? "") : detail.year ?? ""
        do {
            try await api.editObject(venue: venue.id, object: objectID, name: name, type: detail.type,
                                     description: detail.description ?? "", creator: creator, year: year)
            await load()
        } catch { self.error = error.localizedDescription }
    }

    private func load() async {
        do { detail = try await api.detail(venue: venue.id, object: objectID); error = nil } catch { self.error = error.localizedDescription }
        // Content is optional (older servers): failures leave the section empty.
        content = try? await api.content(venue: venue.id, object: objectID)
    }

    private func setObjectEnabled(_ enabled: Bool) async {
        do { try await api.setObjectEnabled(venue: venue.id, object: objectID, enabled: enabled); await load() }
        catch { self.error = error.localizedDescription }
    }

    /// 3D objects: visitors' phones suggest them only with two confirmed,
    /// different angles (2D artworks only need one photo).
    private func angleWarning(_ detail: AdminObjectDetail) -> String? {
        guard !ObjectKind.flat.types.contains(detail.type.lowercased()) else { return nil }
        let photos = detail.photos.filter { !$0.isDisabled }
        let angles = Set(photos.compactMap { $0.countedAngle?.lowercased() })
        guard angles.count < 2, !photos.isEmpty else { return nil }
        return "Visitors' phones won't suggest this 3D object yet: it needs at least two photos with confirmed, different angles (\(angles.count) now). Tap “Confirm: taken from …” on photos that really show that side."
    }

    private func confirmAngle(_ photo: AdminPhoto, _ confirmed: Bool) async {
        working = true
        defer { working = false }
        do {
            try await api.confirmAngle(venue: venue.id, object: objectID, photo: photo.id, confirmed: confirmed)
            await load()
        } catch { self.error = error.localizedDescription }
    }

    private func setPhotoEnabled(_ photo: AdminPhoto, enabled: Bool) async {
        do { try await api.setPhotoEnabled(venue: venue.id, object: objectID, photo: photo.id, enabled: enabled); await load() }
        catch { self.error = error.localizedDescription }
    }

    private func prepare() async {
        working = true
        defer { working = false }
        do { try await api.save(venue: venue.id, object: objectID); await load() } catch { self.error = error.localizedDescription }
    }

    private func deletePhoto(_ photo: AdminPhoto) async {
        deletingPhoto = nil
        do { try await api.deletePhoto(venue: venue.id, object: objectID, photo: photo.id); await load() }
        catch { self.error = error.localizedDescription }
    }

    private func deleteObject() async {
        working = true
        defer { working = false }
        do { try await api.deleteObject(venue: venue.id, object: objectID); dismiss() } catch { self.error = error.localizedDescription }
    }
}

struct SavedPhotoRow: View {
    let api: AdminAPI
    let venueID: String
    let objectID: String
    let photo: AdminPhoto
    var toggle: () -> Void = {}
    var delete: () -> Void = {}
    var confirmAngle: (Bool) -> Void = { _ in }
    @State private var image: UIImage?
    @State private var mask: UIImage?
    @State private var showMask = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Color(.secondarySystemBackground)
                if let shown = showMask ? mask : image { Image(uiImage: shown).resizable().scaledToFit() }
            }
            .frame(width: 96, height: 96)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .opacity(photo.isDisabled ? 0.4 : 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(photo.viewpoint ?? "Unlabelled").font(.subheadline)
                if photo.hasRequestedAngle {
                    if photo.countedAngle != nil {
                        Label("Angle confirmed", systemImage: "checkmark.seal.fill")
                            .font(.caption).foregroundStyle(.green)
                    } else {
                        Button { confirmAngle(true) } label: {
                            Label("Confirm: taken from \(photo.viewpoint ?? "this angle")", systemImage: "checkmark.seal")
                        }
                        .font(.caption).buttonStyle(.borderless)
                        .disabled(photo.isDisabled)
                    }
                }
                Text(photo.isDisabled ? "Disabled — not used for recognition" : photo.preparationLabel).font(.caption)
                    .foregroundStyle(photo.isDisabled ? .orange : photo.hasMask ? .blue : .secondary)
                if photo.hasMask {
                    Button(showMask ? "Show photo" : "Show mask") {
                        showMask.toggle()
                        if showMask && mask == nil { Task { await loadMask() } }
                    }
                    .font(.caption).buttonStyle(.borderless)
                }
                HStack(spacing: 8) {
                    Button(photo.isDisabled ? "Enable" : "Disable", action: toggle)
                    Button("Delete", role: .destructive, action: delete)
                }
                .font(.caption).buttonStyle(.bordered).controlSize(.small)
            }
        }
        .task {
            if let data = try? await api.photoData(venue: venueID, object: objectID, photo: photo.id) { image = UIImage(data: data) }
        }
    }

    private func loadMask() async {
        if let data = try? await api.photoData(venue: venueID, object: objectID, photo: photo.id, mask: true) { mask = UIImage(data: data) }
    }
}

/// The two ways recognition treats an object (server: planar or multiview).
/// Staff only choose the kind; the exact type ("drawing", "sculpture") comes
/// from the label reading or defaults, and is what visitors see.
enum ObjectKind: String, CaseIterable, Identifiable {
    case flat, object3D
    var id: String { rawValue }

    var title: String {
        switch self {
        case .flat: "2D artwork"
        case .object3D: "3D object"
        }
    }

    /// Exact types that belong to the kind (the label reading may name one).
    var types: [String] {
        switch self {
        case .flat: ["painting", "drawing", "print", "photograph"]
        case .object3D: ["sculpture", "artifact", "other"]
        }
    }

    var defaultType: String { self == .flat ? "painting" : "artifact" }

    /// The kind a type belongs to; anything else (also old room/building) is 3D.
    static func of(_ type: String) -> ObjectKind { isPlanar(type) ? .flat : .object3D }

    var help: String {
        switch self {
        case .flat: "Paintings, drawings, prints, photos. 3 photos: straight on and at 45° each side."
        case .object3D: "Statues, objects, rooms, anything else. 4 photos: front, 45° each side and back."
        }
    }
}

/// 2D / 3D switch over an object's type string. Switching kind sets that
/// kind's default type; a more exact type of the same kind is kept.
struct KindPicker: View {
    @Binding var type: String

    var body: some View {
        Picker("Kind", selection: Binding(get: { ObjectKind.of(type) }, set: { kind in
            if ObjectKind.of(type) != kind { type = kind.defaultType }
        })) {
            ForEach(ObjectKind.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
    }
}
