import Foundation

/// The active torrent's swarm numbers, for Settings → Network diagnostics.
@MainActor
final class TorrentLiveStats: ObservableObject {
    static let shared = TorrentLiveStats()

    @Published private(set) var isActive = false
    @Published private(set) var peers = 0
    @Published private(set) var bytesPerSecond: Double = 0
    @Published private(set) var details = "No torrent is playing or downloading."

    func update(peers: Int, bytesPerSecond: Double, details: String) {
        isActive = true
        self.peers = peers
        self.bytesPerSecond = bytesPerSecond
        self.details = details
    }

    func finish(_ message: String) {
        isActive = false
        peers = 0
        bytesPerSecond = 0
        details = message
    }
}
