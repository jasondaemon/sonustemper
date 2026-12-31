import AppKit
import AVFoundation
import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct LegacyUtilitiesView: View {
    let openStudio: (URL) -> Void
    @Environment(\.openWindow) private var openWindow
    @StateObject private var comparison = FileComparison()
    @State private var tab = "compare"

    var body: some View {
        TabView(selection: $tab) {
            FileCompareView(model: comparison).tabItem { Label("Compare", systemImage: "waveform.path") }
                .tag("compare")
            LegacyBatchMasterView(database: nativeStudioSupport.appendingPathComponent("Studio.sqlite3")) { source, mastered in
                tab = "compare"
                comparison.loadPair(source, mastered)
            }
            .tabItem { Label("Master Batch", systemImage: "waveform.circle") }
            .tag("master-batch")
            ConvertAudioView().tabItem { Label("Convert Files", systemImage: "arrow.triangle.2.circlepath") }
                .tag("convert")
            TagAudioView().tabItem { Label("Tag MP3s", systemImage: "tag") }
                .tag("tag")
            LegacyPresetManager(database: nativeStudioSupport.appendingPathComponent("Studio.sqlite3"))
                .tabItem { Label("Presets", systemImage: "slider.horizontal.3") }
                .tag("presets")
            NativeMigrationView(
                database: nativeStudioSupport.appendingPathComponent("Studio.sqlite3"),
                openStudio: { url in openWindow(id: "studio"); openStudio(url) },
                compare: { url, first in tab = "compare"; comparison.load(url, firstSide: first) }
            )
            .tabItem { Label("Import History", systemImage: "square.and.arrow.down") }
            .tag("history")
        }
        .padding(16)
        .frame(minWidth: 630, minHeight: 430)
    }
}

private struct ComparisonMeasurements: Decodable, Sendable {
    struct Measurement: Decodable, Sendable {
        let lufs: Double
        let truePeak: Double
        let lra: Double?
        let rms: Double?
        let crest: Double?
        let dynamicRange: Double?
        let noiseFloor: Double?

        enum CodingKeys: String, CodingKey {
            case lufs, lra
            case truePeak = "true_peak"
            case rms = "rms_level"
            case crest = "crest_factor"
            case dynamicRange = "dynamic_range"
            case noiseFloor = "noise_floor"
        }
    }

    struct Analysis: Decodable, Sendable {
        struct Series: Decodable, Sendable {
            let t: [Double]
            let source: [Double?]?
            let processed: [Double?]?
            let delta: [Double?]?

            enum CodingKeys: String, CodingKey {
                case t
                case source = "lufs_st_source"
                case processed = "lufs_st_processed"
                case delta = "lufs_st_delta"
            }
        }

        struct Markers: Decodable, Sendable {
            struct Point: Decodable, Sendable {
                let t: Double
                let value: Double
            }

            let truePeak: [String: [Point]]

            enum CodingKeys: String, CodingKey { case truePeak = "true_peak" }
        }

        let series: Series?
        let markers: Markers?
    }

    let first: Measurement
    let second: Measurement
    let analysis: Analysis?
    let images: [String: String]?
}

@MainActor
private final class FileComparison: ObservableObject {
    enum Mode: String, CaseIterable, Hashable {
        case first = "Source", second = "Processed", both = "Both"
    }

    @Published private(set) var first: URL?
    @Published private(set) var second: URL?
    @Published private(set) var firstWaveform: AudioWaveform?
    @Published private(set) var secondWaveform: AudioWaveform?
    @Published private(set) var measurements: ComparisonMeasurements?
    @Published private(set) var playing = false
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    @Published private(set) var time = 0.0
    @Published private(set) var mode = Mode.first
    @Published var match = true { didSet { updateVolumes() } }

    private var firstPlayer: AVAudioPlayer?
    private var secondPlayer: AVAudioPlayer?
    private var playbackStart = Date.distantPast
    private var analysisFolder: URL?

    var ready: Bool { firstPlayer != nil && secondPlayer != nil }
    var firstDuration: Double { firstPlayer?.duration ?? 0 }
    var secondDuration: Double { secondPlayer?.duration ?? 0 }
    var duration: Double {
        switch mode {
        case .first: firstDuration
        case .second: secondDuration
        case .both: min(firstDuration, secondDuration)
        }
    }

    func choose(firstSide: Bool) {
        guard !busy, let url = chooseAudioFile() else { return }
        load(url, firstSide: firstSide)
    }

    func load(_ url: URL, firstSide: Bool) {
        load([(url, firstSide)])
    }

    func loadPair(_ source: URL, _ mastered: URL) {
        load([(source, true), (mastered, false)])
    }

    private func load(_ selected: [(URL, Bool)]) {
        guard !busy else { return }
        pause()
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let decoded = try await Task.detached(priority: .userInitiated) {
                    try selected.map { (url, first) in (url, first, try AudioWaveform.read(url)) }
                }.value
                let prepared = try decoded.map { (url, first, waveform) in
                    let player = try AVAudioPlayer(contentsOf: url)
                    guard player.prepareToPlay() else { throw StudioError("The file could not be prepared for playback.") }
                    return (url, first, waveform, player)
                }
                for (url, firstSide, waveform, player) in prepared {
                    if firstSide {
                        first = url
                        firstPlayer = player
                        firstWaveform = waveform
                    } else {
                        second = url
                        secondPlayer = player
                        secondWaveform = waveform
                    }
                }
                seek(to: 0)
                measurements = nil
                if let analysisFolder {
                    try? FileManager.default.removeItem(at: analysisFolder)
                    self.analysisFolder = nil
                }
                if let first, let second {
                    let folder = FileManager.default.temporaryDirectory
                        .appendingPathComponent("SonusTemper-compare-\(UUID().uuidString)", isDirectory: true)
                    measurements = try await RenderBridge.run(
                        ["compare-files", first.path, second.path, "--images", folder.path],
                        as: ComparisonMeasurements.self
                    )
                    analysisFolder = folder
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func setMode(_ value: Mode) {
        guard value != mode, ready else { return }
        tick()
        let resume = playing
        pause()
        mode = value
        seek(to: time)
        if resume, time < duration { play() }
    }

    func seek(to seconds: Double) {
        let resume = playing
        pause()
        time = min(duration, max(0, seconds))
        if resume, time < duration { play() }
    }

    func toggle() {
        if playing {
            tick()
            pause()
        } else {
            if time >= duration { time = 0 }
            play()
        }
    }

    func stop() {
        pause()
        time = 0
    }

    func tick() {
        guard playing, Date() >= playbackStart,
              let player = mode == .second ? secondPlayer : firstPlayer else { return }
        if player.isPlaying, player.currentTime < duration {
            time = player.currentTime
        } else {
            pause()
            time = duration
        }
    }

    func pause() {
        firstPlayer?.pause()
        secondPlayer?.pause()
        playing = false
    }

    private func play() {
        guard let firstPlayer, let secondPlayer, time < duration else { return }
        updateVolumes()
        firstPlayer.currentTime = min(time, firstDuration)
        secondPlayer.currentTime = min(time, secondDuration)
        let scheduled = firstPlayer.deviceCurrentTime + 0.07
        if mode != .second { playing = firstPlayer.play(atTime: scheduled) }
        if mode != .first { playing = secondPlayer.play(atTime: scheduled) || playing }
        playbackStart = Date().addingTimeInterval(0.09)
    }

    private func updateVolumes() {
        let mixScale: Double = mode == .both ? 0.5 : 1
        guard match, let measurements else {
            firstPlayer?.volume = Float(mixScale)
            secondPlayer?.volume = Float(mixScale)
            return
        }
        let reference = min(measurements.first.lufs, measurements.second.lufs)
        firstPlayer?.volume = Float(mixScale * pow(10, (reference - measurements.first.lufs) / 20))
        secondPlayer?.volume = Float(mixScale * pow(10, (reference - measurements.second.lufs) / 20))
    }
}

@MainActor
private struct FileCompareView: View {
    @ObservedObject var model: FileComparison
    @State private var zoom = 1.0
    @State private var viewStart = 0.0
    @State private var spectrogram = false
    @State private var heatmap = true
    @State private var peaks = true
    @State private var delta = false
    private let clock = Timer.publish(every: 0.04, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Toggle("Spectrogram", isOn: $spectrogram).disabled(model.measurements?.images == nil)
                    Toggle("Peak risk", isOn: $peaks)
                    Toggle("Loudness", isOn: $heatmap)
                    Toggle("Loudness delta", isOn: $delta)
                }
                .disabled(model.measurements?.analysis == nil)
                if model.ready {
                    HStack {
                        Slider(value: $zoom, in: 1...12) { Text("Zoom") }
                            .onChange(of: zoom) { _ in viewStart = min(viewStart, maximumViewStart) }
                        Slider(value: $viewStart, in: 0...max(maximumViewStart, 0.001)) { Text("Overview") }
                            .disabled(maximumViewStart <= 0)
                    }
                }
                track("Source", url: model.first, waveform: model.firstWaveform, duration: model.firstDuration,
                      metrics: model.measurements?.first, firstSide: true)
                track("Processed", url: model.second, waveform: model.secondWaveform, duration: model.secondDuration,
                      metrics: model.measurements?.second, firstSide: false)
                Picker("Listen to", selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                    ForEach(FileComparison.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(!model.ready)
                HStack {
                    Button(model.playing ? "Pause" : "Play") { model.toggle() }
                    Button("Stop") { model.stop() }
                    Slider(value: Binding(get: { model.time }, set: { model.seek(to: $0) }),
                           in: 0...max(model.duration, 0.001)) { Text("Playhead") }
                    Toggle("Match loudness", isOn: $model.match)
                        .disabled(model.measurements == nil)
                }
                .disabled(!model.ready)
                if model.busy { ProgressView("Reading audio and measuring loudness…") }
                if let error = model.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
            .padding(12)
        }
        .onReceive(clock) { _ in model.tick() }
        .onDisappear { model.pause() }
    }

    private func track(_ title: String, url: URL?, waveform: AudioWaveform?, duration: Double,
                       metrics: ComparisonMeasurements.Measurement?, firstSide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.headline)
                Text(url?.lastPathComponent ?? "No file selected").foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Choose File…") { model.choose(firstSide: firstSide) }.disabled(model.busy)
            }
            if let waveform {
                let window = visibleWindow(for: duration)
                if spectrogram, let imagePath = model.measurements?.images?[firstSide ? "first" : "second"],
                   let image = NSImage(contentsOfFile: imagePath) {
                    spectrum(image, window: window, duration: duration)
                } else {
                    let visible = croppedWaveform(waveform, window: window, duration: duration)
                    WaveformView(waveform: visible, duration: window.upperBound - window.lowerBound,
                                 time: max(0, model.time - window.lowerBound)) {
                        model.seek(to: $0 + window.lowerBound)
                    }
                    .overlay {
                        if let analysis = model.measurements?.analysis {
                            overlays(analysis, shown: window, firstSide: firstSide)
                                .allowsHitTesting(false)
                        }
                    }
                    .clipped()
                }
            }
            if let metrics {
                Text("\(metrics.lufs, specifier: "%.1f") LUFS  ·  \(metrics.truePeak, specifier: "%.1f") dBTP")
                    .font(.caption).monospacedDigit()
                HStack(spacing: 12) {
                    reading("LRA", metrics.lra, "LU")
                    reading("RMS", metrics.rms, "dBFS")
                    reading("Crest", metrics.crest, "dB")
                    reading("Range", metrics.dynamicRange, "dB")
                    reading("Noise floor", metrics.noiseFloor, "dBFS")
                }
                .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }

    private func reading(_ name: String, _ value: Double?, _ unit: String) -> Text {
        guard let value else { return Text("\(name) unavailable") }
        return Text("\(name) \(value, specifier: "%.1f") \(unit)")
    }

    private var totalDuration: Double { max(model.firstDuration, model.secondDuration) }
    private var maximumViewStart: Double { max(0, totalDuration - totalDuration / zoom) }

    private func visibleWindow(for duration: Double) -> ClosedRange<Double> {
        let span = max(0.001, totalDuration / zoom)
        let start = min(viewStart, max(0, duration - span))
        return start...max(start + 0.001, min(duration, start + span))
    }

    private func croppedWaveform(_ waveform: AudioWaveform, window: ClosedRange<Double>,
                                 duration: Double) -> AudioWaveform {
        let count = waveform.peaks.count
        guard duration > 0, count > 0 else { return waveform }
        let lower = min(count - 1, max(0, Int(window.lowerBound * Double(count) / duration)))
        let upper = min(count, max(lower + 1, Int(ceil(window.upperBound * Double(count) / duration))))
        return AudioWaveform(peaks: Array(waveform.peaks[lower..<upper]))
    }

    private func spectrum(_ image: NSImage, window: ClosedRange<Double>, duration: Double) -> some View {
        GeometryReader { geometry in
            let span = window.upperBound - window.lowerBound
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                Image(nsImage: image)
                    .resizable()
                    .frame(width: width * duration / span, height: geometry.size.height)
                    .offset(x: -width * window.lowerBound / span)
                if window.contains(model.time) {
                    Rectangle().fill(.white).frame(width: 2)
                        .offset(x: width * (model.time - window.lowerBound) / span)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let relative = min(1, max(0, drag.location.x / max(1, width)))
                model.seek(to: window.lowerBound + relative * span)
            })
        }
        .frame(height: 145)
        .accessibilityLabel("Frequency spectrogram")
    }

    private func overlays(_ analysis: ComparisonMeasurements.Analysis, shown: ClosedRange<Double>,
                          firstSide: Bool) -> some View {
        Canvas { context, size in
            func x(_ time: Double) -> CGFloat {
                size.width * (time - shown.lowerBound) / (shown.upperBound - shown.lowerBound)
            }
            if let series = analysis.series {
                if heatmap, let values = firstSide ? series.source : series.processed {
                    for (index, time) in series.t.enumerated() where index < values.count {
                        guard let value = values[index], value > -100 else { continue }
                        let nextTime = index + 1 < series.t.count ? series.t[index + 1] : time + 1
                        let left = max(0, x(time)), right = min(size.width, x(nextTime))
                        if right > left {
                            let intensity = min(1, max(0, (value + 36) / 32))
                            let band = CGRect(x: left, y: 0, width: right - left, height: size.height)
                            context.fill(Path(band), with: .color(.orange.opacity(0.05 + intensity * 0.23)))
                        }
                    }
                }
                if delta, !firstSide, let changes = series.delta {
                    let curve = Path { path in
                        var started = false
                        for (time, change) in zip(series.t, changes) where shown.contains(time) {
                            guard let change else { started = false; continue }
                            let y = size.height * (0.5 - min(18, max(-18, change)) / 36)
                            let point = CGPoint(x: x(time), y: y)
                            if started { path.addLine(to: point) } else { path.move(to: point) }
                            started = true
                        }
                    }
                    context.stroke(curve, with: .color(.purple), lineWidth: 2)
                }
            }
            if peaks {
                for point in analysis.markers?.truePeak[firstSide ? "source" : "processed"] ?? []
                where shown.contains(point.t) {
                    let mark = CGRect(x: x(point.t), y: 0, width: 3, height: 15)
                    context.fill(Path(mark), with: .color(point.value >= 0 ? .red : .orange))
                }
            }
        }
    }
}

private enum ConversionFormat: String, CaseIterable, Hashable {
    case wav, mp3, m4a, aac, ogg, flac
}

private struct ConvertedAudio: Decodable, Sendable {
    let exportedPath: String

    enum CodingKeys: String, CodingKey {
        case exportedPath = "exported_path"
    }
}

private enum MP3Field: String, CaseIterable, Hashable, CodingKey, Sendable {
    case title, artist, album, albumArtist = "album_artist", track, disc, year, genre, comment

    var stringValue: String { rawValue }
    var intValue: Int? { nil }
    init?(stringValue: String) { self.init(rawValue: stringValue) }
    init?(intValue: Int) { return nil }

    var label: String { self == .albumArtist ? "Album Artist" : rawValue.capitalized }
}

private struct MP3Tags: Decodable, Sendable {
    let fields: [MP3Field: String]

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: MP3Field.self)
        var fields: [MP3Field: String] = [:]
        for field in MP3Field.allCases {
            fields[field] = try values.decodeIfPresent(String.self, forKey: field)
        }
        self.fields = fields
    }
}

private struct TaggedAudio: Decodable, Sendable {
    let files: [String]
}

@MainActor
private struct TagAudioView: View {
    private struct Entry: Identifiable {
        var id: URL { url }
        let url: URL
        let original: [MP3Field: String]
        var edited: [MP3Field: String]
    }

    private enum ArtworkMode: String, CaseIterable, Hashable {
        case keep = "Keep", apply = "Set", clear = "Clear"
    }

    @State private var entries: [Entry] = []
    @State private var selected: URL?
    @State private var shared: [MP3Field: String] = [:]
    @State private var artworkMode = ArtworkMode.keep
    @State private var artwork: URL?
    @State private var archive = false
    @State private var busy = false
    @State private var notice: String?
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Tag Existing MP3s").font(.title2.bold())
                    Spacer()
                    Button("Add MP3s…") { chooseTracks() }
                    Button("Remove Selected") { removeSelection() }.disabled(selected == nil)
                }
                if !entries.isEmpty {
                    List(selection: $selected) {
                        ForEach(entries) { entry in
                            Text(entry.url.lastPathComponent).tag(entry.url)
                        }
                    }
                    .frame(height: min(160, CGFloat(entries.count) * 27 + 9))
                }
                GroupBox("Apply to all files") {
                    VStack(alignment: .leading) {
                        ForEach([MP3Field.album, .albumArtist, .artist, .year, .genre, .disc, .comment], id: \.self) { field in
                            TextField(field.label, text: Binding(get: { shared[field] ?? "" },
                                                                set: { shared[field] = $0 }))
                        }
                        Text("Leave a shared field empty to preserve it.").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(3)
                }
                if let selected, let index = entries.firstIndex(where: { $0.url == selected }) {
                    GroupBox("Selected file") {
                        VStack {
                            ForEach(MP3Field.allCases, id: \.self) { field in
                                TextField(field.label, text: Binding(
                                    get: { entries.first { $0.url == selected }?.edited[field] ?? "" },
                                    set: { value in
                                        if let row = entries.firstIndex(where: { $0.url == selected }) {
                                            entries[row].edited[field] = value
                                        }
                                    }
                                ))
                            }
                        }
                        .padding(3)
                    }
                    .id(entries[index].id)
                }
                HStack {
                    Picker("Artwork", selection: $artworkMode) {
                        ForEach(ArtworkMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    if artworkMode == .apply {
                        Button(artwork?.lastPathComponent ?? "Choose Artwork…") { chooseArtwork() }
                    }
                }
                Toggle("Export as ZIP archive", isOn: $archive)
                Button("Export Tagged Copies…") { export() }
                    .disabled(entries.isEmpty || artworkMode == .apply && artwork == nil)
                if busy { ProgressView() }
                if let notice { Text(notice).foregroundStyle(.secondary) }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
            .padding(12)
            .disabled(busy)
        }
    }

    private func chooseTracks() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.mp3]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        busy = true
        notice = nil
        error = nil
        Task {
            defer { busy = false }
            do {
                for url in urls where !entries.contains(where: { $0.url == url }) {
                    let tags = try await RenderBridge.run(["read-mp3-tags", url.path], as: MP3Tags.self)
                    entries.append(Entry(url: url, original: tags.fields, edited: tags.fields))
                }
                if selected == nil { selected = entries.first?.url }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func removeSelection() {
        guard let selected else { return }
        entries.removeAll { $0.url == selected }
        self.selected = entries.first?.url
    }

    private func chooseArtwork() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        artwork = panel.url
    }

    private func export() {
        let panel = NSSavePanel()
        if archive {
            panel.allowedContentTypes = [.zip]
            panel.nameFieldStringValue = "Tagged MP3s.zip"
        } else if entries.count == 1 {
            panel.allowedContentTypes = [.mp3]
            panel.nameFieldStringValue = (entries.first?.url.deletingPathExtension().lastPathComponent ?? "Audio") + " — Tagged.mp3"
        } else {
            panel.nameFieldStringValue = "Tagged MP3s"
            panel.message = "Choose a new folder name for the tagged copies."
        }
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let files: [[String: Any]] = entries.map { entry in
            let changes = entry.edited.filter { field, value in
                value != (entry.original[field] ?? "")
            }
            return ["path": entry.url.path, "tags": Dictionary(uniqueKeysWithValues: changes.map { ($0.key.rawValue, $0.value) })]
        }
        var request: [String: Any] = [
            "files": files,
            "shared": Dictionary(uniqueKeysWithValues: shared.compactMap { field, value in
                value.isEmpty ? nil : (field.rawValue, value)
            }),
            "artwork_mode": artworkMode.rawValue.lowercased(),
        ]
        if let artwork { request["artwork_path"] = artwork.path }
        busy = true
        notice = nil
        error = nil
        Task {
            defer { busy = false }
            do {
                let settings = try JSONSerialization.data(withJSONObject: request)
                let result = try await RenderBridge.run(
                    ["tag-files", destination.path, "--settings", String(decoding: settings, as: UTF8.self)],
                    as: TaggedAudio.self
                )
                notice = "Saved \(result.files.count) export files to \(destination.lastPathComponent)."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

@MainActor
private struct ConvertAudioView: View {
    @State private var source: URL?
    @State private var batch: [URL] = []
    @State private var batchFormats: Set<ConversionFormat> = [.wav, .mp3]
    @State private var format = ConversionFormat.wav
    @State private var rate = 0
    @State private var depth = 24
    @State private var bitrate = 256
    @State private var vbr = ""
    @State private var quality = 5.0
    @State private var compression = 5
    @State private var busy = false
    @State private var notice: String?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Convert Files").font(.title2.bold())
            HStack {
                Text(batch.isEmpty ? source?.lastPathComponent ?? "No audio selected" : "\(batch.count) files queued")
                    .lineLimit(1)
                Button("Choose Audio…") {
                    if let url = chooseAudioFile() { source = url; batch = [] }
                }
                Button("Choose Batch…") { chooseBatch() }
            }
            if !batch.isEmpty {
                HStack {
                    ForEach(ConversionFormat.allCases, id: \.self) { item in
                        Toggle(item.rawValue.uppercased(), isOn: Binding(
                            get: { batchFormats.contains(item) },
                            set: { if $0 { batchFormats.insert(item) } else { batchFormats.remove(item) } }
                        ))
                    }
                }
                Text("Choose a format to see its available settings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("Format", selection: $format) {
                ForEach(ConversionFormat.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) }
            }
            if format == .wav || format == .flac {
                Picker("Sample rate", selection: $rate) {
                    Text("Keep source").tag(0)
                    ForEach([32000, 44100, 48000, 88200, 96000, 176400, 192000], id: \.self) { value in
                        Text("\(value) Hz").tag(value)
                    }
                }
                Picker("Bit depth", selection: $depth) {
                    Text("16-bit").tag(16)
                    Text("24-bit").tag(24)
                    if format == .wav { Text("32-bit").tag(32) }
                }
            }
            if [.mp3, .m4a, .aac].contains(format) {
                Picker("Bitrate", selection: $bitrate) {
                    ForEach([64, 96, 128, 160, 192, 224, 256, 320], id: \.self) { value in
                        Text("\(value) kbps").tag(value)
                    }
                }
                .disabled(format == .mp3 && !vbr.isEmpty)
            }
            if format == .mp3 {
                Picker("MP3 quality mode", selection: $vbr) {
                    Text("Constant bitrate").tag("")
                    Text("V0").tag("v0")
                    Text("V2").tag("v2")
                }
            }
            if format == .ogg {
                Stepper("OGG quality \(quality, specifier: "%.0f")", value: $quality, in: -1...10)
            }
            if format == .flac {
                Stepper("Compression level \(compression)", value: $compression, in: 0...8)
            }
            if batch.isEmpty {
                Button("Convert and Save…") { convert() }.disabled(source == nil)
            } else {
                Button("Convert Batch to New Folder…") { convertBatch() }.disabled(batchFormats.isEmpty)
            }
            if let notice { Text(notice).foregroundStyle(.secondary) }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if busy { ProgressView("Converting…") }
            Spacer()
        }
        .padding(12)
        .disabled(busy)
        .onChange(of: format) { value in if value == .flac && depth == 32 { depth = 24 } }
    }

    private func convert() {
        guard let source else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue) ?? .audio]
        panel.nameFieldStringValue = "\(source.deletingPathExtension().lastPathComponent).\(format.rawValue)"
        guard panel.runModal() == .OK, let output = panel.url else { return }
        busy = true
        error = nil
        notice = nil
        Task {
            defer { busy = false }
            do {
                let data = try JSONSerialization.data(withJSONObject: options(for: format))
                let result = try await RenderBridge.run(
                    ["convert-file", source.path, output.path, "--settings", String(decoding: data, as: UTF8.self)],
                    as: ConvertedAudio.self
                )
                notice = "Saved \(URL(fileURLWithPath: result.exportedPath).lastPathComponent)."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func chooseBatch() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        source = nil
        batch = panel.urls
    }

    private func convertBatch() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Converted Audio"
        panel.message = "Choose a new folder name for the converted files."
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        let formats = Dictionary(uniqueKeysWithValues: batchFormats.map { ($0.rawValue, options(for: $0)) })
        let request: [String: Any] = ["sources": batch.map(\.path), "formats": formats]
        busy = true
        error = nil
        notice = nil
        Task {
            defer { busy = false }
            do {
                let settings = try JSONSerialization.data(withJSONObject: request)
                let result = try await RenderBridge.run(
                    ["convert-batch", directory.path, "--settings", String(decoding: settings, as: UTF8.self)],
                    as: TaggedAudio.self
                )
                notice = "Saved \(result.files.count) files to \(directory.lastPathComponent)."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func options(for format: ConversionFormat) -> [String: Any] {
        var pcm: [String: Any] = ["bit_depth": format == .flac && depth == 32 ? 24 : depth]
        if rate > 0 { pcm["sample_rate"] = rate }
        switch format {
        case .wav: return pcm
        case .mp3: return ["bitrate": bitrate, "vbr": vbr]
        case .m4a, .aac: return ["bitrate": bitrate]
        case .ogg: return ["quality": quality]
        case .flac:
            pcm["compression"] = compression
            return pcm
        }
    }
}

@MainActor
private func chooseAudioFile() -> URL? {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.audio]
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    return panel.runModal() == .OK ? panel.url : nil
}
