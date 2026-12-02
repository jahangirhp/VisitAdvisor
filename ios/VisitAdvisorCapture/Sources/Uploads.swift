import Foundation
import Network
import SwiftUI
import UIKit

// MARK: - Clips waiting to upload

/// A recorded clip and its label, kept on the phone only until it is safely
/// stored in the bucket.
struct PendingClip: Codable, Identifiable, Hashable {
    struct Metadata: Codable, Hashable {
        var kind: String          // "object" | "background"
        var objectID: String?
        var slot: String          // A, B, C or X
        var device: String        // "glasses" | "phone"
        var recordedAt: Date
        var durationS: Double
        var width: Int?
        var height: Int?
        var fps: Double?
        var recognisedID: String?
        var recognisedScore: Double?
        var recorder: String?
        enum CodingKeys: String, CodingKey {
            case kind, slot, device, width, height, fps, recorder
            case objectID = "object_id", recordedAt = "recorded_at", durationS = "duration_s"
            case recognisedID = "recognised_id", recognisedScore = "recognised_score"
        }
    }
    let id: UUID
    let venueID: String
    let file: String  // name in the clips folder
    let metadata: Metadata
    var bytes: Int64?
    /// Server registration: the clip's id and its one-time upload address
    /// (valid for about a week).
    var serverClipID: String?
    var uploadURL: URL?
    /// The file is in the bucket (and deleted from the phone); only the
    /// server's confirmation is still to do.
    var stored: Bool?
}

enum PhoneStorage {
    /// Recording stops being offered below this (≈ 50 clips of headroom).
    static let minimumFree: Int64 = 500_000_000
    static let lowWarning: Int64 = 2_000_000_000

    static func free() -> Int64? {
        let values = try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    static func text(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Uploads clips with a background URLSession: they continue when the app is
/// closed or the phone is locked, wait for Wi-Fi by themselves, and resume when
/// the network comes back. Each file is deleted as soon as the bucket has it.
@MainActor
final class UploadQueue: ObservableObject {
    static let shared = UploadQueue()
    static let sessionID = "com.steeltrace.visitadvisor.capture.uploads"

    @Published private(set) var pending: [PendingClip] = []
    @Published private(set) var progress: [UUID: Double] = [:]
    @Published private(set) var onWiFi = false
    @Published private(set) var online = false
    @Published var error: String?
    @Published var wifiOnly = UserDefaults.standard.object(forKey: "capture.wifiOnly") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(wifiOnly, forKey: "capture.wifiOnly")
            restart(cellular: !wifiOnly)
        }
    }

    var backgroundCompletion: (() -> Void)?
    private var api: CaptureAPI?
    private var taskIDs: [UUID: Int] = [:]
    private var kicking = false
    private var retry: Task<Void, Never>?
    private var retryDelay: Double = 30
    private let monitor = NWPathMonitor()
    private let delegate = UploadDelegate()
    private(set) lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.allowsCellularAccess = true  // narrowed per request (Wi-Fi only)
        return URLSession(configuration: configuration, delegate: self.delegate, delegateQueue: nil)
    }()

    static let folder: URL = {
        let url = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true))!
            .appending(path: "clips", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    private var listURL: URL { Self.folder.appending(path: "pending.json") }

    private init() {
        if let data = try? Data(contentsOf: listURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            pending = (try? decoder.decode([PendingClip].self, from: data)) ?? []
        }
        for index in pending.indices where pending[index].bytes == nil {
            pending[index].bytes = fileSize(pending[index])
        }
        if let token = CaptureTokenStore.load() {
            api = CaptureAPI(baseURL: CaptureAPI.configuredBaseURL, token: token)
        }
        monitor.pathUpdateHandler = { path in
            let up = path.status == .satisfied
            let wifi = up && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            Task { @MainActor in UploadQueue.shared.network(online: up, wifi: wifi) }
        }
        monitor.start(queue: DispatchQueue(label: "capture.network"))
        reconnect()
    }

    // MARK: Summary for the screens

    var waitingBytes: Int64 { pending.filter { $0.stored != true }.compactMap(\.bytes).reduce(0, +) }
    var uploadingCount: Int { taskIDs.count }
    var overallProgress: Double? {
        guard !progress.isEmpty else { return nil }
        return progress.values.reduce(0, +) / Double(progress.count)
    }
    var status: String? {
        if pending.isEmpty { return nil }
        if !online { return "No connection – uploads start by themselves when you're back online." }
        if wifiOnly && !onWiFi { return "Waiting for Wi-Fi – uploads start by themselves." }
        if uploadingCount > 0 { return "Uploading – continues if you close the app." }
        return nil
    }

    // MARK: Queue

    func start(api: CaptureAPI) {
        self.api = api
        kick()
    }

    func add(_ clip: PendingClip) {
        var clip = clip
        clip.bytes = fileSize(clip)
        pending.append(clip)
        save()
        kick()
    }

    /// "Upload now": try every waiting clip immediately, over mobile data if asked.
    func uploadNow(cellular: Bool) {
        retry?.cancel()
        retryDelay = 30
        error = nil
        if cellular { restart(cellular: true) } else { kick() }
    }

    /// Deletes a clip that is not uploaded yet (a bad take); it is lost.
    func discard(_ clip: PendingClip) {
        if let taskID = taskIDs[clip.id] {
            session.getAllTasks { tasks in tasks.first { $0.taskIdentifier == taskID }?.cancel() }
            taskIDs[clip.id] = nil
        }
        try? FileManager.default.removeItem(at: Self.folder.appending(path: clip.file))
        pending.removeAll { $0.id == clip.id }
        progress[clip.id] = nil
        save()
    }

    /// Picks up tasks still running in the background session after a relaunch.
    func reconnect() {
        session.getAllTasks { tasks in
            let running = tasks.compactMap { task in
                task.taskDescription.flatMap(UUID.init(uuidString:)).map { ($0, task.taskIdentifier) }
            }
            Task { @MainActor in
                for (id, taskID) in running { UploadQueue.shared.taskIDs[id] = taskID }
                UploadQueue.shared.kick()
            }
        }
    }

    private func restart(cellular: Bool) {
        session.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
            Task { @MainActor in
                UploadQueue.shared.taskIDs.removeAll()
                UploadQueue.shared.progress.removeAll()
                UploadQueue.shared.kick(cellular: cellular)
            }
        }
    }

    private func network(online: Bool, wifi: Bool) {
        let cameBack = (online && !self.online) || (wifi && !onWiFi)
        self.online = online
        onWiFi = wifi
        if cameBack {
            retryDelay = 30
            kick()
        }
    }

    /// Registers clips with the server and hands their files to the background
    /// session; confirms clips already stored. Safe to call any time.
    func kick(cellular: Bool = false) {
        guard !kicking, let api, online else { return }
        kicking = true
        Task {
            defer { kicking = false }
            let useCellular = cellular || !wifiOnly
            for clip in pending where taskIDs[clip.id] == nil {
                if clip.stored == true {
                    await confirm(clip.id)
                    continue
                }
                var clip = clip
                if clip.uploadURL == nil || clip.serverClipID == nil {
                    do {
                        let started = try await api.startClip(venue: clip.venueID, clip.metadata)
                        clip.serverClipID = started.clipID
                        clip.uploadURL = started.uploadURL
                        replace(clip)
                    } catch {
                        self.error = "Upload paused: \(error.localizedDescription)"
                        scheduleRetry()
                        return
                    }
                }
                guard let url = clip.uploadURL else { continue }
                let file = Self.folder.appending(path: clip.file)
                guard FileManager.default.fileExists(atPath: file.path) else {
                    pending.removeAll { $0.id == clip.id }  // file gone: nothing to send
                    save()
                    continue
                }
                var request = URLRequest(url: url)
                request.httpMethod = "PUT"
                request.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
                request.allowsCellularAccess = useCellular
                request.allowsExpensiveNetworkAccess = useCellular
                let task = session.uploadTask(with: request, fromFile: file)
                task.taskDescription = clip.id.uuidString
                taskIDs[clip.id] = task.taskIdentifier
                progress[clip.id] = 0
                task.resume()
            }
            error = nil
        }
    }

    // MARK: Background session events

    fileprivate func progressed(_ id: UUID, taskID: Int, fraction: Double) {
        guard taskIDs[id] == taskID else { return }
        progress[id] = fraction
    }

    fileprivate func finished(_ id: UUID, taskID: Int, status: Int?, failure: String?, cancelled: Bool) {
        guard taskIDs[id] == taskID else { return }
        taskIDs[id] = nil
        progress[id] = nil
        if cancelled { return }
        if failure == nil, let status, (200..<300).contains(status) {
            stored(id)
            Task { await confirm(id) }
            return
        }
        if status == 404 || status == 410 {  // upload address expired: register again
            if var clip = pending.first(where: { $0.id == id }) {
                clip.uploadURL = nil
                clip.serverClipID = nil
                replace(clip)
            }
        }
        error = "Upload paused (\(failure ?? "storage answered \(status ?? 0)")). Retrying by itself."
        scheduleRetry()
    }

    fileprivate func backgroundEventsDone() {
        backgroundCompletion?()
        backgroundCompletion = nil
    }

    /// The bucket has the file: free the phone's space right away.
    private func stored(_ id: UUID) {
        guard var clip = pending.first(where: { $0.id == id }) else { return }
        try? FileManager.default.removeItem(at: Self.folder.appending(path: clip.file))
        clip.stored = true
        replace(clip)
    }

    /// Tells the server the clip arrived (it checks the size), then forgets it.
    private func confirm(_ id: UUID) async {
        guard let api, let clip = pending.first(where: { $0.id == id }), let clipID = clip.serverClipID else { return }
        do {
            try await api.completeClip(clipID)
            pending.removeAll { $0.id == id }
            save()
        } catch {
            scheduleRetry()  // stays listed as "stored"; confirmed on the next try
        }
    }

    private func scheduleRetry() {
        retry?.cancel()
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 600)
        retry = Task {
            try? await Task.sleep(for: .seconds(delay))
            if !Task.isCancelled { kick() }
        }
    }

    private func replace(_ clip: PendingClip) {
        if let index = pending.firstIndex(where: { $0.id == clip.id }) { pending[index] = clip }
        save()
    }

    private func fileSize(_ clip: PendingClip) -> Int64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: Self.folder.appending(path: clip.file).path)
        return (attributes?[.size] as? NSNumber)?.int64Value
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(pending).write(to: listURL, options: .atomic)
    }
}

/// Background-session callbacks arrive on a private queue; hop to the queue.
final class UploadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard let id = task.taskDescription.flatMap(UUID.init(uuidString:)), totalBytesExpectedToSend > 0 else { return }
        let fraction = Double(totalBytesSent) / Double(totalBytesExpectedToSend)
        let taskID = task.taskIdentifier
        Task { @MainActor in UploadQueue.shared.progressed(id, taskID: taskID, fraction: fraction) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode
        let failure = error?.localizedDescription
        let cancelled = (error as? URLError)?.code == .cancelled
        let taskID = task.taskIdentifier
        Task { @MainActor in
            UploadQueue.shared.finished(id, taskID: taskID, status: status, failure: failure, cancelled: cancelled)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in UploadQueue.shared.backgroundEventsDone() }
    }
}

/// iOS wakes the app when background uploads finish while it is closed.
final class CaptureAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == UploadQueue.sessionID else { return completionHandler() }
        UploadQueue.shared.backgroundCompletion = completionHandler
        UploadQueue.shared.reconnect()
    }
}

// MARK: - "On this phone"

struct OnThisPhoneSection: View {
    @EnvironmentObject private var uploads: UploadQueue
    @State private var free = PhoneStorage.free()
    @State private var askCellular = false

    var body: some View {
        Section {
            if uploads.pending.isEmpty {
                Label("All clips uploaded", systemImage: "checkmark.circle").foregroundStyle(.green)
            } else {
                NavigationLink {
                    WaitingClipsScreen()
                } label: {
                    LabeledContent("Waiting to upload",
                                   value: "\(uploads.pending.count) clip\(uploads.pending.count == 1 ? "" : "s") · \(PhoneStorage.text(uploads.waitingBytes))")
                }
                if let overall = uploads.overallProgress {
                    ProgressView("Uploading \(uploads.uploadingCount)", value: overall)
                }
                if let status = uploads.status { Text(status).font(.caption).foregroundStyle(.secondary) }
                if let error = uploads.error { Text(error).font(.caption).foregroundStyle(.orange) }
                if uploads.wifiOnly && !uploads.onWiFi && uploads.online {
                    Button("Upload now using mobile data") { askCellular = true }
                } else {
                    Button("Upload now") { uploads.uploadNow(cellular: false) }
                        .disabled(!uploads.online)
                }
            }
            if let free {
                LabeledContent("Free space on this phone", value: PhoneStorage.text(free))
                    .foregroundStyle(free < PhoneStorage.lowWarning ? Color.orange : Color.primary)
            }
            Toggle("Upload on Wi-Fi only", isOn: $uploads.wifiOnly)
        } header: {
            Text("On this phone")
        } footer: {
            Text("Each clip is deleted from this phone as soon as it is safely stored online. Uploads continue when the app is closed and start by themselves when Wi-Fi is back.")
        }
        .onReceive(uploads.$pending) { _ in free = PhoneStorage.free() }
        .confirmationDialog("Upload \(PhoneStorage.text(uploads.waitingBytes)) over mobile data?",
                            isPresented: $askCellular, titleVisibility: .visible) {
            Button("Upload now") { uploads.uploadNow(cellular: true) }
        } message: {
            Text("This uses your mobile data plan. \"Upload on Wi-Fi only\" stays on for later clips.")
        }
    }
}

struct WaitingClipsScreen: View {
    @EnvironmentObject private var uploads: UploadQueue
    @State private var deleting: PendingClip?

    var body: some View {
        List {
            ForEach(uploads.pending) { clip in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(clip.metadata.kind == "background" ? "Background walk" : "Clip \(clip.metadata.slot)")
                            .font(.headline)
                        Spacer()
                        if clip.stored == true {
                            Text("Stored · confirming").font(.caption).foregroundStyle(.green)
                        } else if let fraction = uploads.progress[clip.id] {
                            Text(fraction.formatted(.percent.precision(.fractionLength(0)))).font(.caption)
                        }
                    }
                    Text("\(clip.metadata.device == "glasses" ? "Glasses" : "Phone") · \(clip.metadata.recordedAt.formatted(date: .abbreviated, time: .shortened)) · \(PhoneStorage.text(clip.bytes ?? 0))")
                        .font(.caption).foregroundStyle(.secondary)
                    if let fraction = uploads.progress[clip.id] { ProgressView(value: fraction) }
                }
                .swipeActions {
                    if clip.stored != true {
                        Button("Delete", role: .destructive) { deleting = clip }
                    }
                }
            }
        }
        .navigationTitle("Waiting clips")
        .alert("Delete this clip?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) { if let clip = deleting { uploads.discard(clip) } }
            Button("Keep", role: .cancel) {}
        } message: {
            Text("It hasn't been uploaded yet, so it will be lost. Only do this for a bad take.")
        }
    }
}
