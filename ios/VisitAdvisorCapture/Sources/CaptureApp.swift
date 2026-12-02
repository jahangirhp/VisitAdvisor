import AVFoundation
import ImageIO
import MWDATCore
import SwiftUI
import UIKit
import VisitAdvisorKit

/// VA Capture: films training clips of a venue's exhibits for the recognition
/// model. Pick a venue, point the phone or the glasses at an object, the app
/// recognises which object it is (offline, from the venue download), and each
/// clip is saved under that object's ID with its slot, device and time, then
/// uploaded to VisitAdvisor's private storage.
@main
struct VACaptureApp: App {
    @UIApplicationDelegateAdaptor(CaptureAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var glasses: GlassesLink
    @StateObject private var session = CaptureSession()
    @StateObject private var uploads = UploadQueue.shared

    init() {
        do { try Wearables.configure() } catch { NSLog("[VA Capture] Wearables.configure failed: \(error)") }
        _glasses = StateObject(wrappedValue: GlassesLink())
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let api = session.api {
                    VenuesScreen(api: api)
                } else {
                    UnlockScreen()
                }
            }
            .environmentObject(session)
            .environmentObject(glasses)
            .environmentObject(uploads)
            .onOpenURL { _ = glasses.handle(url: $0) }
            .task(id: session.api != nil) { if let api = session.api { uploads.start(api: api) } }
            .onChange(of: scenePhase) { _, phase in if phase == .active { uploads.kick() } }
        }
    }
}

// MARK: - Server

struct CaptureAPI: Sendable {
    let baseURL: URL
    let token: String

    static var configuredBaseURL: URL {
        (Bundle.main.object(forInfoDictionaryKey: "VisitAdvisorAPIBaseURL") as? String)
            .flatMap(URL.init(string:)) ?? URL(string: "https://visitadvisor-api-t4ckjib5aq-ez.a.run.app")!
    }

    struct Failure: LocalizedError {
        let code: String
        let message: String
        var errorDescription: String? { message }
    }

    struct VenueRow: Decodable, Identifiable, Hashable { let id: String; let name: String; let city: String? }
    struct ObjectRow: Decodable, Identifiable, Hashable {
        let id: String
        let name: String
        let type: String?
        let firstPhotoID: String?
        let creator: String?
        let year: String?
        enum CodingKeys: String, CodingKey {
            case id, name, type, creator, year
            case firstPhotoID = "first_photo_id"
        }
        /// "Maker · year", to tell similar objects apart.
        var subtitle: String? {
            let parts = [creator, year].compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }
    struct Inventory: Decodable { let objects: [ObjectRow] }
    struct Dataset: Codable { var agreement: Bool; var role: String }
    struct Clip: Decodable, Hashable {
        let clipID: String
        let kind: String?
        let objectID: String?
        let slot: String?
        let device: String?
        let status: String?
        enum CodingKeys: String, CodingKey {
            case kind, slot, device, status
            case clipID = "clip_id", objectID = "object_id"
        }
    }
    struct ClipList: Decodable { let clips: [Clip] }
    struct Started: Decodable {
        let clipID: String
        let uploadURL: URL
        enum CodingKeys: String, CodingKey { case clipID = "clip_id", uploadURL = "upload_url" }
    }

    private func url(_ path: String) -> URL {
        URL(string: baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/v1/admin/" + path)!
    }

    private func send(_ request: URLRequest) async throws -> Data {
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            struct Envelope: Decodable { struct Body: Decodable { let code: String; let message: String }; let error: Body? }
            if let body = (try? JSONDecoder().decode(Envelope.self, from: data))?.error {
                throw Failure(code: body.code, message: body.message)
            }
            throw Failure(code: "HTTP_\(status)", message: status == 404
                          ? "The server doesn't support this yet. Deploy the latest server code."
                          : "Server error \(status).")
        }
        return data
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await send(URLRequest(url: url(path))))
    }

    private func json<T: Decodable>(_ method: String, _ path: String, _ body: some Encodable) async throws -> T {
        var request = URLRequest(url: url(path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        request.httpBody = try encoder.encode(body)
        return try JSONDecoder().decode(T.self, from: try await send(request))
    }

    func venues() async throws -> [VenueRow] { try await get("venues") }
    func objects(venue: String) async throws -> [ObjectRow] {
        var all: [ObjectRow] = []
        while true {
            let page: Inventory = try await get("venues/\(venue)/objects?offset=\(all.count)&limit=50")
            all += page.objects
            if page.objects.count < 50 { return all }
        }
    }
    func dataset(venue: String) async throws -> Dataset { try await get("venues/\(venue)/dataset") }
    /// A reference photo, small (older servers ignore the size and send it whole).
    func photo(venue: String, object: String, photo: String) async throws -> Data {
        try await send(URLRequest(url: url("venues/\(venue)/objects/\(object)/photos/\(photo)?max_side=360")))
    }
    func setDataset(venue: String, _ dataset: Dataset) async throws -> Dataset {
        try await json("PUT", "venues/\(venue)/dataset", dataset)
    }
    func clips(venue: String) async throws -> [Clip] { (try await get("venues/\(venue)/clips") as ClipList).clips }
    func startClip(venue: String, _ clip: PendingClip.Metadata) async throws -> Started {
        try await json("POST", "venues/\(venue)/clips", clip)
    }
    func completeClip(_ clipID: String) async throws {
        var request = URLRequest(url: url("clips/\(clipID)/complete"))
        request.httpMethod = "POST"
        _ = try await send(request)
    }
}

enum CaptureTokenStore {
    private static let service = "com.steeltrace.visitadvisor.capture"
    private static let account = "admin-token"

    static func load() -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ token: String) {
        clear()
        SecItemAdd([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                    kSecAttrAccount as String: account, kSecValueData as String: Data(token.utf8),
                    kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly] as CFDictionary, nil)
    }

    static func clear() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                       kSecAttrAccount as String: account] as CFDictionary)
    }
}

@MainActor
final class CaptureSession: ObservableObject {
    @Published private(set) var api: CaptureAPI?
    @Published var error: String?
    @Published var checking = false

    init() {
        if let token = CaptureTokenStore.load() { api = CaptureAPI(baseURL: CaptureAPI.configuredBaseURL, token: token) }
    }

    func unlock(_ token: String) async {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        checking = true
        defer { checking = false }
        let candidate = CaptureAPI(baseURL: CaptureAPI.configuredBaseURL, token: token)
        do {
            _ = try await candidate.venues()
            CaptureTokenStore.save(token)
            api = candidate
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func lock() { CaptureTokenStore.clear(); api = nil }
}

struct UnlockScreen: View {
    @EnvironmentObject private var session: CaptureSession
    @State private var token = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Admin token", text: $token)
                    Button(session.checking ? "Checking…" : "Unlock") { Task { await session.unlock(token) } }
                        .disabled(token.isEmpty || session.checking)
                    if let error = session.error { Text(error).foregroundStyle(.red) }
                } footer: {
                    Text("The same token as VA Admin. Stored only in this iPhone's Keychain.")
                }
            }
            .navigationTitle("VA Capture")
        }
    }
}

// MARK: - Venues

struct VenuesScreen: View {
    let api: CaptureAPI
    @EnvironmentObject private var session: CaptureSession
    @EnvironmentObject private var uploads: UploadQueue
    @State private var venues: [CaptureAPI.VenueRow] = []
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let error { Text(error).foregroundStyle(.red) }
                OnThisPhoneSection()
                Section("Venues") {
                    ForEach(venues) { venue in
                        NavigationLink(venue.name) { VenueScreen(api: api, venue: venue) }
                    }
                }
            }
            .navigationTitle("VA Capture")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Lock") { session.lock() } } }
            .task { await load() }
            .refreshable { await load() }
        }
    }

    private func load() async {
        do { venues = try await api.venues(); error = nil } catch { self.error = error.localizedDescription }
    }
}

/// Which of an object's three clips exist: A and B through the glasses on
/// different visits, C with the phone. Background walks use slot X.
struct SlotProgress {
    var done: [String: Set<String>] = [:]   // object id → slots uploaded or waiting
    var background = 0

    static let slots = ["A", "B", "C"]
    func next(for objectID: String) -> String? { Self.slots.first { !(done[objectID] ?? []).contains($0) } }
    func count(_ objectID: String) -> Int { (done[objectID] ?? []).intersection(Self.slots).count }
}

struct VenueScreen: View {
    let api: CaptureAPI
    let venue: CaptureAPI.VenueRow
    @EnvironmentObject private var uploads: UploadQueue
    @StateObject private var library = LibraryModel()
    @State private var objects: [CaptureAPI.ObjectRow] = []
    @State private var dataset = CaptureAPI.Dataset(agreement: false, role: "train")
    @State private var progress = SlotProgress()
    @State private var error: String?
    @State private var filming: FilmTarget?

    struct FilmTarget: Identifiable, Hashable { let id = UUID(); let objectID: String?; var slot: String? = nil }

    private var complete: Int { objects.filter { progress.count($0.id) == 3 }.count }

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            Section {
                Toggle("Data agreement signed", isOn: Binding(get: { dataset.agreement }, set: { on in
                    Task { await saveDataset(CaptureAPI.Dataset(agreement: on, role: dataset.role)) }
                }))
                Picker("Use", selection: Binding(get: { dataset.role }, set: { role in
                    Task { await saveDataset(CaptureAPI.Dataset(agreement: dataset.agreement, role: role)) }
                })) {
                    Text("Training").tag("train")
                    Text("Test (held out)").tag("test")
                }
            } header: {
                Text("Venue")
            } footer: {
                Text("Filming is only possible after the venue agreed in writing that its collection may be filmed to train our recognition. The test venue is never used for training: one glasses clip per object is enough there.")
            }
            Section {
                recognitionRow
                Button {
                    filming = FilmTarget(objectID: nil)
                } label: {
                    Label("Film objects", systemImage: "video.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!dataset.agreement)
                LabeledContent("Objects complete", value: "\(complete) of \(objects.count)")
                LabeledContent("Background clips", value: "\(progress.background)")
            } footer: {
                Text("Per object: clip A and B through the glasses on different visits or times of day, clip C with the phone. Also film a few background walks per room.")
            }
            Section {
                ForEach(objects) { object in
                    ObjectRowView(api: api, venueID: venue.id, object: object,
                                  done: progress.done[object.id] ?? [], enabled: dataset.agreement) { slot in
                        filming = FilmTarget(objectID: object.id, slot: slot)
                    }
                }
            } header: {
                Text("Objects")
            } footer: {
                Text("Tap an object to film its next clip, or tap A, B or C to film that clip. Check the photo before filming.")
            }
        }
        .navigationTitle(venue.name)
        .task { await load() }
        .refreshable { await load() }
        .fullScreenCover(item: $filming, onDismiss: { Task { await load() } }) { target in
            FilmScreen(api: api, venue: venue, objects: objects, library: library, role: dataset.role,
                       progress: progress, fixedObject: target.objectID, startSlot: target.slot)
        }
    }

    @ViewBuilder private var recognitionRow: some View {
        switch library.downloads[venue.id] {
        case .installed?:
            Label("Recognition data on this phone", systemImage: "checkmark.circle").foregroundStyle(.green)
        case .downloading(let fraction)?:
            ProgressView("Downloading recognition data…", value: fraction)
        case .failed(let message)?:
            Text("Recognition data: \(message). Objects can still be picked by hand.").font(.caption).foregroundStyle(.orange)
        default:
            Button("Download recognition data (finds the object for you)") {
                library.download(Venue(id: venue.id, name: venue.name, slug: nil))
            }
        }
    }

    private func load() async {
        do {
            async let objects = api.objects(venue: venue.id)
            async let dataset = api.dataset(venue: venue.id)
            async let clips = api.clips(venue: venue.id)
            self.objects = try await objects.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            self.dataset = try await dataset
            progress = Self.progress(server: try await clips, local: uploads.pending.filter { $0.venueID == venue.id })
            error = nil
        } catch { self.error = error.localizedDescription }
        await library.refresh()
    }

    static func progress(server: [CaptureAPI.Clip], local: [PendingClip]) -> SlotProgress {
        var progress = SlotProgress()
        for clip in server where clip.status == "uploaded" || clip.status == "uploading" {
            if clip.kind == "background" { progress.background += 1 }
            if let id = clip.objectID, let slot = clip.slot { progress.done[id, default: []].insert(slot) }
        }
        for clip in local {
            if clip.metadata.kind == "background" { progress.background += 1 }
            if let id = clip.metadata.objectID { progress.done[id, default: []].insert(clip.metadata.slot) }
        }
        return progress
    }

    private func saveDataset(_ new: CaptureAPI.Dataset) async {
        do { dataset = try await api.setDataset(venue: venue.id, new) } catch { self.error = error.localizedDescription }
    }
}

// MARK: - Filming

struct FilmScreen: View {
    let api: CaptureAPI
    let venue: CaptureAPI.VenueRow
    let objects: [CaptureAPI.ObjectRow]
    @ObservedObject var library: LibraryModel
    let role: String
    @State var progress: SlotProgress
    let fixedObject: String?
    var startSlot: String? = nil

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var glasses: GlassesLink
    @EnvironmentObject private var uploads: UploadQueue
    @StateObject private var film = FilmModel()
    @State private var choosing = false
    @State private var phoneFull = false
    @State private var chosenSlot: String?
    @AppStorage("capture.recorder") private var recorderName = ""

    private var chosen: CaptureAPI.ObjectRow? { objects.first { $0.id == film.objectID } }
    private var slot: String {
        if film.background { return "X" }
        if let chosenSlot { return chosenSlot }
        guard let id = film.objectID else { return "A" }
        return progress.next(for: id) ?? "X"
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if film.device == "glasses" {
                if let image = film.glassesPreview {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    Text(glasses.statusText).foregroundStyle(.white)
                }
            } else {
                CapturePreview(session: film.camera.session).ignoresSafeArea()
            }
            VStack(spacing: 12) {
                header
                Spacer()
                guidance
                controls
            }
            .padding()
        }
        .task {
            chosenSlot = startSlot
            if startSlot == "C" { film.device = "phone" }  // clip C is the phone clip
            await film.start(venue: venue, library: library, fixedObject: fixedObject, glasses: glasses)
        }
        .onDisappear { film.stop() }
        .alert("This phone is almost full", isPresented: $phoneFull) {
            Button("Upload now") { uploads.uploadNow(cellular: false) }
            Button("OK", role: .cancel) {}
        } message: {
            Text("Less than \(PhoneStorage.text(PhoneStorage.minimumFree)) free. Upload the waiting clips first – each one is removed from the phone once it is stored online.")
        }
        .sheet(isPresented: $choosing) {
            ObjectPicker(api: api, venueID: venue.id, objects: objects, progress: progress) { id in
                film.choose(id)
                chosenSlot = nil
                choosing = false
            }
        }
    }

    private var header: some View {
        VStack(spacing: 8) {
            HStack {
                Button("Close") { film.stop(); dismiss() }.disabled(film.recording)
                Spacer()
                Picker("Camera", selection: Binding(get: { film.device }, set: { device in
                    Task { await film.switchDevice(device, glasses: glasses) }
                })) {
                    Text("Glasses").tag("glasses")
                    Text("Phone").tag("phone")
                }
                .pickerStyle(.segmented).frame(width: 200)
                .disabled(film.recording)
            }
            Button { choosing = true } label: {
                VStack(spacing: 2) {
                    if film.background {
                        Text("Background walk").font(.headline)
                        Text("No exhibit: walls, corridors, signs, objects not in the guide").font(.caption)
                    } else if let chosen {
                        HStack(spacing: 12) {
                            ObjectThumb(api: api, venueID: venue.id, object: chosen, size: 96)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(chosen.name).font(.headline).lineLimit(2)
                                if let subtitle = chosen.subtitle { Text(subtitle).font(.caption) }
                                Text("Is this the object in front of you?").font(.caption.bold())
                                Text(film.locked ? "Chosen by you · tap to change" : film.detectedText).font(.caption2)
                            }
                            Spacer(minLength: 0)
                        }
                    } else {
                        Text("Point at an object").font(.headline)
                        Text(film.detectedText).font(.caption)
                    }
                }
                .foregroundStyle(.white)
                .padding(10).frame(maxWidth: .infinity)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
            }
            .disabled(film.recording)
        }
    }

    private var guidance: some View {
        Text(film.background
             ? "Walk slowly through the room for 20 seconds. No exhibit from the guide in view."
             : "Clip \(slot) · \(film.device == "glasses" ? "glasses" : "phone at chest height"). Start 3–4 m away, walk closer, step left and right, end close up.")
            .font(.caption).multilineTextAlignment(.center).foregroundStyle(.white)
            .padding(8).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
    }

    private var controls: some View {
        HStack {
            Toggle("Background", isOn: $film.background).toggleStyle(.button).disabled(film.recording)
            Spacer()
            Button { Task { await toggleRecording() } } label: {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 78, height: 78)
                    if film.recording {
                        Circle().trim(from: 0, to: film.elapsed / FilmModel.clipSeconds)
                            .stroke(.red, lineWidth: 4).rotationEffect(.degrees(-90)).frame(width: 78, height: 78)
                        RoundedRectangle(cornerRadius: 6).fill(.red).frame(width: 28, height: 28)
                    } else {
                        Circle().fill(.red).frame(width: 62, height: 62)
                    }
                }
            }
            .disabled(!film.recording && !film.background && film.objectID == nil)
            .accessibilityLabel(film.recording ? "Stop" : "Record")
            Spacer()
            Text(film.recording ? "\(Int(film.elapsed)) s" : film.lastSaved ?? "").font(.caption).foregroundStyle(.white)
                .frame(width: 90)
        }
    }

    private func toggleRecording() async {
        if film.recording {
            await finish()
        } else {
            if let free = PhoneStorage.free(), free < PhoneStorage.minimumFree {
                phoneFull = true
                return
            }
            film.begin()
            // Stops by itself after the clip length.
            Task {
                try? await Task.sleep(for: .seconds(FilmModel.clipSeconds))
                if film.recording { await finish() }
            }
        }
    }

    private func finish() async {
        guard let result = await film.end() else { return }
        let metadata = PendingClip.Metadata(
            kind: film.background ? "background" : "object",
            objectID: film.background ? nil : film.objectID,
            slot: slot, device: film.device, recordedAt: result.startedAt, durationS: result.duration,
            width: result.width, height: result.height, fps: result.fps,
            recognisedID: film.detectedID, recognisedScore: film.detectedScore.map(Double.init),
            recorder: recorderName.isEmpty ? nil : recorderName)
        uploads.add(PendingClip(id: UUID(), venueID: venue.id, file: result.file, metadata: metadata))
        if film.background {
            progress.background += 1
        } else if let id = film.objectID {
            progress.done[id, default: []].insert(slot)
        }
        film.lastSaved = "Saved \(film.background ? "background" : "clip \(slot)")"
        chosenSlot = nil  // a chosen slot is for one clip; then back to "next missing"
        if fixedObject == nil, !film.background { film.unlock() }  // next object
    }
}

struct ObjectPicker: View {
    let api: CaptureAPI
    let venueID: String
    let objects: [CaptureAPI.ObjectRow]
    let progress: SlotProgress
    let choose: (String?) -> Void
    @State private var search = ""

    private var matches: [CaptureAPI.ObjectRow] {
        guard !search.isEmpty else { return objects }
        return objects.filter {
            $0.name.localizedCaseInsensitiveContains(search) || ($0.subtitle ?? "").localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Button("Background walk (no exhibit)") { choose(nil) }
                ForEach(matches) { object in
                    Button { choose(object.id) } label: {
                        HStack(spacing: 12) {
                            ObjectThumb(api: api, venueID: venueID, object: object, size: 64)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(object.name).font(.headline).foregroundStyle(.primary).lineLimit(2)
                                if let subtitle = object.subtitle {
                                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                            Text("\(progress.count(object.id))/3").font(.callout).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .searchable(text: $search, prompt: "Name or maker")
            .navigationTitle("Which object?")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// One object in the venue list: its photo to recognise it by, and a big
/// button per clip (A and B with the glasses, C with the phone).
struct ObjectRowView: View {
    let api: CaptureAPI
    let venueID: String
    let object: CaptureAPI.ObjectRow
    let done: Set<String>
    let enabled: Bool
    let film: (String?) -> Void
    @State private var again: String?

    private var next: String? { SlotProgress.slots.first { !done.contains($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { film(nil) } label: {
                HStack(spacing: 12) {
                    ObjectThumb(api: api, venueID: venueID, object: object, size: 72)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(object.name).font(.headline).foregroundStyle(.primary).lineLimit(2)
                        if let subtitle = object.subtitle {
                            Text(subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(next.map { "Next: clip \($0)" } ?? "All clips filmed")
                            .font(.caption.bold())
                            .foregroundStyle(next == nil ? Color.green : Color.accentColor)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            HStack(spacing: 10) {
                ForEach(SlotProgress.slots, id: \.self) { slot in
                    let filmed = done.contains(slot)
                    Button {
                        if filmed { again = slot } else { film(slot) }
                    } label: {
                        VStack(spacing: 2) {
                            HStack(spacing: 4) {
                                Text(slot).font(.title3.bold())
                                if filmed { Image(systemName: "checkmark").font(.caption.bold()) }
                            }
                            Text(slot == "C" ? "Phone" : "Glasses").font(.caption2)
                        }
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .foregroundStyle(filmed ? Color.green : Color.primary)
                        .background(filmed ? Color.green.opacity(0.15) : Color.gray.opacity(0.15),
                                    in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12)
                            .stroke(slot == next ? Color.accentColor : .clear, lineWidth: 2))
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Clip \(slot), \(slot == "C" ? "phone" : "glasses")\(filmed ? ", filmed" : "")")
                }
            }
        }
        .padding(.vertical, 6)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .confirmationDialog("Clip \(again ?? "") of this object is already filmed.",
                            isPresented: Binding(get: { again != nil }, set: { if !$0 { again = nil } }),
                            titleVisibility: .visible) {
            Button("Film it again") { if let slot = again { film(slot) } }
        } message: {
            Text("The new clip is added; the first one is kept.")
        }
    }
}

/// An object's first reference photo, small, cached on the phone.
struct ObjectThumb: View {
    let api: CaptureAPI
    let venueID: String
    let object: CaptureAPI.ObjectRow
    var size: CGFloat = 56
    @ObservedObject private var thumbnails = Thumbnails.shared

    var body: some View {
        ZStack {
            Color.gray.opacity(0.15)
            if let id = object.firstPhotoID, let image = thumbnails.images[id] {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: object.firstPhotoID == nil ? "photo.badge.exclamationmark" : "photo")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: object.firstPhotoID) {
            if let id = object.firstPhotoID { thumbnails.load(api: api, venue: venueID, object: object.id, photo: id) }
        }
        .accessibilityHidden(true)
    }
}

@MainActor
final class Thumbnails: ObservableObject {
    static let shared = Thumbnails()
    @Published private(set) var images: [String: UIImage] = [:]
    private var loading: Set<String> = []
    private let folder: URL = {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "thumbnails", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    func load(api: CaptureAPI, venue: String, object: String, photo: String) {
        guard images[photo] == nil, !loading.contains(photo) else { return }
        let file = folder.appending(path: "\(photo).jpg")
        if let data = try? Data(contentsOf: file), let image = UIImage(data: data) {
            images[photo] = image
            return
        }
        loading.insert(photo)
        Task {
            defer { _ = loading.remove(photo) }
            guard let data = try? await api.photo(venue: venue, object: object, photo: photo) else { return }
            let small = await Task.detached { Self.downsample(data, maxSide: 360) }.value
            guard let small else { return }
            images[photo] = small
            try? small.jpegData(compressionQuality: 0.8)?.write(to: file)
        }
    }

    nonisolated static func downsample(_ data: Data, maxSide: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// Camera, glasses, on-device recognition of the object in view, and the recorder.
@MainActor
final class FilmModel: ObservableObject {
    static let clipSeconds = 20.0

    @Published var device = "glasses"
    @Published var objectID: String?
    @Published var background = false
    @Published private(set) var locked = false
    @Published private(set) var detectedID: String?
    @Published private(set) var detectedScore: Float?
    @Published private(set) var detectedText = "Looking…"
    @Published private(set) var recording = false
    @Published private(set) var elapsed = 0.0
    @Published private(set) var glassesPreview: UIImage?
    @Published var lastSaved: String?

    let camera = CameraFrameSource()
    private var glassesSource: GlassesFrameSource?
    private var engine: RecognitionEngine?
    private var policy: DecisionPolicy?
    private var names: [String: String] = [:]
    private var loop: Task<Void, Never>?
    private var previewLoop: Task<Void, Never>?
    private let recorder = ClipRecorder()
    private var timer: Task<Void, Never>?
    private var streak: (id: String, count: Int)?

    func start(venue: CaptureAPI.VenueRow, library: LibraryModel, fixedObject: String?, glasses: GlassesLink) async {
        if let fixedObject { choose(fixedObject) }
        camera.onSampleBuffer = { [recorder] buffer in recorder.append(buffer) }
        if let package = await library.openPackage(Venue(id: venue.id, name: venue.name, slug: nil)) {
            let context = RecognitionContext(generation: 1, venueID: package.manifest.venueID,
                                             packageVersion: package.manifest.packageVersion,
                                             pipelineContractID: package.manifest.pipelineContractID, trackID: 0)
            engine = try? RecognitionEngine(package: package, context: context)
            try? await engine?.warm()
            policy = package.policy
            names = Dictionary(uniqueKeysWithValues: package.index.exhibits.values.map { ($0.id, $0.name) })
        }
        if engine == nil { detectedText = "No recognition data: pick the object" }
        if !glasses.isRegistered { device = "phone" }
        await switchDevice(device, glasses: glasses)
    }

    func switchDevice(_ new: String, glasses: GlassesLink) async {
        loop?.cancel(); previewLoop?.cancel()
        camera.stop()
        glassesSource?.stop()
        device = new
        let source: FrameSource
        if new == "glasses" {
            let glassesSource = GlassesFrameSource(link: glasses)
            self.glassesSource = glassesSource
            source = glassesSource
            previewLoop = Task { [weak self] in
                for await image in glassesSource.$preview.values { self?.glassesPreview = image }
            }
        } else {
            source = camera
        }
        do {
            try await source.prepare()
            let frames = source.frames()
            source.start()
            loop = Task { [weak self] in
                for await frame in frames {
                    guard !Task.isCancelled else { break }
                    await self?.recognise(frame)
                }
            }
        } catch {
            detectedText = error.localizedDescription
        }
    }

    private func recognise(_ frame: CameraFrame) async {
        guard let engine, !locked, !background, !recording else { return }
        guard let result = try? await engine.recognize(frame: frame.image, zooms: frame.zooms,
                                                       frameID: frame.id, captureTime: frame.captureTime),
              let top = result.candidates.first
        else { return }
        detectedScore = top.score
        guard result.decision == .candidate || (policy.map { isStrong(result.candidates, policy: $0) } ?? false) else {
            detectedText = "Unsure (\(names[top.exhibitID] ?? "?") \(String(format: "%.2f", top.score))) · tap to pick"
            streak = nil
            return
        }
        // Three agreeing frames in a row, like the visitor app.
        streak = streak?.id == top.exhibitID ? (top.exhibitID, (streak?.count ?? 0) + 1) : (top.exhibitID, 1)
        if (streak?.count ?? 0) >= 3 {
            detectedID = top.exhibitID
            objectID = top.exhibitID
            detectedText = "Recognised (\(String(format: "%.2f", top.score))) · tap to change"
        }
    }

    func choose(_ id: String?) {
        if let id {
            objectID = id
            background = false
            locked = true
        } else {
            background = true
            objectID = nil
        }
    }

    func unlock() {
        locked = false
        objectID = nil
        detectedID = nil
        streak = nil
        detectedText = "Looking…"
    }

    func begin() {
        let file = "clip-\(UUID().uuidString).mp4"
        recorder.begin(url: UploadQueue.folder.appending(path: file), file: file)
        if device == "glasses" { glassesSource?.recorder.attach { [recorder] image in recorder.append(image) } }
        recording = true
        elapsed = 0
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                self?.elapsed += 0.25
            }
        }
    }

    func end() async -> ClipRecorder.Result? {
        glassesSource?.recorder.detach()
        timer?.cancel()
        recording = false
        return await recorder.finish()
    }

    func stop() {
        loop?.cancel(); previewLoop?.cancel()
        if recording { glassesSource?.recorder.detach(); recording = false; Task { _ = await recorder.finish() } }
        camera.stop()
        glassesSource?.stop()
        glassesSource = nil
    }
}

/// Writes phone camera buffers or glasses frames to an H.264 .mp4.
final class ClipRecorder: @unchecked Sendable {
    struct Result: Sendable { let file: String; let startedAt: Date; let duration: Double; let width: Int; let height: Int; let fps: Double }

    private let lock = NSLock()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var url: URL?
    private var file = ""
    private var active = false
    private var startedAt = Date()
    private var firstTime: CMTime?
    private var lastTime: CMTime = .zero
    private var frames = 0
    private var size = (width: 0, height: 0)

    func begin(url: URL, file: String) {
        lock.withLock {
            self.url = url
            self.file = file
            writer = nil; input = nil; adaptor = nil; firstTime = nil; frames = 0
            startedAt = Date()
            active = true
        }
    }

    private func makeWriter(width: Int, height: Int, glasses: Bool) {
        guard let url, let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: glasses ? 2_500_000 : 3_500_000],
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { return }
        writer.add(input)
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.startWriting()
        self.writer = writer
        self.input = input
        size = (width, height)
    }

    /// Phone: camera buffers as they arrive (already upright portrait).
    func append(_ buffer: CMSampleBuffer) {
        lock.withLock {
            guard active, let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
            let time = CMSampleBufferGetPresentationTimeStamp(buffer)
            if writer == nil {
                makeWriter(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels), glasses: false)
                writer?.startSession(atSourceTime: time)
                firstTime = time
            }
            guard let input, input.isReadyForMoreMediaData, adaptor?.append(pixels, withPresentationTime: time) == true else { return }
            lastTime = time
            frames += 1
        }
    }

    /// Glasses: decoded frames, timed by the clock.
    func append(_ image: UIImage) {
        let now = CMTime(seconds: ProcessInfo.processInfo.systemUptime, preferredTimescale: 600)
        guard let cgImage = image.cgImage else { return }
        let upright = image.imageOrientation == .up
        let width = upright ? cgImage.width : Int(image.size.width * image.scale)
        let height = upright ? cgImage.height : Int(image.size.height * image.scale)
        lock.withLock {
            guard active else { return }
            if writer == nil {
                makeWriter(width: width, height: height, glasses: true)
                writer?.startSession(atSourceTime: now)
                firstTime = now
            }
            guard let input, input.isReadyForMoreMediaData, let pool = adaptor?.pixelBufferPool else { return }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { return }
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: size.width, height: size.height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return }
            if upright {
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
            } else {
                UIGraphicsPushContext(context)
                context.translateBy(x: 0, y: CGFloat(size.height))
                context.scaleBy(x: 1, y: -1)
                image.draw(in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
                UIGraphicsPopContext()
            }
            if adaptor?.append(buffer, withPresentationTime: now) == true {
                lastTime = now
                frames += 1
            }
        }
    }

    func finish() async -> Result? {
        let (writer, input, first, last, frames, size, file, startedAt) = lock.withLock {
            active = false
            defer { self.writer = nil; self.input = nil; self.adaptor = nil }
            return (self.writer, self.input, firstTime, lastTime, self.frames, self.size, self.file, self.startedAt)
        }
        guard let writer, let input, let first, frames > 1 else {
            writer?.cancelWriting()
            return nil
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { return nil }
        let duration = max(0.1, (last - first).seconds)
        return Result(file: file, startedAt: startedAt, duration: duration, width: size.width, height: size.height,
                      fps: Double(frames) / duration)
    }
}

/// The phone camera's live picture.
struct CapturePreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {}
}
