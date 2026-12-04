import AVFoundation
import MWDATCore
import SwiftUI
import VisitAdvisorKit

@main
struct VisitAdvisorApp: App {
    @StateObject private var library = LibraryModel()
    @StateObject private var glasses: GlassesLink

    init() {
        // Must run before any other Meta Wearables call.
        do { try Wearables.configure() } catch { NSLog("[VisitAdvisor] Wearables.configure failed: \(error)") }
        _glasses = StateObject(wrappedValue: GlassesLink())
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                VenueListView()
            }
            .environmentObject(library)
            .environmentObject(glasses)
            // Meta AI returns here after registration or a camera-permission prompt.
            .onOpenURL { glasses.handle(url: $0) }
            .alert("Glasses", isPresented: Binding(get: { glasses.error != nil }, set: { if !$0 { glasses.error = nil } })) {
                Button("OK") { glasses.error = nil }
            } message: { Text(glasses.error ?? "") }
        }
    }
}

struct VenueListView: View {
    @EnvironmentObject private var library: LibraryModel

    var body: some View {
        List {
            if let error = library.error {
                Text(error).font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(library.venues) { venue in
                NavigationLink(value: venue) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(venue.name).font(.headline)
                        DownloadStatus(state: library.downloads[venue.id] ?? .notInstalled)
                    }
                }
            }
        }
        .navigationTitle("Venues")
        .toolbar {
            NavigationLink(value: SettingsPage.narrator) { Image(systemName: "speaker.wave.2") }
            NavigationLink { GlassesSettingsView() } label: { GlassesToolbarIcon() }
        }
        .navigationDestination(for: Venue.self) { VenueView(venue: $0) }
        // Built only when opened (not on every redraw of the list).
        .navigationDestination(for: SettingsPage.self) { _ in NarratorSettingsView() }
        .task { await library.refresh() }
        .refreshable { await library.refresh() }
    }
}

struct DownloadStatus: View {
    let state: LibraryModel.DownloadState

    var body: some View {
        switch state {
        case .notInstalled:
            Label("Not downloaded", systemImage: "icloud.and.arrow.down").font(.caption)
        case .downloading(let fraction):
            ProgressView(value: fraction) { Text("Downloading…").font(.caption) }
        case .installed(_, let bytes):
            Label("Ready offline · \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))",
                  systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
        }
    }
}

struct VenueView: View {
    let venue: Venue
    @EnvironmentObject private var library: LibraryModel
    @EnvironmentObject private var glasses: GlassesLink
    /// The open scan. Presenting by item guarantees the screen gets its package
    /// (an isPresented flag can show an empty cover before the package arrives).
    @State private var session: ScanSession?
    @State private var opening = false
    /// The camera mode is remembered between launches.
    @AppStorage("cameraMode") private var sourceKind: FrameSourceKind = .phone

    private var state: LibraryModel.DownloadState { library.downloads[venue.id] ?? .notInstalled }

    var body: some View {
        Form {
            Section { DownloadStatus(state: state) }
            Section {
                switch state {
                case .downloading:
                    Button("Cancel download", role: .cancel) { library.cancel(venue) }
                case .installed:
                    Picker("Camera", selection: $sourceKind) {
                        Label("iPhone", systemImage: "iphone").tag(FrameSourceKind.phone)
                        Label("Glasses", systemImage: "eyeglasses").tag(FrameSourceKind.glasses)
                    }
                    .pickerStyle(.segmented)
                    if sourceKind == .glasses {
                        GlassesStatusRow()
                    }
                    if sourceKind == .glasses && !glasses.isRegistered {
                        NavigationLink("Connect Ray-Ban Meta glasses…") { GlassesSettingsView() }
                    }
                    Button {
                        scan()
                    } label: {
                        HStack {
                            Text("Start scanning")
                            if opening { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(opening)
                        .disabled(sourceKind == .glasses && !glasses.isRegistered)
                    Button("Check for update") { library.download(venue) }
                    Button("Delete download", role: .destructive) { Task { await library.delete(venue) } }
                case .failed:
                    Button("Try download again") { library.download(venue) }
                case .notInstalled:
                    Button("Download for offline use") { library.download(venue) }
                }
            } footer: {
                if case .downloading = state {
                    Text("Scanning starts after the download finishes. Recognition then works offline, so download before connecting the glasses (they take over the iPhone's Wi-Fi while streaming).")
                }
            }
        }
        .navigationTitle(venue.name)
        // Selecting a venue starts its download. Only a venue the library has
        // checked and found missing is downloaded; installed ones open as they are.
        .task {
            if library.downloads[venue.id] == .notInstalled { library.download(venue) }
        }
        .fullScreenCover(item: $session, onDismiss: nil) { session in
            CameraScreen(package: session.package, kind: session.kind, link: glasses)
                .onDisappear { Task { await library.store?.release(session.package) } }
        }
    }

    private func scan() {
        guard !opening else { return }
        opening = true
        let kind = sourceKind
        Task {
            defer { opening = false }
            if let package = await library.openPackage(venue) {
                session = ScanSession(package: package, kind: kind)
            }
        }
    }

}

struct ScanSession: Identifiable {
    let id = UUID()
    let package: VenuePackage
    let kind: FrameSourceKind
}

struct CameraScreen: View {
    let package: VenuePackage
    @StateObject private var model: RecognitionViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var showingDetail = false
    @State private var showingDiagnostics = false
    @State private var showingNarrator = false
    @State private var otherExhibit: ExhibitContent?
    /// Phone camera: small video top-right with content below; tap the video
    /// for full screen. Glasses: always the full-screen mirror (voice-first).
    @State private var fullScreenVideo = false
    @State private var announcedReady = false
    @State private var unsureSince: Date?
    @State private var lastUnsureMessage = Date.distantPast
    @StateObject private var narrator = Narrator()
    @StateObject private var voice = VoiceCommandListener()
    @State private var nowPlaying: NowPlaying?

    init(package: VenuePackage, kind: FrameSourceKind, link: GlassesLink) {
        self.package = package
        _model = StateObject(wrappedValue: RecognitionViewModel(kind: kind, link: link))
    }

    private var isGlasses: Bool { model.glasses != nil }

    var body: some View {
        // One container: lifecycle modifiers below belong to the screen, not to
        // the current layout, so switching layouts never stops/restarts the visit.
        ZStack {
            if isGlasses || fullScreenVideo { fullScreenLayout } else { splitLayout }
        }
        .task { await startVisit() }
        .onDisappear {
            model.close()
            voice.stop()
            narrator.stop()
            nowPlaying?.close()
            nowPlaying = nil
            VisitAudio.deactivate()
        }
        .onChange(of: model.state) { _, state in speakStatus(state) }
        .sheet(item: $otherExhibit) { ExhibitDetailView(content: $0) }
        .sheet(isPresented: $showingNarrator) { NavigationStack { NarratorSettingsView() } }
        .sheet(isPresented: $showingDetail) {
            if let content = model.exhibitContent { ExhibitDetailView(content: content) }
        }
        .sheet(isPresented: $showingDiagnostics) { DiagnosticsView(model: model, package: package) }
    }

    // MARK: Layouts

    private var video: some View {
        ZStack {
            Color.black
            if let glasses = model.glasses {
                GlassesPreview(source: glasses)
            } else {
                CameraPreview(session: model.camera.session)
            }
            AimSquare()
        }
    }

    private var fullScreenLayout: some View {
        ZStack {
            video.ignoresSafeArea()
                .onTapGesture { if !isGlasses { withAnimation { fullScreenVideo = false } } }
            VStack {
                toolbar.foregroundStyle(.white).padding()
                Spacer()
                NarratorBar(narrator: narrator, name: model.exhibitContent?.name).padding(.horizontal)
                ResultCard(state: model.state, content: model.exhibitContent,
                           open: { showingDetail = true }, tell: tellCurrent)
                    .padding(.horizontal)
                alsoInView.padding(.horizontal)
                VoiceStatus(voice: voice, paused: narrator.guidePaused).padding(.bottom, 8)
            }
        }
    }

    private var splitLayout: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                toolbar
                video
                    .frame(width: 132, height: 176)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2).foregroundStyle(.white).padding(6)
                    }
                    .onTapGesture { withAnimation { fullScreenVideo = true } }
                    .accessibilityLabel("Camera view. Double-tap for full screen.")
            }
            .padding()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    NarratorBar(narrator: narrator, name: model.exhibitContent?.name)
                    ExhibitPanel(state: model.state, content: model.exhibitContent,
                                 tell: tellCurrent, sources: { showingDetail = true })
                    alsoInView
                    VoiceStatus(voice: voice, paused: narrator.guidePaused)
                }
                .padding(.horizontal)
            }
        }
        .background(Color(.systemBackground))
    }

    private var toolbar: some View {
        HStack {
            Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").font(.title) }
                .accessibilityLabel("Close")
            Spacer()
            Button { showingNarrator = true } label: { Image(systemName: "speaker.wave.2.circle").font(.title2) }
                .accessibilityLabel("Narrator settings")
            Button { showingDiagnostics = true } label: { Image(systemName: "gauge").font(.title2) }
                .accessibilityLabel("Diagnostics")
        }
    }

    @ViewBuilder private var alsoInView: some View {
        if !model.alsoInView.isEmpty {
            AlsoInViewRow(ids: model.alsoInView, name: { model.content(for: $0)?.name ?? "Object" }) { id in
                otherExhibit = model.content(for: id)
            }
        }
    }

    private func tellCurrent() {
        if let content = model.exhibitContent { narrator.tellNow(content) }
    }

    // MARK: Voice-first visit

    private func startVisit() async {
        model.onNewExhibit = { [weak narrator] in narrator?.exhibitRecognised($0) }
        nowPlaying = NowPlaying(narrator: narrator, venueName: package.manifest.venueName)
        if NarratorSettings.useNaturalVoice {
            // Load the on-device AI voice in the background; the iPhone voice
            // covers anything said before it is ready.
            Task { await AIVoice.prepare(NarratorSettings.naturalVoice) }
        }
        if NarratorSettings.interactive {
            let package = package
            narrator.knowledge = await Task.detached { VenueKnowledge(package: package) }.value
            voice.acceptsQuestions = { [weak narrator] in narrator?.acceptsQuestions ?? false }
            voice.onQuestion = { [weak narrator] question in narrator?.answer(question) }
        }
        voice.onCommand = { [weak narrator, weak model] command in
            guard let narrator, let model else { return }
            narrator.handle(command, alsoInView: model.alsoInView.compactMap { model.content(for: $0) })
        }
        if NarratorSettings.voiceAnswer {
            do {
                try await voice.start(language: NarratorSettings.language)
                narrator.voiceSessionActive = true
            } catch {
                narrator.say(error.localizedDescription)
            }
        }
        if !narrator.voiceSessionActive {
            // No microphone: keep a playback session for the whole visit so the
            // guide keeps working when the phone is locked.
            let activation = Task.detached(priority: .userInitiated) { try VisitAudio.activateForPlayback() }
            do {
                try await activation.value
                narrator.voiceSessionActive = true
            } catch {
                // The narrator falls back to activating audio per sentence.
            }
        }
        await model.start(package: package)
    }

    /// Everything important is also spoken: the visitor may never look at the screen.
    private func speakStatus(_ state: RecognitionState) {
        guard NarratorSettings.mode != .off else { return }
        switch state {
        case .ready where !announcedReady:
            announcedReady = true
            narrator.say(isGlasses ? "Guide ready. Look at an exhibit." : "Guide ready. Point the camera at an exhibit.", chime: true)
        case .interrupted(let message):
            announcedReady = false  // say "Guide ready" again after reconnecting
            narrator.say(message)
        case .ambiguous:
            let now = Date()
            if unsureSince == nil { unsureSince = now }
            // Sparingly: only when it stays unsure for a while.
            if let since = unsureSince, now.timeIntervalSince(since) > 4, now.timeIntervalSince(lastUnsureMessage) > 30,
               !narrator.guidePaused {
                lastUnsureMessage = now
                narrator.say("Not sure what this is. Try moving a little closer, or look straight at it.")
            }
        default:
            unsureSince = nil
        }
    }
}

/// The recognised centre square (224/256 of the 720-wide portrait frame,
/// shown aspect-fill).
struct AimSquare: View {
    var body: some View {
        GeometryReader { proxy in
            let scale = max(proxy.size.width / 720, proxy.size.height / 1280)
            let side = 720 * scale * 224 / 256
            RoundedRectangle(cornerRadius: min(16, side / 10))
                .stroke(.white.opacity(0.8), lineWidth: 2)
                .frame(width: side, height: side)
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .allowsHitTesting(false)
    }
}

/// Content below the small video (phone camera).
struct ExhibitPanel: View {
    let state: RecognitionState
    let content: ExhibitContent?
    let tell: () -> Void
    let sources: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let content, state.showsExhibit {
                Text(state.isConfirmed ? "Identified" : "Possible match").font(.caption).foregroundStyle(.secondary)
                Text(content.name).font(.title2.bold())
                if let line = [content.creator, content.year].compactMap({ $0 }).joined(separator: " · ").nilIfEmpty {
                    Text(line).font(.subheadline).foregroundStyle(.secondary)
                }
                HStack {
                    Button(action: tell) { Label("Tell the story", systemImage: "speaker.wave.2") }
                        .buttonStyle(.borderedProminent)
                    if !content.sources.isEmpty { Button("Sources", action: sources).buttonStyle(.bordered) }
                }
                if let description = content.description { Text(description).font(.body) }
            } else {
                Text(state.message).font(.headline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Small line showing that voice commands are on (and what was heard).
struct VoiceStatus: View {
    @ObservedObject var voice: VoiceCommandListener
    let paused: Bool

    var body: some View {
        if voice.isListening {
            Label(paused ? "Guide paused — say “resume guide”" : (voice.lastHeard.isEmpty ? "Listening for commands — say “help”" : "Heard: “\(voice.lastHeard)”"),
                  systemImage: "mic.fill")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.thinMaterial, in: Capsule())
        }
    }
}

extension RecognitionState {
    var showsExhibit: Bool { if case .tentative = self { true } else if case .confirmed = self { true } else { false } }

    var message: String {
        switch self {
        case .packageUnavailable: "Download this venue first."
        case .preparing: "Preparing recognition…"
        case .ready, .searching: "Point at an exhibit inside the square."
        case .ambiguous: "Not sure yet — move closer or centre one object."
        case .interrupted(let message): message
        case .tentative, .confirmed: ""
        }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

struct ResultCard: View {
    let state: RecognitionState
    let content: ExhibitContent?
    let open: () -> Void
    var tell: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch state {
            case .packageUnavailable: Text("Download this venue first.")
            case .preparing: HStack { ProgressView(); Text("Preparing recognition…") }
            case .ready, .searching: Text("Point at an exhibit inside the frame.")
            case .ambiguous: Text("Not sure yet — move closer or centre one object.")
            case .interrupted(let message): Text(message)
            case .tentative, .confirmed:
                if let content {
                    Text(state.isConfirmed ? "Identified" : "Possible match")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(content.name).font(.headline)
                    if let creator = content.creator { Text(creator).font(.subheadline) }
                    HStack {
                        Button("Show details", action: open)
                        Spacer()
                        Button(action: tell) { Label("Tell the story", systemImage: "speaker.wave.2") }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

extension RecognitionState {
    var isConfirmed: Bool { if case .confirmed = self { true } else { false } }
}

struct ExhibitDetailView: View {
    let content: ExhibitContent

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(content.name).font(.title2.bold())
                    if let creator = content.creator { Text(creator) }
                    if let year = content.year { Text(year).foregroundStyle(.secondary) }
                }
                if let description = content.description { Section("About") { Text(description) } }
                if !content.sources.isEmpty {
                    Section("Sources") {
                        ForEach(content.sources, id: \.self) { source in
                            if let url = source.url { Link(source.title, destination: url) } else { Text(source.title) }
                        }
                    }
                }
            }
            .navigationTitle(content.type.capitalized)
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// Developer-only details; not part of the visitor flow.
struct DiagnosticsView: View {
    @ObservedObject var model: RecognitionViewModel
    let package: VenuePackage

    var body: some View {
        NavigationStack {
            Form {
                Section("Package") {
                    LabeledContent("Version", value: String(package.manifest.packageVersion.prefix(12)))
                    LabeledContent("Pipeline", value: package.manifest.pipelineContractID + " + " + RecognitionEngine.appPipelineID)
                    LabeledContent("Policy", value: package.policy.calibrated ? "calibrated" : "uncalibrated preview")
                    LabeledContent("References", value: "\(package.matrix.rows) vectors / \(package.manifest.exhibitCount) exhibits")
                }
                Section("Compute (applies on next scan)") {
                    Picker("Core ML", selection: $model.compute) {
                        ForEach(ComputeProfile.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Vector search", selection: $model.searchProfile) {
                        ForEach(SearchProfile.allCases) { Text($0.rawValue).tag($0) }
                    }
                }
                Section("Last frame (ms)") {
                    let t = model.lastTimings
                    LabeledContent("Proposals", value: t.proposalMs.formatted(.number.precision(.fractionLength(1))))
                    LabeledContent("Preprocess", value: t.preprocessMs.formatted(.number.precision(.fractionLength(1))))
                    LabeledContent("Encoder ×\(t.modelCalls)", value: t.encoderMs.formatted(.number.precision(.fractionLength(1))))
                    LabeledContent("Search", value: t.searchMs.formatted(.number.precision(.fractionLength(2))))
                    LabeledContent("Verification", value: t.verificationMs.formatted(.number.precision(.fractionLength(1))))
                    LabeledContent("Total", value: t.totalMs.formatted(.number.precision(.fractionLength(1))))
                    LabeledContent("Objects found", value: "\(t.objectsFound)")
                    LabeledContent("Result from", value: t.chosenBy)
                    if model.kind == .glasses {
                        LabeledContent("Best view", value: t.bestZoom == 1 ? "standard frame" : "zoom \(Int(t.bestZoom * 100))% of width")
                        LabeledContent("Zoom crops checked", value: "\(t.zoomsChecked) of \(GlassesFrameSource.zoomFractions.count)")
                    }
                }
                Section("Raw scores (raw cosine / planar geometry)") {
                    ForEach(model.topCandidates, id: \.exhibitID) { candidate in
                        LabeledContent {
                            Text(candidate.score.formatted(.number.precision(.fractionLength(3))))
                        } label: {
                            Text(String(candidate.exhibitID.suffix(8)))
                            if !candidate.coverageReady {
                                // The reason a high score is still not suggested.
                                Text(candidate.profile == .planar ? "Not suggested: no prepared photo"
                                     : "Not suggested: needs 2 photos with confirmed, different angles")
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Diagnostics")
        }
    }
}

struct CameraPreview: UIViewRepresentable {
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

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}

/// Mirror of what the glasses see. The wearer aims with their head; the square
/// marks the region that is recognized.
struct GlassesPreview: View {
    @ObservedObject var source: GlassesFrameSource

    var body: some View {
        ZStack {
            Color.black
            if let image = source.preview {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text(waitingText).foregroundStyle(.white).font(.callout)
                }
            }
            if source.streamState == .paused {
                Button { source.resumeIfPaused() } label: {
                    Label("Paused — tap here or the glasses to resume", systemImage: "play.fill")
                        .padding(10).background(.ultraThinMaterial, in: Capsule())
                }
                .foregroundStyle(.white)
            }
        }
    }

    private var waitingText: String {
        switch source.streamState {
        case .waitingForDevice: "Waiting for glasses…"
        case .starting: "Starting glasses camera…"
        default: "Connecting to glasses…"
        }
    }
}

struct GlassesSettingsView: View {
    @EnvironmentObject private var glasses: GlassesLink

    var body: some View {
        Form {
            Section {
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Circle().fill(glasses.readiness.color).frame(width: 10, height: 10)
                        Text(glasses.statusText)
                    }
                }
                LabeledContent("Devices", value: "\(glasses.deviceCount)")
            }
            Section {
                switch glasses.registration {
                case .registered:
                    Button("Disconnect VisitAdvisor from glasses", role: .destructive) { glasses.disconnect() }
                case .registering:
                    HStack { ProgressView(); Text("Finish in the Meta AI app…") }
                default:
                    Button("Connect Ray-Ban Meta glasses") { glasses.connect() }
                }
            } footer: {
                Text("Opens the Meta AI app to approve VisitAdvisor. The glasses need firmware v20 or later, and Developer Mode must be on in Meta AI while VisitAdvisor is in testing. Camera frames are recognized on this iPhone and are not uploaded or stored.")
            }
            #if DEBUG
            Section("Development") {
                if glasses.mockEnabled {
                    Text("Simulated glasses use the iPhone back camera.").font(.footnote)
                    Button("Remove simulated glasses", role: .destructive) { glasses.disableMockGlasses() }
                } else {
                    Button("Use simulated glasses (Mock Device Kit)") { glasses.enableMockGlasses() }
                }
            }
            #endif
        }
        .navigationTitle("Glasses")
    }
}

/// Glasses icon with a status dot: green ready, orange wear/connecting,
/// grey not connected, red Meta AI unavailable.
struct GlassesToolbarIcon: View {
    @EnvironmentObject private var glasses: GlassesLink

    var body: some View {
        Image(systemName: "eyeglasses")
            .overlay(alignment: .topTrailing) {
                Circle()
                    .fill(glasses.readiness.color)
                    .frame(width: 9, height: 9)
                    .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 1.5))
                    .offset(x: 4, y: -3)
            }
            .accessibilityLabel(glasses.readiness.title)
    }
}

struct GlassesStatusRow: View {
    @EnvironmentObject private var glasses: GlassesLink

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(glasses.readiness.color).frame(width: 10, height: 10)
            Text(glasses.readiness.title).font(.subheadline)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Narrator prompt: "Hear the story?" with Tell me / Not now, listening
/// feedback, and Stop while telling.
struct NarratorBar: View {
    @ObservedObject var narrator: Narrator
    let name: String?

    var body: some View {
        switch narrator.phase {
        case .idle, .speaking:
            EmptyView()
        case .asking:
            VStack(alignment: .leading, spacing: 8) {
                Text("Hear about \(name ?? "this object")").font(.headline)
                Text(narrator.menu.count > 1 ? "Say a number or a topic, or “no”" : "Say “yes” or “no”")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(Array(narrator.menu.enumerated()), id: \.element.key) { index, topic in
                    Button { narrator.select(topic) } label: {
                        Label(topic.label.capitalized, systemImage: "\(index + 1).circle.fill")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button("Not now") { narrator.stop() }.buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        case .telling:
            HStack {
                Label(narrator.thinking ? "Thinking about your question…"
                      : narrator.isPaused ? "Paused" : "Telling the story… say “stop”",
                      systemImage: narrator.thinking ? "sparkles" : narrator.isPaused ? "pause.fill" : "speaker.wave.2.fill")
                Spacer()
                Button { narrator.togglePlayPause() } label: {
                    Image(systemName: narrator.isPaused ? "play.fill" : "pause.fill")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(narrator.isPaused ? "Resume" : "Pause")
                Button("Stop") { narrator.stop() }.buttonStyle(.bordered)
            }
            .padding()
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        }
    }
}

/// Other exhibits recognised on their own in the same view.
struct AlsoInViewRow: View {
    let ids: [String]
    let name: (String) -> String
    let open: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                Text("Also in view:").font(.caption).foregroundStyle(.white)
                ForEach(ids, id: \.self) { id in
                    Button(name(id)) { open(id) }
                        .font(.caption).buttonStyle(.bordered).tint(.white)
                }
            }
        }
    }
}

enum SettingsPage: Hashable { case narrator }
