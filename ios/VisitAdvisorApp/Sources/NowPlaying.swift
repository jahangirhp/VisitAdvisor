import Combine
import MediaPlayer
import UIKit

/// The guide on the lock screen, Control Center and Dynamic Island, like a
/// music player: what it is saying (exhibit, venue) with Play/Pause and Stop.
/// The same commands come from headphones and, over Bluetooth, from a tap on
/// the glasses.
@MainActor
final class NowPlaying {
    private weak var narrator: Narrator?
    private let venueName: String
    private var subscriptions: Set<AnyCancellable> = []
    private var targets: [(MPRemoteCommand, Any)] = []

    init(narrator: Narrator, venueName: String) {
        self.narrator = narrator
        self.venueName = venueName
        let center = MPRemoteCommandCenter.shared()
        add(center.playCommand) { $0.play() }
        add(center.pauseCommand) { $0.pause() }
        add(center.togglePlayPauseCommand) { $0.togglePlayPause() }
        add(center.stopCommand) { $0.stop() }
        for unused in [center.nextTrackCommand, center.previousTrackCommand,
                       center.skipForwardCommand, center.skipBackwardCommand,
                       center.changePlaybackPositionCommand] {
            unused.isEnabled = false
        }
        Publishers.CombineLatest4(narrator.$phase, narrator.$isPaused, narrator.$current, narrator.$guidePaused)
            .receive(on: RunLoop.main)
            .sink { [weak self] phase, paused, current, guidePaused in
                self?.update(phase: phase, paused: paused, exhibit: current, guidePaused: guidePaused)
            }
            .store(in: &subscriptions)
    }

    func close() {
        for (command, target) in targets { command.removeTarget(target) }
        targets = []
        subscriptions = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }

    private func add(_ command: MPRemoteCommand, _ action: @escaping @MainActor (Narrator) -> Void) {
        command.isEnabled = true
        // Remote commands are delivered on the main thread.
        let target = command.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let narrator = self?.narrator else { return MPRemoteCommandHandlerStatus.noActionableNowPlayingItem }
                action(narrator)
                return .success
            }
        }
        targets.append((command, target))
    }

    private func update(phase: Narrator.Phase, paused: Bool, exhibit: ExhibitContent?, guidePaused: Bool) {
        let title: String
        let detail: String
        var playing = false
        switch phase {
        case .telling:
            title = exhibit?.name ?? "Exhibit story"
            detail = paused ? "Paused" : "Telling the story"
            playing = !paused
        case .asking:
            title = exhibit?.name ?? "Exhibit"
            detail = paused ? "Paused" : "Hear its story? Say yes or no"
            playing = !paused
        case .speaking:
            title = "VisitAdvisor guide"
            detail = paused ? "Paused" : "Speaking"
            playing = !paused
        case .idle:
            title = guidePaused ? "Guide paused" : (exhibit?.name ?? "Guide on")
            detail = guidePaused ? "Say “resume guide” to continue"
                : exhibit == nil ? "Look at an exhibit" : "Press play to hear its story"
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: detail,
            MPMediaItemPropertyAlbumTitle: venueName,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let icon = Self.artwork { info[MPMediaItemPropertyArtwork] = icon }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
    }

    /// A simple drawn badge (no image assets needed).
    private static let artwork: MPMediaItemArtwork? = {
        let size = CGSize(width: 300, height: 300)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let symbol = UIImage(systemName: "building.columns.fill",
                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 140, weight: .regular))?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
            symbol?.draw(in: CGRect(x: 70, y: 75, width: 160, height: 150))
        }
        return MPMediaItemArtwork(boundsSize: size) { _ in image }
    }()
}
