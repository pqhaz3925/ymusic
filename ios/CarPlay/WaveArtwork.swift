import MediaPlayer
import UIKit

/// One local, silent loop. System views decide whether to request motion or the still.
/// CarPlay lists are static and use the matching preview directly.
enum WaveArtwork {
    static let animated: MPMediaItemAnimatedArtwork? = {
        guard MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork),
              let movie = Bundle.main.url(forResource: "MyWave", withExtension: "mp4"),
              let preview = Bundle.main.url(forResource: "MyWave", withExtension: "jpg") else { return nil }
        return MPMediaItemAnimatedArtwork(artworkID: "ymusic.my-wave.square.v1",
            previewImageRequestHandler: { _ in UIImage(contentsOfFile: preview.path) },
            videoAssetFileURLRequestHandler: { _ in movie })
    }()
}
