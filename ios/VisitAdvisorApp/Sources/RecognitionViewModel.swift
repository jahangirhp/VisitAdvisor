import Foundation
import SwiftUI
import VisitAdvisorKit

enum RecognitionState: Equatable {
    case packageUnavailable
    case preparing
    case ready
    case searching
    case tentative(String)
    case confirmed(String)
    case ambiguous
    case interrupted(String)
}

/// Main-actor UI state. Recognition runs in `RecognitionEngine`; results whose
/// context no longer matches the current session are discarded.
@MainActor
final class RecognitionViewModel: ObservableObject {
    @Published private(set) var state: RecognitionState = .packageUnavailable
    @Published private(set) var lastTimings = StageTimings()
    @Published private(set) var topCandidates: [ExhibitCandidate] = []
    /// Other exhibits recognised on their own in the current frame.
    @Published private(set) var alsoInView: [String] = []
    /// Called once each time a new exhibit becomes the visible result.
    var onNewExhibit: (@MainActor (ExhibitContent) -> Void)?
    private var announcedID: String?
    /// When the announced object left the view (ms, uptime).
    private var announcedAway: Double?
    /// Out of view this long before the same object is announced again.
    static let awayBeforeRepeat: Double = 2500
    @Published var compute: ComputeProfile = .automatic
    @Published var searchProfile: SearchProfile = .accelerate

    let kind: FrameSourceKind
    let camera = CameraFrameSource()
    let glasses: GlassesFrameSource?
    private var source: FrameSource {
        if kind == .glasses, let glasses { return glasses }
        return camera
    }
    private var engine: RecognitionEngine?
    /// Reads labels when the image match is unsure (offline, about once a second).
    private var labels: LabelReader?
    private var lastLabelRead: Double = 0
    private var labelHit: (id: String, at: Double)?
    /// An object confirmed by its label; held like a visual match.
    private var labelMatch: (id: String, at: Double)?
    private var package: VenuePackage?
    private var stability: Stability?
    private var generation = 0
    private var loop: Task<Void, Never>?

    private let link: GlassesLink?
    /// The venue being scanned, kept so glasses mode can restart by itself.
    private var requestedPackage: VenuePackage?
    private var recovery: Task<Void, Never>?

    static let putOnGlasses = "Put on your glasses. The guide starts as soon as you wear them."

    init(kind: FrameSourceKind = .phone, link: GlassesLink? = nil) {
        self.kind = link == nil ? .phone : kind
        self.link = link
        glasses = self.kind == .glasses ? link.map(GlassesFrameSource.init(link:)) : nil
        glasses?.onInterrupted = { [weak self] message in self?.interrupt(message) }
        glasses?.onWaiting = { [weak self] in self?.state = .interrupted(RecognitionViewModel.putOnGlasses) }
    }

    /// Ends the visit (screen closed): also stops waiting to reconnect.
    func close() {
        recovery?.cancel()
        recovery = nil
        requestedPackage = nil
        stop()
    }

    /// Glasses: after a failure or disconnect, wait until they are worn again
    /// and start over by itself; the visitor never has to reopen the app.
    private func scheduleRecovery() {
        guard kind == .glasses, let link, requestedPackage != nil, recovery == nil else { return }
        recovery = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !link.hasActiveDevice {
                self?.state = .interrupted(RecognitionViewModel.putOnGlasses)
                for await active in link.$hasActiveDevice.values where active { break }
            } else {
                // Worn but it still failed (e.g. Wi-Fi): retry calmly, not in a loop.
                try? await Task.sleep(for: .seconds(10))
            }
            guard !Task.isCancelled, let self, let package = self.requestedPackage else { return }
            self.recovery = nil
            await self.start(package: package)
        }
    }

    func content(for id: String) -> ExhibitContent? {
        package.flatMap { CatalogContent.exhibit(id, in: $0) }
    }

    var exhibitContent: ExhibitContent? {
        guard let package, let id = currentExhibitID else { return nil }
        return CatalogContent.exhibit(id, in: package)
    }

    var currentExhibitID: String? {
        switch state {
        case .tentative(let id), .confirmed(let id): id
        default: nil
        }
    }

    func start(package: VenuePackage) async {
        requestedPackage = package
        stop()
        generation += 1
        state = .preparing
        let context = RecognitionContext(
            generation: generation, venueID: package.manifest.venueID,
            packageVersion: package.manifest.packageVersion,
            pipelineContractID: package.manifest.pipelineContractID, trackID: 0)
        do {
            try await source.prepare()
            let engine = try RecognitionEngine(
                package: package, context: context, compute: compute, searchProfile: searchProfile)
            try await engine.warm()
            guard context.generation == generation else { return }
            self.engine = engine
            self.package = package
            let reader = LabelReader(package: package)
            labels = reader.isUseful ? reader : nil
            stability = Stability(policy: package.policy)
            state = .ready
            let frames = source.frames()
            source.start()
            loop = Task { [weak self] in
                for await frame in frames {
                    guard !Task.isCancelled else { break }
                    do {
                        let result = try await engine.recognize(
                            frame: frame.image, zooms: frame.zooms, frameID: frame.id, captureTime: frame.captureTime)
                        self?.apply(result)
                        await self?.readLabel(frame, after: result)
                    } catch {
                        self?.interrupt(error.localizedDescription)
                    }
                }
            }
        } catch is CancellationError {
            return
        } catch {
            state = .interrupted(error.localizedDescription)
            scheduleRecovery()
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        source.stop()
        generation += 1  // any in-flight result is now stale
        engine = nil
        stability?.reset()
        labelMatch = nil
        labelHit = nil
        if case .interrupted = state {} else { state = package == nil ? .packageUnavailable : .ready }
    }

    private func interrupt(_ message: String) {
        state = .interrupted(message)
        scheduleRecovery()
    }

    /// When the image match is unsure, read any label in view (on device) and
    /// see whether it names one object. One read is enough if that object is
    /// also among the image candidates; otherwise two reads must agree.
    private func readLabel(_ frame: CameraFrame, after result: FrameResult) async {
        guard let labels, result.context.generation == generation, result.decision != .candidate else { return }
        let now = ProcessInfo.processInfo.systemUptime * 1000
        guard now - lastLabelRead >= 1000 else { return }
        lastLabelRead = now
        // The tightest glasses zoom shows small label text best.
        let image = frame.zooms.last?.image ?? frame.image
        let found = await Task.detached(priority: .userInitiated) { labels.match(labels.read(image)) }.value
        guard result.context.generation == generation, let id = found else { return }
        let inCandidates = result.candidates.contains { $0.exhibitID == id }
        if inCandidates || (labelHit?.id == id && now - (labelHit?.at ?? 0) <= 4000) {
            labelMatch = (id, now)
            labelHit = nil
            state = .confirmed(id)
            if id != announcedID, let content = content(for: id) {
                announcedID = id
                onNewExhibit?(content)
            }
        } else {
            labelHit = (id, now)
        }
    }

    private func apply(_ result: FrameResult) {
        // A late prediction must never overwrite a newer session or target.
        guard result.context.generation == generation, var stability else { return }
        lastTimings = result.timings
        topCandidates = result.candidates
        let now = ProcessInfo.processInfo.systemUptime * 1000
        let stable = stability.observe(result.candidates, now: now)
        self.stability = stability
        if let match = labelMatch, stable != nil && stable != match.id || now - match.at > 4000 {
            labelMatch = nil  // the image now shows something else, or the label is out of view
        }
        if stable == nil, let match = labelMatch {
            state = .confirmed(match.id)
        } else if let stable {
            // Uncalibrated packages never allow automatic confirmation.
            state = result.decision == .candidate && package?.policy.calibrated == true
                ? .confirmed(stable) : .tentative(stable)
        } else {
            state = result.decision == .ambiguous ? .ambiguous : .searching
        }
        if let id = currentExhibitID {
            announcedAway = nil
            if id != announcedID, let content = content(for: id) {
                announcedID = id
                onNewExhibit?(content)
            }
        } else if announcedID != nil {
            // Seen again after being out of view for a moment: told again. A
            // frame or two without a match (a flicker) does not count.
            let away = announcedAway ?? now
            announcedAway = away
            if now - away >= Self.awayBeforeRepeat { announcedID = nil; announcedAway = nil }
        }
        alsoInView = result.alsoInView.map(\.exhibitID).filter { $0 != currentExhibitID }
    }
}
