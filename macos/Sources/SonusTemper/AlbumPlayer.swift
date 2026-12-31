import Combine
import SwiftUI

@MainActor
struct AlbumPlayer: View {
    let album: AlbumSource?
    let tracks: [LibraryListing.Source]
    let covers: [StudioAssets.Cover]
    @ObservedObject var model: StudioModel
    let active: Bool
    let playTrack: (LibraryListing.Source) -> Void
    let moveTrack: (Int) -> Void
    let canMoveTrack: (Int) -> Bool
    @AppStorage("nativeAlbumVisualizer") private var mode = AlbumVisualizerMode.oscilloscope
    let showFullScreen: () -> Void

    private var cover: StudioAssets.Cover? {
        covers.first { $0.name == model.settings.cover } ?? covers.first
    }

    var body: some View {
        if album != nil || model.source != nil {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 18) {
                    artwork.frame(width: 200)
                    listening.frame(minWidth: 420, maxWidth: .infinity)
                }
                VStack(alignment: .leading, spacing: 14) {
                    artwork
                    listening
                }
            }
            if !tracks.isEmpty, album != nil {
                Text("Tracks").font(.headline)
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                        trackRow(track, index: index)
                    }
                }
            }
        } else {
            Text("Choose an album or open a WAV to listen.")
                .foregroundStyle(.secondary)
        }
    }

    private var artwork: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if let cover {
                    CoverThumbnail(path: cover.path, size: 192)
                        .accessibilityLabel("Album artwork")
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 42))
                        .foregroundStyle(.secondary)
                        .frame(width: 192, height: 192)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityHidden(true)
                }
            }
            Text(album == nil ? (model.review?.name ?? model.source?.deletingPathExtension().lastPathComponent ?? "") :
                    (model.settings.album.isEmpty ? album?.url.lastPathComponent ?? "" : model.settings.album))
                .font(.title2.bold())
            if let album {
                let artist = model.settings.albumArtist.isEmpty ? model.settings.artist : model.settings.albumArtist
                Text(artist.isEmpty ? album.url.deletingLastPathComponent().lastPathComponent : artist)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var listening: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Menu {
                    ForEach(AlbumVisualizerMode.allCases, id: \.self) { item in
                        Button {
                            mode = item
                        } label: {
                            if item == mode {
                                Label(item.rawValue, systemImage: "checkmark")
                            } else {
                                Text(item.rawValue)
                            }
                        }
                    }
                } label: {
                    Label(mode.rawValue, systemImage: "waveform")
                }
                .fixedSize()
                .accessibilityLabel("Visualizer")
                .accessibilityValue(mode.rawValue)
                Spacer()
                Button(action: showFullScreen) {
                    Label("Full Screen Visualizer", systemImage: "arrow.up.left.and.arrow.down.right")
                        .labelStyle(.iconOnly)
                }
            }
            if active {
                AlbumVisualizer(telemetry: model.playback, mode: mode, playing: model.isPlaying)
                    .frame(height: 192)
            } else {
                Color.clear.frame(height: 192).accessibilityHidden(true)
            }
            transport
        }
    }

    private var transport: some View {
        VStack(alignment: .leading, spacing: 7) {
            if model.source != nil {
                PlaybackScrubber(telemetry: model.playback, duration: model.duration, offset: 0,
                                 label: "Playback position", seek: model.seek)
                    .frame(height: 22)
            }
            if model.availablePlaybackSides.contains(.reviewed) {
                Picker("Playback source", selection: Binding(get: { model.side }, set: { model.select($0) })) {
                    ForEach(model.availablePlaybackSides, id: \.self) { side in
                        Text(side.rawValue).tag(side)
                    }
                }
                .fixedSize()
            }
            HStack(spacing: 10) {
                Button { moveTrack(-1) } label: {
                    Label("Previous Track", systemImage: "backward.end.fill").labelStyle(.iconOnly)
                }
                .disabled(!canMoveTrack(-1) || model.busy != nil)
                Button {
                    if model.source == nil, let first = tracks.first { playTrack(first) }
                    else { model.togglePlayback() }
                } label: {
                    Label(model.isPlaying ? "Pause" : "Play", systemImage: model.isPlaying ? "pause.fill" : "play.fill")
                        .frame(minWidth: 70)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.space, modifiers: [])
                .disabled((model.source == nil && tracks.isEmpty) || (model.busy != nil && !model.isPlaying))
                Button { moveTrack(1) } label: {
                    Label("Next Track", systemImage: "forward.end.fill").labelStyle(.iconOnly)
                }
                .disabled(!canMoveTrack(1) || model.busy != nil)
                Spacer(minLength: 4)
                Slider(value: $model.listeningVolume, in: 0...1) {
                    Label("Volume", systemImage: "speaker.wave.2").labelStyle(.iconOnly)
                }
                .frame(width: 100)
            }
            StudioPlaybackValue(telemetry: model.playback, project: \.readoutTime) { time in
                Text("\(playbackClock(time)) / \(playbackClock(model.duration))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func trackRow(_ track: LibraryListing.Source, index: Int) -> some View {
        let selected = track.url.standardizedFileURL == model.source?.standardizedFileURL
        let tags = model.settings.tags[track.name]
        let automatic = StudioTrackTags.defaults(for: track.name, position: index + 1)
        let title = tags?.title.isEmpty == false ? tags?.title ?? automatic.title : automatic.title
        let number = tags?.number.isEmpty == false ? tags?.number ?? automatic.number : automatic.number
        return Button {
            playTrack(track)
        } label: {
            HStack(spacing: 12) {
                if selected {
                    Image(systemName: model.isPlaying ? "speaker.wave.2.fill" : "play.fill")
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 28)
                        .accessibilityHidden(true)
                } else {
                    Text(number).monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: 28)
                }
                Text(title).lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 34)
            .background(selected ? Color.accentColor.opacity(0.15) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.busy != nil || model.sessionLoading)
        .accessibilityLabel("Play track \(number), \(title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func playbackClock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let value = Int(seconds)
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}

@MainActor
struct FullScreenAlbumVisualizer: View {
    @ObservedObject var model: StudioModel
    let exit: () -> Void
    @AppStorage("nativeAlbumVisualizer") private var mode = AlbumVisualizerMode.oscilloscope

    var body: some View {
        AlbumVisualizer(telemetry: model.playback, mode: mode, playing: model.isPlaying)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
            .overlay(alignment: .topTrailing) {
                Button(action: exit) {
                    Label("Exit Visualizer", systemImage: "arrow.down.right.and.arrow.up.left")
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
                .padding(18)
            }
            .onExitCommand(perform: exit)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Full screen visualizer")
    }
}

private enum AlbumVisualizerMode: String, CaseIterable {
    case oscilloscope = "Oscilloscope"
    case bars = "Frequency Bars"
    case circle = "Circle Pulse"
    case neon = "Neon Spectrum"
    case trail = "Trail Oscilloscope"
    case rings = "Radial Rings"
    case particles = "Particles"
    case heatmap = "Heatmap FFT"
    case flow = "Vector Field Flow"
    case horizon = "Spectral Horizon"
    case bloom = "Harmonic Bloom"
    case fractal = "Fractal Drift (Lite)"

    var keepsHistory: Bool {
        switch self {
        case .trail, .heatmap, .horizon: return true
        default: return false
        }
    }
}

private struct AlbumVisualizer: View {
    private struct Sample: Equatable {
        let scope: [Float]
        let spectrum: [Double]

        init(_ frame: StudioPlaybackTelemetry.Frame) {
            scope = frame.monitorReading?.scopeSamples ?? []
            spectrum = frame.monitorReading?.spectrum.map { min(1, max(0, ($0.decibels + 80) / 80)) } ?? []
        }
    }

    let telemetry: StudioPlaybackTelemetry
    let mode: AlbumVisualizerMode
    let playing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var samples: [Sample] = []
    @State private var phase = 0.0

    var body: some View {
        Canvas { context, size in
            guard let sample = samples.last else { return }
            switch mode {
            case .oscilloscope, .trail:
                for (index, item) in samples.enumerated() {
                    drawScope(item.scope, in: context, size: size,
                              color: mode == .trail ? .orange.opacity(Double(index + 1) / Double(samples.count)) : .mint)
                }
            case .bars, .neon:
                drawBars(sample.spectrum, in: context, size: size)
            case .heatmap, .horizon:
                drawHistory(in: context, size: size)
            case .circle, .rings, .particles, .flow, .bloom, .fractal:
                drawRadial(sample.spectrum, in: context, size: size)
            }
        }
        .background(Color(red: 0.035, green: 0.06, blue: 0.10), in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityHidden(true)
        .onReceive(telemetry.$frame
            .throttle(for: .milliseconds(83), scheduler: DispatchQueue.main, latest: true)
            .map(Sample.init)
            .removeDuplicates()) { sample in
            if sample.scope.isEmpty && sample.spectrum.isEmpty {
                samples = []
            } else if playing {
                let limit = !mode.keepsHistory || reduceMotion ? 1 : mode == .trail ? 6 : 36
                samples = Array((samples + [sample]).suffix(limit))
                if !reduceMotion { phase += 0.05 }
            }
        }
        .onChange(of: mode) { _ in samples = []; phase = 0 }
        .onChange(of: reduceMotion) { _ in samples = Array(samples.suffix(1)); phase = 0 }
    }

    private func drawScope(_ values: [Float], in context: GraphicsContext, size: CGSize, color: Color) {
        guard values.count > 1 else { return }
        var path = Path()
        for (i, value) in values.enumerated() {
            let point = CGPoint(x: size.width * CGFloat(i) / CGFloat(values.count - 1),
                                y: size.height * CGFloat(1 - min(1, max(-1, value))) / 2)
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        context.stroke(path, with: .color(color), lineWidth: 1.5)
    }

    private func drawBars(_ bins: [Double], in context: GraphicsContext, size: CGSize) {
        let width = size.width / CGFloat(max(1, bins.count))
        for (i, level) in bins.enumerated() {
            let height = size.height * CGFloat(level)
            let rect = CGRect(x: CGFloat(i) * width, y: size.height - height,
                              width: max(1, width - 2), height: height)
            let color = mode == .neon ? Color(hue: 0.62 - level * 0.46, saturation: 0.92, brightness: 1) : .cyan
            context.fill(Path(rect), with: .color(color))
        }
    }

    private func drawHistory(in context: GraphicsContext, size: CGSize) {
        let column = size.width / CGFloat(max(1, reduceMotion ? 1 : 36))
        for (i, sample) in samples.reversed().enumerated() {
            let row = size.height / CGFloat(max(1, sample.spectrum.count))
            for (j, level) in sample.spectrum.enumerated() where level > 0.08 {
                let height = mode == .heatmap ? row : row * CGFloat(level)
                let rect = CGRect(x: size.width - CGFloat(i + 1) * column,
                                  y: size.height - CGFloat(j + 1) * row,
                                  width: column + 0.5, height: height)
                let color = Color(hue: 0.70 - level * 0.60, saturation: 0.9, brightness: 0.95)
                context.fill(Path(rect), with: .color(color.opacity(level)))
            }
        }
    }

    private func drawRadial(_ bins: [Double], in context: GraphicsContext, size: CGSize) {
        guard !bins.isEmpty else { return }
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let radius = min(size.width, size.height) * 0.4
        func point(_ angle: Double, _ distance: CGFloat) -> CGPoint {
            CGPoint(x: center.x + CGFloat(cos(angle)) * distance, y: center.y + CGFloat(sin(angle)) * distance)
        }
        switch mode {
        case .circle:
            var spokes = Path()
            for (i, level) in bins.enumerated() {
                let angle = Double(i) / Double(bins.count) * 2 * .pi
                spokes.move(to: point(angle, radius * 0.55))
                spokes.addLine(to: point(angle, radius * CGFloat(0.55 + level * 0.5)))
            }
            context.stroke(spokes, with: .color(.orange), lineWidth: 1.5)
        case .rings, .bloom:
            for i in 1...5 {
                let level = bins[min(bins.count - 1, (i - 1) * bins.count / 5)]
                let r = radius * (CGFloat(i) / 6 + CGFloat(level) * 0.16)
                let ring = Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
                if mode == .bloom {
                    context.fill(ring, with: .color(Color(hue: 0.48 + Double(i) * 0.04, saturation: 0.8, brightness: 1)
                        .opacity(level * 0.20)))
                } else {
                    context.stroke(ring, with: .color(.cyan.opacity(0.2 + level * 0.7)), lineWidth: 1 + level * 2)
                }
            }
        default:
            var particles = Path()
            for (i, level) in bins.enumerated() {
                let angle = Double(i) * 2.399963 + phase * (0.25 + level)
                let start = point(angle, radius * CGFloat(0.18 + Double(i) / Double(bins.count) * 0.65))
                let end = point(angle + 0.2, radius * CGFloat(0.24 + Double(i) / Double(bins.count) * 0.65 + level * 0.15))
                let color = Color(hue: 0.55 + level * 0.22, saturation: 0.7, brightness: 0.95)
                if mode == .particles {
                    let dot = 1 + level * 5
                    if level > 0.06 {
                        particles.addEllipse(in: CGRect(x: end.x, y: end.y, width: dot, height: dot))
                    }
                } else {
                    var line = Path()
                    line.move(to: start)
                    if mode == .fractal {
                        let branch = point(angle - 0.25, radius * CGFloat(0.2 + level * 0.55))
                        line.addQuadCurve(to: end, control: branch)
                    } else {
                        line.addLine(to: end)
                    }
                    context.stroke(line, with: .color(color.opacity(0.15 + level * 0.7)), lineWidth: 1.2)
                }
            }
            if mode == .particles {
                context.fill(particles, with: .color(.cyan.opacity(0.75)))
            }
        }
    }
}
