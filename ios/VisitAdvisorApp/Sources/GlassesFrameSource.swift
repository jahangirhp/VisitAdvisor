import Accelerate
import CoreGraphics
import CoreMedia
import Foundation
import MWDATCamera
import MWDATCore
import UIKit
import VideoToolbox
import VisitAdvisorKit

/// Ray-Ban Meta camera as a recognition frame source (Meta Wearables DAT).
///
/// Lifecycle: DeviceSession (Bluetooth LE) -> started -> camera permission
/// (granted in the Meta AI app) -> `addCamera` -> stream over the glasses'
/// Wi-Fi. Raw (decoded) 720x1280 frames at 15 fps are sampled at the same 3 Hz
/// as the phone camera and converted into the same 512 contract frame, so the
/// recognition engine is unchanged. The glasses have no viewfinder: the
/// visitor's head is the aim, and the recognized region is the centre square.
@MainActor
final class GlassesFrameSource: ObservableObject, FrameSource {
    enum GlassesError: LocalizedError {
        case notRegistered, noGlasses, sessionTimeout, permissionDenied, cameraUnavailable
        case stream(String)

        var errorDescription: String? {
            switch self {
            case .notRegistered: "Connect your glasses in VisitAdvisor first (it opens the Meta AI app)."
            case .noGlasses: "No glasses found. Put on your Ray-Ban Meta glasses and make sure they are connected in Meta AI."
            case .sessionTimeout: "The glasses did not respond. Check they are on, worn, and charged."
            case .permissionDenied: "Camera access for VisitAdvisor was not allowed in the Meta AI app."
            case .cameraUnavailable: "The glasses camera is not available right now."
            case .stream(let message): message
            }
        }
    }

    /// Centre crops checked in addition to the standard frame (fraction of the short side).
    nonisolated static let zoomFractions: [Double] = [0.55, 0.35]

    /// Latest preview image, throttled; shown full screen in place of the phone preview.
    @Published private(set) var preview: UIImage?
    @Published private(set) var streamState: StreamState = .stopped
    @Published private(set) var sessionState: DeviceSessionState = .idle

    private let link: GlassesLink
    private var configuration: StreamConfiguration
    private let sampler = FrameSampler(samplesPerSecond: 5)
    private let previewGate = RateGate(perSecond: 12)
    /// Conversion runs here, never on the SDK's frame callback, so the video
    /// feed keeps flowing; a frame arriving while one is converting is skipped.
    private let work = DispatchQueue(label: "glasses.frames", qos: .userInitiated)
    private let busy = BusyFlag()
    /// Every decoded glasses frame while recording (VA Capture).
    nonisolated let recorder = FrameTap()
    private var session: DeviceSession?
    private var camera: MWDATCamera.Camera?
    private let sessionTokens = ListenerTokenBag()
    private let streamTokens = ListenerTokenBag()

    init(link: GlassesLink) {
        self.link = link
        // 720x1280 at 7 fps: recognition samples 5 per second, so a faster
        // stream would only cost glasses battery and heat. HEVC, not raw: the
        // SDK pauses a raw stream as soon as the phone locks ("Paused — tap
        // the glasses"), while HEVC keeps streaming in the background. The SDK
        // decodes it in the foreground; when locked we decode it ourselves.
        self.configuration = StreamConfiguration(videoCodec: .hvc1, resolution: .high, frameRate: 7)
        let center = NotificationCenter.default
        lifecycle = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.background.set(true) }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.background.set(false)
                    self?.resumeIfPaused()
                }
            },
        ]
    }

    deinit {
        lifecycle.forEach(NotificationCenter.default.removeObserver)
    }

    /// The app is in the background (phone locked): frames are decoded here.
    private let background = SharedFlag()
    private let decoder = HEVCDecoder()
    nonisolated(unsafe) private var lifecycle: [NSObjectProtocol] = []

    /// A paused stream or session (phone was locked with an older stream, a
    /// tap on the glasses, a brief glasses hiccup) starts again by itself when
    /// the app is back in front, and from the Resume button.
    func resumeIfPaused() {
        if session?.state == .paused { session?.resume() }
        if streamState == .paused, let camera { camera.stream.start() }
    }

    func prepare() async throws {
        guard link.isRegistered else { throw GlassesError.notRegistered }
        if !link.hasActiveDevice {
            // Not worn yet: wait (the visitor may put them on after starting).
            onWaiting?()
            for await active in link.$hasActiveDevice.values where active { break }
            try Task.checkCancellation()
        }
        if session == nil { try await startSession() }
        guard let session, session.state == .started else { throw GlassesError.sessionTimeout }

        // Silent query first; requesting switches to the Meta AI app and back.
        if try await link.wearables.checkPermissionStatus(.camera) != .granted {
            guard try await link.wearables.requestPermission(.camera) == .granted else {
                throw GlassesError.permissionDenied
            }
        }
        guard camera == nil else { return }
        guard let camera = try session.addCamera(config: configuration) else { throw GlassesError.cameraUnavailable }
        self.camera = camera
        observe(camera.stream)
    }

    func frames() -> AsyncStream<CameraFrame> { sampler.makeStream() }

    func start() {
        guard let camera else { return }
        streamState = .starting
        camera.stream.start()
    }

    /// Stops the stream and ends the device session so the glasses can sleep and
    /// the phone can leave the glasses' Wi-Fi network.
    func stop() {
        watchdog?.cancel()
        watchdog = nil
        decoder.reset()
        sampler.finish()
        camera?.stop()
        camera = nil
        streamTokens.clear()
        session?.stop()
        session = nil
        sessionTokens.clear()
        preview = nil
        streamState = .stopped
    }

    // MARK: - Session

    private func startSession() async throws {
        let session: DeviceSession
        do {
            session = try link.wearables.createSession(deviceSelector: link.deviceSelector)
        } catch {
            if error == .notRegistered { throw GlassesError.notRegistered }
            throw GlassesError.stream(error.localizedDescription)
        }
        self.session = session
        session.statePublisher.listen { [weak self] state in
            Task { @MainActor in self?.sessionChanged(state) }
        }.store(in: sessionTokens)
        session.errorPublisher.listen { [weak self] error in
            Task { @MainActor in self?.failed(error.localizedDescription) }
        }.store(in: sessionTokens)

        let states = session.stateStream()
        try session.start()
        let started = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await state in states {
                    if state == .started { return true }
                    if state == .stopped { return false }
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(20))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if !started {
            stop()
            throw GlassesError.sessionTimeout
        }
    }

    private func sessionChanged(_ state: DeviceSessionState) {
        sessionState = state
        if state == .paused, !background.isSet {
            // Not a visitor action: keep the guide running.
            session?.resume()
        }
        if state == .stopped, session != nil {
            stop()
            onInterrupted?("The glasses disconnected.")
        }
    }

    // MARK: - Stream

    /// Called when the stream or session ends on its own (glasses removed, out of range, error).
    var onInterrupted: ((String) -> Void)?
    /// Called when starting has to wait for the glasses to be worn.
    var onWaiting: (() -> Void)?

    private func observe(_ stream: MWDATCamera.Stream) {
        stream.statePublisher.listen { [weak self] state in
            Task { @MainActor in self?.streamChanged(state) }
        }.store(in: streamTokens)
        stream.errorPublisher.listen { [weak self] error in
            Task { @MainActor in self?.failed(error.localizedDescription) }
        }.store(in: streamTokens)
        let sampler = sampler, previewGate = previewGate, work = work, busy = busy, recorder = recorder
        let background = background, decoder = decoder
        let frameCount = frameCount
        stream.videoFramePublisher.listen { [weak self] frame in
            // Every frame goes to one serial queue, in order: compressed (HEVC)
            // frames depend on the ones before, so none may be skipped there.
            decoder.queue.async {
                if !background.isSet, !decoder.orientationKnown, let sdkImage = frame.makeUIImage() {
                    // Same upright picture as the SDK's own images.
                    decoder.orientation = sdkImage.imageOrientation
                    decoder.orientationKnown = true
                }
                guard let image = decoder.decode(frame.sampleBuffer) ?? (background.isSet ? nil : frame.makeUIImage())
                else { return }
                frameCount.add()
                let showPreview = !background.isSet && previewGate.admit()
                let wantSample = !busy.isSet && sampler.wouldAdmit()
                if recorder.isActive { recorder.deliver(image) }
                if showPreview {
                    Task { @MainActor in self?.preview = image }
                }
                guard wantSample, busy.trySet() else { return }
                work.async {
                    defer { busy.clear() }
                    guard let sample = sampler.admit(), let rgb = Self.rgbImage(from: image) else { return }
                    // The glasses' lens is wide: also look at tighter centre crops,
                    // cut from the full-resolution frame so distant exhibits keep
                    // real detail (35% of 720 px is still ~250 px > 224).
                    let zooms = Self.zoomFractions.map { ($0, CameraPreprocessing.centreZoom(rgb, fraction: $0)) }
                    sampler.yield(CameraFrame(id: sample.id, captureTime: sample.time,
                                              image: CameraPreprocessing.frame(from: rgb), zooms: zooms))
                }
            }
        }.store(in: streamTokens)
    }

    /// Frames turned into pictures since the stream started.
    private let frameCount = FrameCounter()
    private var watchdog: Task<Void, Never>?

    private func streamChanged(_ state: StreamState) {
        streamState = state
        if state == .streaming, configuration.videoCodec == .hvc1 {
            // Safety net: if no picture comes out of the compressed stream,
            // fall back to the uncompressed one (works in front; pauses when locked).
            let before = frameCount.value
            watchdog?.cancel()
            watchdog = Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self, self.streamState == .streaming,
                      self.frameCount.value == before else { return }
                self.switchToRaw()
            }
        }
        // `.paused` = a cap-touch tap on the glasses; frames stop until the next tap.
        if state == .stopped, camera != nil {
            camera = nil
            streamTokens.clear()
            onInterrupted?("The glasses camera stopped.")
        }
    }

    private func switchToRaw() {
        guard let session, configuration.videoCodec == .hvc1 else { return }
        configuration = StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 7)
        camera?.stop()
        camera = nil
        streamTokens.clear()
        guard let camera = try? session.addCamera(config: configuration) else {
            onInterrupted?("The glasses camera did not start.")
            return
        }
        self.camera = camera
        observe(camera.stream)
        start()
    }

    private func failed(_ message: String) {
        onInterrupted?(message)
    }

    // MARK: - Pixels

    /// Draws a decoded frame into an sRGB RGBA bitmap and drops alpha. Orientation
    /// is applied so the model sees the scene upright, as the wearer does.
    nonisolated static func rgbImage(from image: UIImage) -> RGBImage? {
        guard let cgImage = image.cgImage else { return nil }
        let upright = image.imageOrientation == .up
        let width = upright ? cgImage.width : Int(image.size.width * image.scale)
        let height = upright ? cgImage.height : Int(image.size.height * image.scale)
        guard width > 0, height > 0 else { return nil }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            context.interpolationQuality = .none
            if upright {
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            } else {
                UIGraphicsPushContext(context)
                context.translateBy(x: 0, y: CGFloat(height))
                context.scaleBy(x: 1, y: -1)
                image.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
                UIGraphicsPopContext()
            }
            return true
        }
        guard drawn else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 3)
        let status = rgba.withUnsafeMutableBytes { input in
            pixels.withUnsafeMutableBytes { output -> vImage_Error in
                var source = vImage_Buffer(data: input.baseAddress, height: vImagePixelCount(height),
                                           width: vImagePixelCount(width), rowBytes: width * 4)
                var destination = vImage_Buffer(data: output.baseAddress, height: vImagePixelCount(height),
                                                width: vImagePixelCount(width), rowBytes: width * 3)
                return vImageConvert_RGBA8888toRGB888(&source, &destination, vImage_Flags(kvImageNoFlags))
            }
        }
        guard status == kvImageNoError else { return nil }
        return RGBImage(width: width, height: height, pixels: pixels)
    }
}


/// Thread-safe counter of delivered frames.
final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

/// Thread-safe on/off flag (read from SDK callbacks).
final class SharedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set(_ newValue: Bool) { lock.withLock { value = newValue } }
}

/// Decodes the glasses' HEVC frames (the SDK stops decoding when the phone
/// locks, so the app always decodes them itself). Runs on its own serial queue, one frame at a time
/// and in order. iOS takes the hardware decoder away from background apps, so
/// a failed session is rebuilt, preferring the software decoder; until the
/// next key frame arrives nothing comes out (about a second).
final class HEVCDecoder: @unchecked Sendable {  // used on `queue` only, except `reset`/`orientation`
    let queue = DispatchQueue(label: "glasses.decode", qos: .userInitiated)
    /// Same orientation as the SDK's own images, so recognition sees the same picture.
    var orientation: UIImage.Orientation = .up
    var orientationKnown = false
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    private var needsReset = false
    private let lock = NSLock()

    func reset() { lock.withLock { needsReset = true } }

    func decode(_ sample: CMSampleBuffer) -> UIImage? {
        if lock.withLock({ defer { needsReset = false }; return needsReset }) { invalidate() }
        // A stream that is not compressed already carries the picture.
        let pixels: CVPixelBuffer
        if let image = CMSampleBufferGetImageBuffer(sample) {
            pixels = image
        } else {
            guard let decoded = decompress(sample) else { return nil }
            pixels = decoded
        }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image)
        return image.map { UIImage(cgImage: $0, scale: 1, orientation: orientation) }
    }

    private func decompress(_ sample: CMSampleBuffer) -> CVPixelBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sample) else { return nil }
        if session == nil || format.map({ !CMFormatDescriptionEqual($0, otherFormatDescription: description) }) ?? true {
            makeSession(description)
        }
        guard let session else { return nil }
        var output: CVPixelBuffer?
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            status, _, imageBuffer, _, _ in
            if status == noErr { output = imageBuffer }
        }
        if status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr
            || status == kVTVideoDecoderNotAvailableNowErr {
            invalidate()  // rebuilt on the next frame
        }
        return output
    }

    private func makeSession(_ description: CMFormatDescription) {
        invalidate()
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
        ]
        // Software decoding: allowed in the background, and 7 frames a second
        // of 720p is light work.
        let specification: [String: Any] = ["EnableHardwareAcceleratedVideoDecoder": false]
        var created: VTDecompressionSession?
        var status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: description,
            decoderSpecification: specification as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &created)
        if status != noErr {
            status = VTDecompressionSessionCreate(
                allocator: nil, formatDescription: description, decoderSpecification: nil,
                imageBufferAttributes: attributes as CFDictionary,
                outputCallback: nil, decompressionSessionOut: &created)
        }
        guard status == noErr, let created else { return }
        session = created
        format = description
    }

    private func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
    }
}
