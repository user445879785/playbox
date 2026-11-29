import SwiftUI

struct TorrentPlaybackView: View {
    @ObservedObject var engine: TorrentEngine
    let item: MetaPreview
    let subtitles: [AddonSubtitle]
    let selectedSubtitle: AddonSubtitle?

    @Environment(\.dismiss) private var dismiss
    @State private var streamURL: URL?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let streamURL {
                // The local stream server (http://127.0.0.1) blocks reads until
                // pieces arrive and follows read offsets itself, so time-based
                // priority updates and seek pre-buffering only apply to the
                // growing-file fallback.
                let followsPlayback = streamURL.isFileURL
                VLCLocalTrackedPlayerView(
                    url: streamURL,
                    item: item,
                    subtitles: subtitles,
                    selectedSubtitle: selectedSubtitle,
                    bufferedProgress: engine.bufferedProgress,
                    playbackDiagnostics: engine.playbackDiagnostics,
                    onPlaybackPosition: followsPlayback ? { seconds, duration in
                        engine.reportPlaybackPosition(seconds: seconds, duration: duration)
                    } : nil,
                    prepareSeek: followsPlayback ? { position in
                        await engine.prepareSeek(to: position)
                    } : nil,
                    onPlaybackEvent: { event in
                        engine.recordPlaybackEvent(event)
                    }
                )
                .ignoresSafeArea()
            } else {
                VStack(spacing: 11) {
                    if case .failed = engine.state {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 44))
                            .foregroundStyle(.orange)
                            .padding(.bottom, 2)
                    } else {
                        SegmentedLoadingSpinner()
                            .frame(width: 68, height: 68)
                            .padding(.bottom, 2)
                    }

                    Text("Cache loading")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))

                    Text(String(format: "%.1f%%", engine.cacheProgress * 100))
                        .font(.system(size: 27, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText(value: engine.cacheProgress))
                        .animation(.easeOut(duration: 0.18), value: engine.cacheProgress)
                        .foregroundStyle(.white)

                    Text(formatSpeed(engine.downloadSpeed))
                        .font(.system(size: 14, weight: .medium))
                        .monospacedDigit()
                        .contentTransition(.numericText(value: engine.downloadSpeed))
                        .animation(.easeOut(duration: 0.18), value: engine.downloadSpeed)
                        .foregroundStyle(.white.opacity(0.9))

                    Text(statusTitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.76))

                    Text(downloadedText)
                        .font(.system(size: 13))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(.easeOut(duration: 0.18), value: engine.receivedBytes)
                        .foregroundStyle(.white.opacity(0.84))

                    Text(engine.diagnosticText)
                        .font(.system(size: 10.5))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white.opacity(0.56))
                        .lineLimit(4)
                        .frame(maxWidth: 350)
                        .padding(.top, 3)

                    Button("Close") {
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .font(.system(size: 14, weight: .medium))
                    .padding(.top, 5)
                }
                .padding(.horizontal, 24)
            }
        }
        .overlay {
            if streamURL != nil, case .failed(let message) = engine.state {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                    Text("Torrent source stopped").font(.headline)
                    Text(message).font(.subheadline).multilineTextAlignment(.center)
                    Button("Choose another source") { dismiss() }
                        .buttonStyle(.borderedProminent)
                }
                .foregroundStyle(.white)
                .padding(24)
                .background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 18))
                .padding(24)
            }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        // `initial: true` also covers a stream that became ready before this
        // view subscribed, so the player cannot miss the handoff.
        .onChange(of: engine.state, initial: true) { _, state in
            adoptStream(from: state)
        }
        .onDisappear {
            // Unblock any VLC read that is waiting for pieces before the player
            // and the torrent job tear down, so closing is instant.
            engine.stopStreaming()
        }
    }

    private func adoptStream(from state: TorrentEngine.EngineState) {
        guard streamURL == nil, case .ready(let url) = state else { return }
        streamURL = url
    }

    private static let speedFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter
    }()

    private static let sizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private func formatSpeed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 0 else { return "0 B/s" }
        return Self.speedFormatter.string(fromByteCount: Int64(bytesPerSecond)) + "/s"
    }

    /// e.g. "Downloaded 12.4 MB of 1.8 GB (0.69%) · 2 peers"
    private var downloadedText: String {
        let formatter = Self.sizeFormatter
        let received = max(engine.receivedBytes, Int64(engine.progress * Double(engine.fileSize)))
        var text = "Downloaded " + formatter.string(fromByteCount: received)
        if engine.fileSize > 0 {
            let percent = min(100, Double(received) / Double(engine.fileSize) * 100)
            text += " of " + formatter.string(fromByteCount: engine.fileSize) + String(format: " (%.2f%%)", percent)
        }
        return text + " · \(engine.peerCount) peers"
    }

    private var statusTitle: String {
        switch engine.state {
        case .idle:
            return "Preparing stream…"
        case .resolving:
            return "Finding torrent metadata…"
        case .downloading:
            return engine.cacheProgress >= 0.70
                ? "Finalizing playback cache…"
                : "Buffering video…"
        case .ready:
            return "Opening player…"
        case .failed(let message):
            return message
        }
    }
}

private struct SegmentedLoadingSpinner: View {
    private let segmentCount = 12

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.04)) { context in
            let phase = Int(context.date.timeIntervalSinceReferenceDate * 12.0) % segmentCount

            ZStack {
                ForEach(0..<segmentCount, id: \.self) { index in
                    Capsule(style: .continuous)
                        .fill(.white)
                        .frame(width: 5.5, height: 16)
                        .opacity(opacity(for: index, phase: phase))
                        .offset(y: -22)
                        .rotationEffect(.degrees(Double(index) * 360.0 / Double(segmentCount)))
                }
            }
        }
    }

    private func opacity(for index: Int, phase: Int) -> Double {
        let distance = (index - phase + segmentCount) % segmentCount
        return max(0.12, 1.0 - Double(distance) * 0.075)
    }
}
