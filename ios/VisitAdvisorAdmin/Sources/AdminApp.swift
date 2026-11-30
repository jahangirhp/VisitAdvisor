import SwiftUI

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

struct VenuesView: View {
    let api: AdminAPI
    @EnvironmentObject private var session: AdminSession
    @State private var venues: [AdminVenue] = []
    @State private var error: String?
    @State private var deleting: AdminVenue?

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
        .navigationTitle("Venues")
        .navigationDestination(for: AdminVenue.self) { ObjectsView(api: api, venue: $0) }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                NavigationLink { AdminVoiceSettingsView() } label: { Label("Narrator voice", systemImage: "speaker.wave.2") }
            }
            ToolbarItem(placement: .topBarTrailing) { Button("Lock") { session.lock() } }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do { venues = try await api.venues(); error = nil } catch { self.error = error.localizedDescription }
    }
}

struct ObjectsView: View {
    let api: AdminAPI
    let venue: AdminVenue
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
        .navigationTitle(venue.name)
        .navigationDestination(for: AdminObjectRow.self) { ObjectDetailView(api: api, venue: venue, objectID: $0.id) }
        .toolbar {
            Button { creating = true } label: { Image(systemName: "plus") }
            NavigationLink { ScoreTestView(api: api, venue: venue, focusObjectID: nil) } label: { Image(systemName: "scope") }
            Menu {
                Button("Content topics…", systemImage: "list.number") { editingTopics = true }
                Button("Delete venue…", systemImage: "trash", role: .destructive) { deletingVenue = true }
            } label: { Image(systemName: "ellipsis.circle") }
        }
        .navigationDestination(isPresented: $editingTopics) { VenueTopicsView(api: api, venue: venue) }
        .sheet(isPresented: $deletingVenue, onDismiss: { if venueDeleted { dismiss() } }) {
            DeleteVenueView(api: api, venue: venue) { venueDeleted = true }  // then back to the venue list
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
    @State private var type = "sculpture"
    @State private var year = ""
    @State private var description = ""
    @State private var saving = false
    @State private var error: String?
    @State private var created: CreatedObject?
    @AppStorage("admin.newObjectAI") private var writeWithAI = true

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                Section {
                    Picker("Type", selection: $type) {
                        ForEach(ObjectKind.allCases) { kind in
                            Section(kind.title) {
                                ForEach(kind.types, id: \.value) { Text($0.label).tag($0.value) }
                            }
                        }
                    }
                } footer: {
                    Text(ObjectKind.of(type).help)
                }
                Section("Optional") {
                    TextField("Year or period", text: $year)
                    TextField("Short description (your own notes)", text: $description, axis: .vertical).lineLimit(3...6)
                }
                Section {
                    Toggle(isOn: $writeWithAI) { Label("Write content with AI", systemImage: "sparkles") }
                } footer: {
                    Text("After the photos, AI reads the label in the photo, finds web pages about this object and drafts the visitor text. You approve it on the object page.")
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("New object")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create & photograph") { Task { await create() } }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || saving)
                }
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

    private func create() async {
        saving = true
        defer { saving = false }
        do {
            created = try await api.createObject(venue: venue.id, name: name.trimmingCharacters(in: .whitespaces), type: type,
                                                 year: year.trimmingCharacters(in: .whitespaces),
                                                 description: description.trimmingCharacters(in: .whitespaces))
        } catch { self.error = error.localizedDescription }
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
    @State private var editing = false
    @State private var content: ContentState?
    @StateObject private var narrator = AdminNarrator()

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            if let detail {
                Section {
                    Toggle("Used for recognition", isOn: Binding(
                        get: { !detail.isDisabled },
                        set: { enabled in Task { await setObjectEnabled(enabled) } }))
                    LabeledContent("Type", value: detail.type.capitalized)
                    if let creator = detail.creator { LabeledContent("Creator", value: creator) }
                    if let year = detail.year { LabeledContent("Year", value: year) }
                    if let description = detail.description {
                        TextPreview(title: "Description", text: description)
                    }
                    HStack {
                        Button { editing = true } label: { Label("Edit", systemImage: "pencil") }
                        Spacer()
                        Button {
                            if narrator.speaking { narrator.stop() } else {
                                let draft = content?.narration
                                Task {
                                    await narrator.read(detail) {
                                        if let draft { return draft }
                                        return await api.story(venue: venue.id, object: objectID)
                                    }
                                }
                            }
                        } label: {
                            if narrator.preparing { ProgressView() } else {
                                Label(narrator.speaking ? "Stop" : "Listen",
                                      systemImage: narrator.speaking ? "stop.fill" : "speaker.wave.2")
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    LabeledContent("Photos", value: "\(detail.prepared) ready, \(detail.pending) waiting · target \(detail.target)")
                    if detail.pending > 0 {
                        Button("Prepare waiting photos for recognition") { Task { await prepare() } }.disabled(working)
                    }
                    if detail.stale { Text("Details changed since the last preparation.").font(.caption).foregroundStyle(.orange) }
                }
                Section("Saved photos") {
                    if detail.photos.isEmpty { Text("No photos yet.").foregroundStyle(.secondary) }
                    ForEach(detail.photos) { photo in
                        SavedPhotoRow(api: api, venueID: venue.id, objectID: objectID, photo: photo,
                                      toggle: { Task { await setPhotoEnabled(photo, enabled: photo.isDisabled) } },
                                      delete: { deletingPhoto = photo })
                    }
                }
                ObjectContentSections(api: api, venueID: venue.id, objectID: objectID, state: $content)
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
        .sheet(isPresented: $editing) {
            if let detail {
                EditObjectView(api: api, venueID: venue.id, detail: detail) { Task { await load() } }
            }
        }
        .onDisappear { narrator.stop() }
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

    private func load() async {
        do { detail = try await api.detail(venue: venue.id, object: objectID); error = nil } catch { self.error = error.localizedDescription }
        // Content is optional (older servers): failures leave the section empty.
        content = try? await api.content(venue: venue.id, object: objectID)
    }

    private func setObjectEnabled(_ enabled: Bool) async {
        do { try await api.setObjectEnabled(venue: venue.id, object: objectID, enabled: enabled); await load() }
        catch { self.error = error.localizedDescription }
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

/// The three ways recognition treats an object (server: planar, multiview,
/// scene); the exact type is still stored and shown to visitors.
enum ObjectKind: String, CaseIterable, Identifiable {
    case flat, object3D, scene
    var id: String { rawValue }

    var title: String {
        switch self {
        case .flat: "2D artwork"
        case .object3D: "3D object"
        case .scene: "Room / building"
        }
    }

    var types: [(value: String, label: String)] {
        switch self {
        case .flat: [("painting", "Painting"), ("drawing", "Drawing"), ("print", "Print"), ("photograph", "Photograph")]
        case .object3D: [("sculpture", "Sculpture / statue"), ("artifact", "Artifact / exhibit"), ("other", "Other object")]
        case .scene: [("room", "Room / interior"), ("building", "Building / architecture")]
        }
    }

    /// The kind a type belongs to.
    static func of(_ type: String) -> ObjectKind {
        allCases.first { kind in kind.types.contains { $0.value == type } } ?? .object3D
    }

    var help: String {
        switch self {
        case .flat: "Matched by its details. 3 photos: straight on and at 45° each side."
        case .object3D: "Matched from several angles. 4 photos: front, 45° each side and back."
        case .scene: "Matched as a whole view; the full photo is always used."
        }
    }
}
