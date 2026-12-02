import CoreML
import Foundation
import SQLite3
import Vision
import VisitAdvisorKit

/// Developer compute profiles; `.all` is the production candidate.
enum ComputeProfile: String, CaseIterable, Identifiable, Sendable {
    case automatic, cpuOnly, cpuAndGPU, cpuAndNeuralEngine
    var id: String { rawValue }
    var units: MLComputeUnits {
        switch self {
        // Not .all: iOS does not allow GPU work in the background, so a
        // locked phone would stop recognising. CPU + Neural Engine work there.
        case .automatic: .cpuAndNeuralEngine
        case .cpuOnly: .cpuOnly
        case .cpuAndGPU: .cpuAndGPU
        case .cpuAndNeuralEngine: .cpuAndNeuralEngine
        }
    }
}

enum SearchProfile: String, CaseIterable, Identifiable, Sendable {
    case accelerate, metal
    var id: String { rawValue }
}

struct StageTimings: Sendable {
    var preprocessMs = 0.0, proposalMs = 0.0, encoderMs = 0.0, searchMs = 0.0, verificationMs = 0.0, totalMs = 0.0
    var modelCalls = 0
    /// Which view produced the top candidate: 1.0 = standard frame, else zoom fraction.
    var bestZoom = 1.0
    var zoomsChecked = 0
    var objectsFound = 0
    var chosenBy = "whole frame"
}

/// Same test the visitor-facing stability uses: above the floor, ahead of the
/// runner-up by the margin, and the exhibit's reference coverage is ready.
func isStrong(_ candidates: [ExhibitCandidate], policy: DecisionPolicy) -> Bool {
    guard let first = candidates.first, first.coverageReady else { return false }
    let profile = policy.profiles[first.profile.rawValue]
    guard profile?.enabled != false else { return false }
    let second = candidates.count > 1 ? candidates[1].score : 0
    return first.score >= (profile?.floor ?? policy.candidateFloor)
        && first.score - second >= (profile?.margin ?? policy.candidateMargin)
}

struct FrameResult: Sendable {
    let context: RecognitionContext
    let frameID: Int
    let captureTime: Double
    let candidates: [ExhibitCandidate]
    /// Other exhibits recognised on their own in the same frame (top candidate each).
    let alsoInView: [ExhibitCandidate]
    let decision: FrameDecision
    let timings: StageTimings
}

enum EngineError: LocalizedError {
    case modelMissing, invalidModelOutput, verifierUnavailable

    var errorDescription: String? {
        switch self {
        case .modelMissing: "The recognition model is not installed in this build."
        case .invalidModelOutput: "The recognition model produced an invalid result."
        case .verifierUnavailable: "Painting verification is unavailable."
        }
    }
}

/// Owns one validated package, the Core ML model and the search backend for
/// a whole session. A new package means a new engine (new generation), so a
/// prediction never mixes matrices, mappings or models.
actor RecognitionEngine {
    /// App-side extension of the server pipeline (see `recognize`).
    static let appPipelineID = "app-objects-v1"
    let package: VenuePackage
    let context: RecognitionContext
    private let model: MLModel
    private let search: any VectorSearchBackend
    private var referenceFeatures: [String: [Int: VALocalFeatures]] = [:]
    /// Zoom level that last produced a strong match; while it keeps matching,
    /// only that zoom is checked.
    private var lockedZoom: Double?

    init(package: VenuePackage, context: RecognitionContext,
         compute: ComputeProfile = .automatic, searchProfile: SearchProfile = .accelerate) throws {
        guard let url = Bundle.main.url(forResource: "DINOv2SmallCLS", withExtension: "mlmodelc") else {
            throw EngineError.modelMissing
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = compute.units
        model = try MLModel(contentsOf: url, configuration: configuration)
        self.package = package
        self.context = context
        switch searchProfile {
        case .accelerate: search = AccelerateExactSearch(matrix: package.matrix)
        case .metal: search = (try? MetalExactSearch(matrix: package.matrix)) ?? AccelerateExactSearch(matrix: package.matrix)
        }
        referenceFeatures = try Self.loadReferenceFeatures(package)
    }

    /// Loads all planar reference SIFT features once per package.
    private static func loadReferenceFeatures(_ package: VenuePackage) throws -> [String: [Int: VALocalFeatures]] {
        let local = package.manifest.localFeatures
        let points = try Data(contentsOf: package.directory.appending(path: local.pointsPath))
        let descriptors = try Data(contentsOf: package.directory.appending(path: local.descriptorsPath))
        var result: [String: [Int: VALocalFeatures]] = [:]
        for view in package.index.localViews {
            let p = points.subdata(in: (view.firstPoint * 8)..<((view.firstPoint + view.count) * 8))
            let d = descriptors.subdata(in: (view.firstPoint * 512)..<((view.firstPoint + view.count) * 512))
            result[view.exhibitID, default: [:]][view.viewIndex] = VALocalFeatures(
                points: p, descriptors: d, count: view.count, width: view.width, height: view.height)
        }
        return result
    }

    /// Runs the model once on zeros; scanning stays disabled until this passes.
    func warm() throws {
        _ = try embed([Float](repeating: 0, count: 3 * 224 * 224))
    }

    private func embed(_ tensor: [Float]) throws -> [Float] {
        let input = try MLMultiArray(shape: [1, 3, 224, 224], dataType: .float32)
        tensor.withUnsafeBufferPointer { source in
            let target = input.dataPointer.bindMemory(to: Float.self, capacity: tensor.count)
            target.update(from: source.baseAddress!, count: tensor.count)
        }
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["pixel_values": input]))
        guard let array = output.featureValue(for: "embedding")?.multiArrayValue, array.count == 384 else {
            throw EngineError.invalidModelOutput
        }
        let vector = (0..<array.count).map { Float(truncating: array[$0]) }
        do { return try normalizedQuery(vector, dimension: 384) } catch { throw EngineError.invalidModelOutput }
    }

    /// Scores one image region: fingerprint, exact search, and SIFT evidence
    /// for 2D artworks (they score only through geometry).
    private func score(_ region: RGBImage, box: NormalizedBox, timings: inout StageTimings) async throws -> [ExhibitCandidate] {
        let preprocessStart = Date()
        let tensor = CameraPreprocessing.modelInput(region)
        timings.preprocessMs += Date().timeIntervalSince(preprocessStart) * 1000
        let encoderStart = Date()
        let query = try embed(tensor)
        timings.modelCalls += 1
        timings.encoderMs += Date().timeIntervalSince(encoderStart) * 1000
        let searchStart = Date()
        let rows = try await search.scores(for: query)
        timings.searchMs += Date().timeIntervalSince(searchStart) * 1000
        var evidence: [String: PlanarEvidence] = [:]
        let planar = package.index.exhibits.values.filter { $0.profile == .planar }.map(\.id).sorted()
        if !planar.isEmpty {
            let verificationStart = Date()
            let local = try VAOpenCVBridge.describeRGB(Data(region.pixels), width: region.width, height: region.height)
            for id in planar {
                var best = PlanarEvidence(score: 0, viewIndex: 0)
                for (viewIndex, reference) in (referenceFeatures[id] ?? [:]).sorted(by: { $0.key < $1.key }) {
                    let result = try VAOpenCVBridge.evidence(forQuery: local, reference: reference)
                    let score = result.score >= 0.4 ? Float(result.score) : 0
                    if score > best.score { best = PlanarEvidence(score: score, viewIndex: viewIndex) }
                }
                evidence[id] = best
            }
            timings.verificationMs += Date().timeIntervalSince(verificationStart) * 1000
        }
        return ExhibitRanker.candidates(rowScores: rows, index: package.index, box: box, planarEvidence: evidence)
    }

    /// Recognition for one 512x512 frame.
    ///
    /// Server pipeline (`pipelineContractID`): whole frame (+ OpenCV proposals
    /// when the policy enables them), one ranking for the whole frame.
    ///
    /// App extension (`appPipelineID`): Apple Vision finds up to three separate
    /// objects; each is fingerprinted and judged on its own (floor and margin
    /// per object), so two different exhibits in view no longer cancel each
    /// other out. The visitor's target is the strong object nearest the centre;
    /// other strong objects are reported as "also in view". When no object is
    /// strong on its own, the whole-frame ranking decides, as on the server.
    func recognize(frame: RGBImage, zooms: [(fraction: Double, image: RGBImage)] = [],
                   frameID: Int, captureTime: Double) async throws -> FrameResult {
        let started = Date()
        func elapsed() -> Double { Date().timeIntervalSince(started) * 1000 }
        var timings = StageTimings()
        let policy = package.policy
        if CameraPreprocessing.isUnreadable(frame) {
            timings.totalMs = elapsed()
            return FrameResult(context: context, frameID: frameID, captureTime: captureTime,
                               candidates: [], alsoInView: [], decision: .unreadable, timings: timings)
        }
        let budget = Double(policy.inferenceBudgetMs)
        var budgetExceeded = false

        // 1. Whole frame (and server proposals when enabled).
        var boxes: [NormalizedBox] = [.fullFrame]
        if policy.objectRegions {
            let proposalStart = Date()
            let small = PillowResample.resize(frame, width: 224, height: 224, filter: .bilinear)
            let found = try VAOpenCVBridge.proposals(forRGB224: Data(small.pixels), maximum: 2)
            boxes += found.map {
                NormalizedBox(x0: $0[0].floatValue, y0: $0[1].floatValue, x1: $0[2].floatValue, y1: $0[3].floatValue)
            }
            timings.proposalMs += Date().timeIntervalSince(proposalStart) * 1000
        }
        var whole: [[ExhibitCandidate]] = []
        for box in boxes {
            if elapsed() >= budget { budgetExceeded = true; break }
            let region = box == .fullFrame ? frame : CameraPreprocessing.crop(frame, box: box)
            let scored = try await score(region, box: box, timings: &timings)
            whole.append(scored)
        }

        // 2. Separate objects (Apple Vision), each judged on its own.
        let regionStart = Date()
        let objectBoxes = ObjectRegions.find(in: frame)
        timings.proposalMs += Date().timeIntervalSince(regionStart) * 1000
        var perObject: [[ExhibitCandidate]] = []
        for box in objectBoxes {
            if elapsed() >= budget { budgetExceeded = true; break }
            let scored = try await score(CameraPreprocessing.crop(frame, box: box), box: box, timings: &timings)
            perObject.append(ExhibitRanker.merge([scored]))
        }
        timings.objectsFound = objectBoxes.count
        let strongObjects = perObject.filter { isStrong($0, policy: policy) }
            .sorted { distanceToCentre($0[0].box) < distanceToCentre($1[0].box) }

        // 3. Glasses zoom crops, only when nothing is strong yet.
        var zoomOf: [String: Double] = [:]
        var zoomsToRun = zooms
        if !strongObjects.isEmpty || isStrong(ExhibitRanker.merge(whole), policy: policy) {
            zoomsToRun = []
            lockedZoom = nil
        } else if let locked = lockedZoom, let zoom = zooms.first(where: { $0.fraction == locked }) {
            zoomsToRun = [zoom]
        }
        for zoom in zoomsToRun where !budgetExceeded {
            if elapsed() >= budget { budgetExceeded = true; break }
            let found = try await score(zoom.image, box: .fullFrame, timings: &timings)
            let before = ExhibitRanker.merge(whole, limit: Int.max)
            for candidate in found where candidate.score > (before.first { $0.exhibitID == candidate.exhibitID }?.score ?? -1) {
                zoomOf[candidate.exhibitID] = zoom.fraction
            }
            whole.append(found)
        }

        // 4. Choose the target.
        let wholeRanking = ExhibitRanker.merge(whole)
        var candidates: [ExhibitCandidate]
        var alsoInView: [ExhibitCandidate] = []
        if let target = strongObjects.first {
            candidates = target
            var seen: Set<String> = [target[0].exhibitID]
            for other in strongObjects.dropFirst() where seen.insert(other[0].exhibitID).inserted {
                alsoInView.append(other[0])
            }
            timings.chosenBy = "object"
        } else {
            candidates = wholeRanking
            timings.chosenBy = "whole frame"
        }
        if let top = candidates.first { timings.bestZoom = zoomOf[top.exhibitID] ?? 1.0 }
        if !zooms.isEmpty {
            // Keep the winning zoom only while it gives a strong match.
            lockedZoom = isStrong(candidates, policy: policy) && timings.bestZoom < 1 ? timings.bestZoom : nil
        }
        budgetExceeded = budgetExceeded || elapsed() > budget
        timings.totalMs = elapsed()
        timings.zoomsChecked = zoomsToRun.count
        return FrameResult(
            context: context, frameID: frameID, captureTime: captureTime, candidates: candidates,
            alsoInView: alsoInView,
            decision: decide(candidates, policy: policy, budgetExceeded: budgetExceeded), timings: timings)
    }

    private func distanceToCentre(_ box: NormalizedBox) -> Float {
        let x = (box.x0 + box.x1) / 2 - 0.5, y = (box.y0 + box.y1) / 2 - 0.5
        return (x * x + y * y).squareRoot()
    }
}


// MARK: - Reading labels (offline)

/// Reads labels and plaques in camera frames with Apple Vision (on device) and
/// matches the words to the venue's objects: name, maker and the label text
/// read from the admin's photo. Used when the image match is unsure.
final class LabelReader: @unchecked Sendable {  // immutable after init
    private struct Entry {
        let id: String
        let name: Set<String>
        let maker: Set<String>
        let label: Set<String>
    }

    private let entries: [Entry]
    private static let ignored: Set<String> = [
        "the", "and", "with", "from", "for", "van", "von", "der", "den", "het", "een", "des", "les",
        "une", "und", "die", "das", "museum", "collection", "collectie", "oil", "canvas", "panel",
        "paper", "olieverf", "doek", "loan", "bruikleen", "inv", "gift", "schenking",
    ]

    init(package: VenuePackage) {
        let labels = Self.labels(in: package)
        entries = package.index.exhibits.values.map { exhibit in
            Entry(id: exhibit.id, name: Self.words(exhibit.name), maker: Self.words(exhibit.creator ?? ""),
                  label: Self.words(labels[exhibit.id] ?? ""))
        }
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

    var isUseful: Bool { entries.contains { !$0.name.isEmpty || !$0.label.isEmpty } }

    /// Lowercased words without accents, at least 3 letters, minus filler words.
    static func words(_ text: String) -> Set<String> {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        let parts = folded.components(separatedBy: CharacterSet.alphanumerics.inverted)
        return Set(parts.filter { $0.count >= 3 && !ignored.contains($0) && !$0.allSatisfy(\.isNumber) })
    }

    /// Words of all text Vision finds in the image (accurate mode, no autocorrect
    /// so names stay as written).
    func read(_ image: RGBImage) -> Set<String> {
        guard let cgImage = ObjectRegions.cgImage(image) else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US", "nl-NL", "de-DE", "fr-FR"]
        request.minimumTextHeight = 0.015
        do { try VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request]) } catch { return [] }
        let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        return Self.words(text)
    }

    /// The one object the visible words clearly point to, or nil. Needs most of
    /// the name (at least two words, or one long word), or the name plus the
    /// maker, or four words of its label; a tie between objects gives nil.
    func match(_ seen: Set<String>) -> String? {
        guard !seen.isEmpty else { return nil }
        var scored: [(id: String, score: Double)] = []
        for entry in entries {
            let nameHits = entry.name.intersection(seen)
            let makerHits = entry.maker.intersection(seen).count
            let labelHits = entry.label.intersection(seen).count
            let coverage = entry.name.isEmpty ? 0 : Double(nameHits.count) / Double(entry.name.count)
            let byName = coverage >= 0.6 && (nameHits.count >= 2 || nameHits.contains { $0.count >= 6 })
            let byNameAndMaker = !nameHits.isEmpty && makerHits >= 1
            let byLabel = labelHits >= 4
            guard byName || byNameAndMaker || byLabel else { continue }
            scored.append((entry.id, coverage * 2 + Double(makerHits) * 0.5 + Double(labelHits) * 0.25))
        }
        let ranked = scored.sorted { $0.score > $1.score }
        guard let best = ranked.first else { return nil }
        if ranked.count > 1, ranked[1].score >= best.score - 0.25 { return nil }
        return best.id
    }
}
