import Combine
import AppKit
import Foundation
import SwiftUI

enum StudioVisualStyle {
    static let signal = Color(nsColor: .systemTeal)
    static let selection = Color(nsColor: .systemPurple)
    static let bandColors: [Color] = [.teal, .blue, .purple, .pink, .orange]
    static let panel = Color(nsColor: .controlBackgroundColor)
}

@main
@MainActor
struct SonusTemperApp: App {
    private enum Appearance: String, CaseIterable, Hashable {
        case system, light, dark

        var colorScheme: ColorScheme? {
            switch self {
            case .system: nil
            case .light: .light
            case .dark: .dark
            }
        }
    }

    @StateObject private var model = StudioModel()
    @StateObject private var library = NativeLibrary()
    @AppStorage("studioAppearance") private var appearance = Appearance.system
    @State private var visualizerWindowNumber: Int?
    @State private var visualizerEnteredFullScreen = false

    var body: some Scene {
        Window("SonusTemper", id: "studio") {
            HSplitView {
                Group {
                    if StudioLayoutExperiment.hideSidebar || StudioLayoutExperiment.nativeControl {
                        Color.clear
                    } else {
                        NativeLibrarySidebar(library: library, studio: model)
                    }
                }
                .frame(minWidth: 235, idealWidth: 270, maxWidth: 390)
                Group {
                    if StudioLayoutExperiment.nativeControl {
                        LayoutControlScroll()
                    } else {
                        StudioView(model: model, library: library,
                                   showingFullScreenVisualizer: visualizerWindowNumber != nil,
                                   showFullScreenVisualizer: enterFullScreenVisualizer)
                    }
                }
                .frame(minWidth: 520, minHeight: 520)
            }
            .accessibilityHidden(visualizerWindowNumber != nil)
            .overlay {
                if visualizerWindowNumber != nil {
                    FullScreenAlbumVisualizer(model: model, exit: exitFullScreenVisualizer)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { notification in
                guard let window = notification.object as? NSWindow,
                      window.windowNumber == visualizerWindowNumber else { return }
                visualizerWindowNumber = nil
                visualizerEnteredFullScreen = false
            }
            .preferredColorScheme(appearance.colorScheme)
        }
        .defaultSize(width: 1_140, height: 650)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Song…") { NotificationCenter.default.post(name: .nativeAddSongs, object: nil) }
                    .keyboardShortcut("o")
                    .disabled(model.busy != nil)
            }
            CommandMenu("Tools") {
                OpenToolsWindow()
            }
            CommandGroup(replacing: .help) {
                OpenStudioHelp()
            }
        }
        Window("SonusTemper Tools", id: "legacy-tools") {
            LegacyUtilitiesView { url in model.open(url) }
                .preferredColorScheme(appearance.colorScheme)
        }
        Window("SonusTemper Help", id: "documentation") {
            NativeDocumentationView()
                .preferredColorScheme(appearance.colorScheme)
        }
        Settings {
            VStack(alignment: .leading, spacing: 0) {
                NativeLibrarySettings(library: library)
                Divider()
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases, id: \.self) { option in
                        Text(option.rawValue.capitalized).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .padding(24)
            }
            .preferredColorScheme(appearance.colorScheme)
        }
    }

    private func enterFullScreenVisualizer() {
        guard visualizerWindowNumber == nil, let window = NSApp.keyWindow else { return }
        visualizerWindowNumber = window.windowNumber
        visualizerEnteredFullScreen = !window.styleMask.contains(.fullScreen)
        if visualizerEnteredFullScreen { window.toggleFullScreen(nil) }
    }

    private func exitFullScreenVisualizer() {
        guard let number = visualizerWindowNumber else { return }
        let window = NSApp.windows.first { $0.windowNumber == number }
        if visualizerEnteredFullScreen, let window, window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
        } else {
            visualizerWindowNumber = nil
            visualizerEnteredFullScreen = false
        }
    }
}

@MainActor
private struct StudioView: View {
    private enum Stage: String, CaseIterable, Identifiable {
        case cleanup = "Cleanup", manual = "Manual", tone = "Tone", loudness = "Loudness", tags = "Tags", finalize = "Finalize", play = "Play"
        var id: Self { self }
    }

    @State private var selectedStage = Stage.cleanup
    @ObservedObject var model: StudioModel
    @ObservedObject var library: NativeLibrary
    let showingFullScreenVisualizer: Bool
    let showFullScreenVisualizer: () -> Void
    @State private var dropTargeted = false
    @State private var catalog: StudioCatalog?
    @AppStorage("nativeFinalizeFLAC") private var finalizeFLAC = false
    @AppStorage("nativeFinalizeAAC") private var finalizeAAC = false
    @AppStorage("nativeFinalizeOpus") private var finalizeOpus = false

    private var extraFormats: [String] {
        [(finalizeFLAC, "flac"), (finalizeAAC, "aac"), (finalizeOpus, "opus")]
            .filter { $0.0 }.map { $0.1 }
    }
    @State private var confirmReviewCleanup = false

    private var activeAlbum: AlbumSource? {
        guard model.source == nil || model.sourceAlbum == library.selectedAlbum else { return nil }
        return library.selectedAlbum
    }

    var body: some View {
        VStack(spacing: 8) {
            if selectedStage != .play && StudioLayoutExperiment.includes("player") { playerPanel }
            TabView(selection: $selectedStage) {
                ForEach(Stage.allCases.filter { StudioLayoutExperiment.includes($0.rawValue.lowercased()) }) { stage in
                    stagePanel(stage)
                        .tabItem { Text(stage.rawValue) }
                        .tag(stage)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(12)
        .dropDestination(for: URL.self) { urls, _ in
            guard library.root != nil, model.canChooseSource, !library.loading,
                  !urls.isEmpty, urls.allSatisfy({ $0.isFileURL && $0.pathExtension.lowercased() == "wav" })
            else { return false }
            NotificationCenter.default.post(name: .nativeAddSongs, object: urls)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            if model.busy != nil || model.sessionLoading || model.notice != nil {
                status
                    .padding(9)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.secondary.opacity(0.22)))
                    .padding(.horizontal, 18)
                    .padding(.top, selectedStage != .play && StudioLayoutExperiment.includes("player") ? 85 : 18)
                    .allowsHitTesting(false)
            }
        }
        .alert("SonusTemper", isPresented: Binding(
            get: { model.error != nil },
            set: { if !$0 { model.dismissError() } }
        )) {
            Button("OK") { model.dismissError() }
        } message: {
            Text(model.error ?? "")
        }
        .task(id: model.notice) {
            guard let notice = model.notice else { return }
            do {
                try await Task.sleep(for: .seconds(6))
                model.dismissNotice(notice)
            } catch {
                // A later operation replaced this notice.
            }
        }
        .task(id: model.isPlaying) {
            let clock = ContinuousClock()
            while !Task.isCancelled, model.refreshPlaybackDisplay(publishTelemetry: !StudioLayoutExperiment.muteDisplay) {
                do {
                    try await clock.sleep(for: .milliseconds(33), tolerance: .milliseconds(4))
                } catch {
                    return
                }
            }
        }
        .task {
            if catalog == nil {
                catalog = try? await RenderBridge.catalog()
                let tone = currentTrackProcessing
                model.updateLiveMonitor(processing: tone, preset: livePreset(for: tone))
            }
        }
        .onAppear {
            if !StudioLayoutExperiment.includes(selectedStage.rawValue.lowercased()),
               let initial = Stage.allCases.first(where: { StudioLayoutExperiment.includes($0.rawValue.lowercased()) }) {
                selectedStage = initial
            }
            model.setMonitorSpectrumEnabled(selectedStage == .tone || selectedStage == .play)
        }
        .onChange(of: selectedStage) { model.setMonitorSpectrumEnabled($0 == .tone || $0 == .play) }
        .onChange(of: currentTrackProcessing) { processing in
            model.validateToneAudition(processing)
            model.updateLiveMonitor(processing: processing, preset: livePreset(for: processing))
        }
        .onChange(of: model.settings) { _ in
            if let album = activeAlbum {
                model.saveSession(album, automatically: true)
            }
        }
        .task(id: library.selectedAlbum) {
            await model.loadSession(library.selectedAlbum, tracks: library.tracks)
        }
    }

    private func stagePanel(_ stage: Stage) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                stageControls(stage)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .disabled(stage != .play && (model.sessionLoading || model.busy != nil))
        }
    }

    @ViewBuilder private func stageControls(_ stage: Stage) -> some View {
        switch stage {
        case .cleanup, .manual:
            if StudioLayoutExperiment.includes("noise") {
                NoiseControls(processing: processingBinding(for: libraryTrackName), model: model,
                              catalog: catalog, manual: stage == .manual, showSpectrum: selectedStage == stage)
                    .id("noise-removal")
                Divider()
            }
            CleanupControls(processing: processingBinding(for: libraryTrackName), model: model,
                            manual: stage == .manual)
        case .tone:
        HStack {
            Toggle("Bypass EQ", isOn: processing.eqBypass)
            Toggle("Stereo Guardrails", isOn: processing.guardrails)
            if let name = libraryTrackName {
                Toggle("Apply tone to full album", isOn: Binding(
                    get: { model.settings.shareTone },
                    set: { enabled in
                        let tone = currentTrackProcessing
                        model.settings.shareTone = enabled
                        if enabled { model.settings.setSharedTone(tone) }
                    }
                ))
                if model.settings.trackOverrides[name] != nil {
                    Button("Use Album Tone for This Song") {
                        let album = model.settings.processing
                        model.settings.trackOverrides[name]?.copyTone(from: album)
                    }
                }
            }
        }
        if libraryTrackName != nil {
            Text(model.settings.shareTone ? "All songs use this EQ and stereo setup. Cleanup stays per song." : "Editing this song only.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        EQResponseEditor(settings: processing, catalog: catalog, playback: model.playback,
                         repairOffset: model.sourcePlayhead - model.time, presetControls: {
            ToneControls(settings: processing, catalog: catalog, section: .preset)
        }) { preview in
            guard model.side == .live else { return }
            let value = preview ?? currentTrackProcessing
            model.updateLiveMonitor(processing: value, preset: livePreset(for: value))
        }
        .id(model.source)
        ToneControls(settings: processing, catalog: catalog, section: .adjustments)
        DisclosureGroup("Saved tone presets") {
            TonePresetControls(processing: processing, database: model.sessionDatabase)
        }
        HStack {
            Button(processing.wrappedValue.preset == "none" ? "Compare Tone" : "Compare Preset") {
                model.audition("tone", title: "Tone comparison", processing: processing.wrappedValue)
            }
            .help("Compare at matched loudness with preset compression. Live Monitor previews EQ and stereo width.")
            Button("Compare EQ") {
                model.audition("eq", title: "EQ comparison", processing: processing.wrappedValue)
            }
        }
        .disabled(model.source == nil || model.busy != nil)
        if library.album != nil && library.stage == .mastered {
            Text("Album reviews from existing masters use loudness only. Review WAV applies tone to the open file.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        case .loudness:
        LoudnessControls(settings: $model.settings, catalog: catalog,
                         preferredProfileID: model.preferredLoudnessProfileID, selectProfile: model.selectLoudnessProfile)
        Text("Fixed gain respects the WAV true peak ceiling. Review reports decoded MP3 peaks separately.")
            .font(.caption)
            .foregroundStyle(.secondary)
        let comparison = model.loudnessWaveforms
        let savedMaster = library.stage == .raw ? libraryTrackName.flatMap { library.assets?.finalWAVs?[$0] } : nil
        LoudnessWaveforms(
            source: comparison?.before ?? model.originalWaveform,
            rendered: comparison?.after,
            savedMaster: savedMaster.map { URL(fileURLWithPath: $0) }
        )
        if let album = model.albumReview {
            albumReviewSummary(album)
        }
        if let album = activeAlbum {
            Button("Measure Full Songs") { model.measureAlbum(album, tracks: library.tracks) }
                .disabled(model.busy != nil)
            if model.measurementsAlbum == album {
                ForEach(library.tracks) { track in
                    if let reading = model.measurements[track.name] {
                        HStack {
                            Text(track.name).lineLimit(1)
                            Spacer()
                            metric("Source", reading.source?.lufs, unit: "LUFS")
                            metric("Source range", reading.source?.lra, unit: "LU")
                            if let status = reading.finalStatus {
                                Text(status).font(.caption)
                            } else {
                                metric("Final", reading.final?.lufs, unit: "LUFS")
                                metric("Final range", reading.final?.lra, unit: "LU")
                            }
                        }
                    } else if let problem = model.measurementProblems[track.name] {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.name)
                            Text(problem).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        case .tags:
            if let album = activeAlbum {
                AlbumTagsEditor(album: album, tracks: library.tracks, settings: $model.settings,
                                readOnlyRoots: library.roots) {
                    await library.loadAssets(for: album)
                }
                .id(album)
            } else {
                Text("Select a library album to edit its tags, artwork, and lyrics.")
                    .foregroundStyle(.secondary)
            }
        case .finalize:
            finalize
        case .play:
            AlbumPlayer(
                album: activeAlbum, tracks: model.settings.orderedTracks(library.tracks, name: \.name), covers: library.assets?.covers ?? [],
                model: model, active: selectedStage == .play && !showingFullScreenVisualizer,
                playTrack: playAlbumTrack, moveTrack: moveSong, canMoveTrack: canMoveSong,
                showFullScreen: showFullScreenVisualizer
            )
        }
    }

    private var libraryTrackName: String? {
        guard activeAlbum != nil, let source = model.source?.standardizedFileURL else { return nil }
        return library.tracks.first { $0.url.standardizedFileURL == source }?.name
    }

    private var processing: Binding<StudioProcessing> {
        let binding = processingBinding(for: libraryTrackName)
        return Binding(get: { currentTrackProcessing }, set: { value in
            let previous = currentTrackProcessing
            if model.settings.shareTone { model.settings.setSharedTone(value) }
            else { binding.wrappedValue = value }
            var before = value
            before.copyTone(from: previous)
            if before != value, model.side != .live, !value.eqBypass,
               value.voicingEnabled || value.manualBands.contains(where: \.enabled),
               library.stage == .raw || libraryTrackName == nil {
                let effective = currentTrackProcessing
                model.chooseLiveMonitor(processing: effective, preset: livePreset(for: effective))
            }
        })
    }

    private var currentTrackProcessing: StudioProcessing {
        var value = processingBinding(for: libraryTrackName).wrappedValue
        if model.settings.shareTone { value.copyTone(from: model.settings.processing) }
        return value
    }

    private func livePreset(for processing: StudioProcessing) -> StudioCatalog.Preset? {
        catalog?.presets.first {
            $0.id == processing.preset || $0.id == "album-v1/" + processing.preset
        }
    }

    private func processingBinding(for name: String?) -> Binding<StudioProcessing> {
        return Binding(
            get: { name.flatMap { model.settings.trackOverrides[$0] } ?? model.settings.processing },
            set: { value in
                if let name {
                    model.settings.trackOverrides[name] = value
                } else {
                    model.settings.setAlbumProcessing(value)
                }
            }
        )
    }

    private var playerPanel: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(library.artist ?? "Album Studio")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(model.reviewedAlbumSource?.url.lastPathComponent ?? library.album ?? "Production library")
                        .font(.title2.bold())
                        .lineLimit(1)
                    if let track = model.review?.name ?? model.source?.lastPathComponent {
                        Text(track).lineLimit(1)
                    }
                    if let album = model.reviewedAlbumSource {
                        Text("Album review · \(album.url.lastPathComponent) · \(album.stage.title)")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if !library.tracks.isEmpty {
                    VStack(alignment: .trailing) {
                        Text("\(library.tracks.count) \(library.tracks.count == 1 ? "song" : "songs")")
                        if let pending = library.assets?.pending {
                            Text(pending == 0 ? "All processed" : "\(pending) to process")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

            }

            if let waveform = model.waveform {
                HStack(alignment: .top, spacing: 12) {
                    VStack(spacing: 5) {
                        let height: CGFloat = 145
                        WaveformView(waveform: waveform, duration: model.duration, time: model.time,
                                     passage: model.visiblePassage, telemetry: model.playback,
                                     minimumHeight: height, seek: model.seek)
                            .frame(height: height)
                        if library.stage == .raw || libraryTrackName == nil {
                            repairPassageStrip(duration: model.duration)
                        }
                        transport
                    }
                    PlaybackChannelMeters(telemetry: model.playback,
                                          playing: model.isPlaying, reset: model.resetMonitorMeasurements)
                        .id(model.source)
                }
            } else {
                Text("Select a song in the library or drop WAVs here to add them.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 110)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .background(StudioVisualStyle.panel, in: RoundedRectangle(cornerRadius: 8))
    }

    private func repairPassageStrip(duration: Double) -> some View {
        VStack(spacing: 2) {
            GeometryReader { geometry in
                let width = max(geometry.size.width, 1)
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                    if let passage = model.visiblePassage, duration > 0 {
                        RoundedRectangle(cornerRadius: 4).fill(StudioVisualStyle.selection.opacity(0.28))
                            .frame(width: width * CGFloat((passage.upperBound - passage.lowerBound) / duration))
                            .offset(x: width * CGFloat(passage.lowerBound / duration))
                    }
                    Text("Drag to select a repair range")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 2).onChanged { value in
                    let start = Double(min(1, max(0, value.startLocation.x / width))) * duration
                    let end = Double(min(1, max(0, value.location.x / width))) * duration
                    model.selectWaveformPassage(from: start, to: end)
                })
            }
            .frame(height: 23)
            .disabled(model.busy != nil)
            .accessibilityLabel("Repair range")
            .accessibilityHint("Drag to mark a passage, or enter start and end in Cleanup and Repair.")
            let processing = currentTrackProcessing
            let findings = model.findings ?? []
            if duration > 0 {
                GeometryReader { geometry in
                    let width = geometry.size.width
                    let offset = model.sourcePlayhead - model.time
                    ZStack(alignment: .topLeading) {
                        ForEach(findings) { finding in
                            let start = max(0, finding.start - offset)
                            let end = min(duration, finding.end - offset)
                            if end > start {
                                Capsule().fill(Color.orange.opacity(0.7))
                                    .frame(width: max(3, width * CGFloat((end - start) / duration)), height: 3)
                                    .offset(x: width * CGFloat(start / duration))
                                    .accessibilityHidden(true)
                            }
                        }
                        ForEach(processing.repairs) { repair in
                            let start = max(0, repair.start - offset)
                            let end = min(duration, (repair.end ?? model.sourceDuration) - offset)
                            if end > start {
                                Button {
                                    model.selectPassage(from: repair.start, to: repair.end ?? model.sourceDuration)
                                    model.locateSource(at: repair.start)
                                } label: {
                                    Capsule()
                                        .fill((repair.enabled && processing.cleanupEnabled ? StudioVisualStyle.selection : Color.secondary).opacity(0.8))
                                        .frame(width: max(6, width * CGFloat((end - start) / duration)), height: 5)
                                }
                                .buttonStyle(.plain)
                                .offset(x: width * CGFloat(start / duration), y: 5)
                                .accessibilityLabel("Repair at \(formattedTime(repair.start))")
                            }
                        }
                    }
                    .clipped()
                }
                .frame(height: 12)
            }
        }
    }

    private var transport: some View {
        VStack(spacing: 10) {
            HStack {
                Button { moveSong(by: -1) } label: {
                    Image(systemName: "backward.end.fill")
                }
                .disabled(!model.canBrowseSongs(in: library.selectedAlbum) || !canMoveSong(by: -1))
                .accessibilityLabel("Previous song")
                Button {
                    model.togglePlayback()
                } label: {
                    Label(model.isPlaying ? "Pause" : "Play", systemImage: model.isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 70)
                }
                .keyboardShortcut(.space, modifiers: [])
                Button { moveSong(by: 1) } label: {
                    Image(systemName: "forward.end.fill")
                }
                .disabled(!model.canBrowseSongs(in: library.selectedAlbum) || !canMoveSong(by: 1))
                .accessibilityLabel("Next song")
                Button {
                    model.seek(to: model.time - 5)
                } label: {
                    Image(systemName: "gobackward.5")
                }
                .accessibilityLabel("Back five seconds")
                Button {
                    model.seek(to: model.time + 5)
                } label: {
                    Image(systemName: "goforward.5")
                }
                .accessibilityLabel("Forward five seconds")

                StudioPlaybackValue(telemetry: model.playback, project: \.readoutTime) { time in
                    Text("\(formattedTime(time)) / \(formattedTime(model.duration))")
                        .font(.caption.monospacedDigit())
                }
                Spacer(minLength: 4)
                Slider(value: $model.listeningVolume, in: 0...1) {
                    Label("Listening volume", systemImage: "speaker.wave.2")
                        .labelStyle(.iconOnly)
                }
                .frame(width: 100)
                .controlSize(.small)
                .accessibilityLabel("Listening volume")
                .help("Listening volume")
            }
            HStack {
                if let passage = model.passage {
                    Text("\(formattedTime(passage.lowerBound))–\(formattedTime(passage.upperBound))")
                        .font(.caption.monospacedDigit())
                    Toggle("Loop passage", isOn: $model.loopsPassage)
                        .toggleStyle(.button)
                    Button("Clear") { model.clearPassage() }
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack { playbackSources; Spacer(minLength: 8); playerTools }
                VStack(alignment: .leading, spacing: 6) { playbackSources; playerTools }
            }
            if model.side == .live, let source = model.monitorSource {
                Text("Live Monitor · \(source)").font(.caption).foregroundStyle(.secondary)
            }
            if let title = model.auditionTitle, title != "Post Cleanup" {
                HStack {
                    Text(title).font(.caption).foregroundStyle(.secondary)
                    let sides = model.availablePlaybackSides.filter {
                        $0 == .before || $0 == .after || $0 == .removed || $0 == .preview
                    }
                    if sides.count > 1, sides.contains(model.side) {
                        Picker("Audition", selection: Binding(get: { model.side }, set: { model.select($0) })) {
                            ForEach(sides, id: \.self) { side in Text(side.rawValue).tag(side) }
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                    Button("Exit audition") { model.endAudition() }
                }
            }
            if model.side == .original || model.side == .reviewed, model.canMatchLoudness {
                Toggle("Match levels", isOn: $model.matchLoudness)
                    .help("Attenuates the louder file for listening. The export is unaffected.")
            }
        }
        .disabled(model.busy != nil && !model.isRenderingAlbum)
    }

    private var playbackSources: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) { originalAndCleanup; liveAndReview }
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 5) {
                originalAndCleanup
                liveAndReview
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playback source")
    }

    private var originalAndCleanup: some View {
        HStack(spacing: 5) {
            playbackSource("Original", active: model.side == .original) { model.select(.original) }
            if library.stage == .raw || libraryTrackName == nil {
                playbackSource("Post Cleanup", active: model.side == .preview && model.auditionTitle == "Post Cleanup") {
                    model.audition("cleanup", title: "Post Cleanup", processing: processingBinding(for: libraryTrackName).wrappedValue)
                }
                .disabled(model.source == nil || model.busy != nil)
            }
        }
    }

    private var liveAndReview: some View {
        HStack(spacing: 5) {
            if library.stage == .raw || libraryTrackName == nil {
                playbackSource("Live Monitor", active: model.side == .live) {
                    let processing = currentTrackProcessing
                    model.chooseLiveMonitor(processing: processing, preset: livePreset(for: processing))
                }
                .disabled(model.source == nil || model.busy != nil)
            }
            if model.availablePlaybackSides.contains(.reviewed) {
                playbackSource("Reviewed WAV", active: model.side == .reviewed) { model.select(.reviewed) }
            }
        }
    }

    private var playerTools: some View {
            HStack(spacing: 5) {
                Toggle("Mono", isOn: $model.monitorMono)
                    .toggleStyle(.button)
                    .disabled(!model.monitorAvailable)
                if model.side == .live {
                    Toggle("Protect peaks", isOn: $model.protectMonitorPeaks)
                        .help("Playback-only peak protection for Live Monitor.")
                }
            }
            .fixedSize(horizontal: true, vertical: false)
    }

    private func playbackSource(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .tint(active ? Color.accentColor : Color.secondary)
            .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func canMoveSong(by offset: Int) -> Bool {
        if model.isRenderingAlbum { return neighbor(by: offset) != nil }
        if model.albumReview != nil { return model.neighboringReviewedTrack(by: offset) != nil }
        return neighbor(by: offset) != nil
    }

    private func neighbor(by offset: Int) -> LibraryListing.Source? {
        let tracks = model.settings.orderedTracks(library.tracks, name: \.name)
        guard let source = model.source?.standardizedFileURL,
              let index = tracks.firstIndex(where: { $0.url.standardizedFileURL == source }),
              tracks.indices.contains(index + offset) else { return nil }
        return tracks[index + offset]
    }

    private func playAlbumTrack(_ track: LibraryListing.Source) {
        guard let album = activeAlbum else { return }
        model.loopsPassage = false
        model.openLibraryTrack(track, in: album, autoplay: true)
        library.remember(track: track.name)
    }

    private func moveSong(by offset: Int) {
        if model.isRenderingAlbum {
            if let album = library.selectedAlbum, let track = neighbor(by: offset) {
                model.openLibraryTrack(track, in: album)
                library.remember(track: track.name)
            }
            return
        }
        if let track = model.neighboringReviewedTrack(by: offset) {
            let processing = model.settings.trackOverrides[track] ?? model.settings.processing
            model.openReviewedTrack(track, keepingPlayback: true, processing: processing, preset: livePreset(for: processing))
            if model.reviewedAlbumSource == library.selectedAlbum { library.remember(track: track) }
        } else if model.albumReview == nil, let track = neighbor(by: offset) {
            let processing = model.settings.trackOverrides[track.name] ?? model.settings.processing
            if model.open(track.url, keepingPlayback: true, processing: processing,
                          preset: livePreset(for: processing), album: library.selectedAlbum) {
                library.remember(track: track.name)
            }
        }
    }

    private func metrics(_ review: ReviewedAudio) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 18) {
                metric("Original", review.originalLUFS, unit: "LUFS")
                metric("Reviewed", review.reviewedLUFS, unit: "LUFS")
                metric("WAV peak", review.truePeak, unit: "dBTP")
                if let mp3Peak = review.mp3TruePeak {
                    metric("Decoded MP3 peak", mp3Peak, unit: "dBTP")
                }
            }
            if review.mp3PeakWarning == true {
                Text("Decoded MP3 peak exceeds the selected ceiling.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func albumReviewSummary(_ album: ReviewedAlbum) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Reviewed track", selection: Binding(
                get: { model.review?.name ?? "" },
                set: { model.openReviewedTrack($0) }
            )) {
                ForEach(album.tracks.compactMap(\.name), id: \.self) { name in
                    Text(name).tag(name)
                }
            }
            .disabled(model.busy != nil)
            HStack(spacing: 18) {
                metric("Target", album.loudness.targetLUFS, unit: "LUFS")
                metric("Achieved", album.loudness.achievedLUFS, unit: "LUFS")
                metric("Ceiling", album.loudness.ceiling, unit: "dBTP")
                Text(album.loudness.balance == "album" ? "Shared gain" : "Per-track gain")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let limits = album.loudness.limits {
                ForEach(limits) { limit in
                    HStack {
                        Text(album.loudness.balance == "album" ? "Album gain limited by" : "Song gain limited by")
                        Button(limit.track) {
                            model.openReviewedTrack(limit.track, at: max(0, (limit.time ?? 0) - 0.5), autoplay: true)
                        }
                        Text("\(limit.shortfall, specifier: "%.1f") dB less gain")
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }
            }
        }
    }

    private func metric(_ caption: String, _ value: Double?, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let value, value.isFinite {
                Text("\(value, specifier: "%.1f") \(unit)")
                    .monospacedDigit()
            } else {
                Text("Unavailable")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let message = model.busy {
                RenderProgressView(progress: model.renderProgress, message: message)
            } else if model.sessionLoading {
                ProgressView("Opening album draft…")
            } else if let notice = model.notice {
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var finalize: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let album = activeAlbum {
                let ready = model.canExportFinalizedAlbum(album)
                Text(ready
                     ? "Listen to the finished tracks here, or export the WAV and MP3 files to a folder you choose."
                     : "Finalize renders the full album and replaces existing outputs in its library folders. Original WAVs are preserved.")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Optional formats").font(.headline)
                    HStack {
                        Toggle("FLAC (lossless)", isOn: $finalizeFLAC)
                        Toggle("AAC (256 kbps)", isOn: $finalizeAAC)
                        Toggle("Ogg Opus (160 kbps)", isOn: $finalizeOpus)
                    }
                    .toggleStyle(.checkbox)
                }
                if album.stage == .mastered {
                    Text("Switch to Raw WAVs to finalize and keep the existing master sources intact.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button {
                        model.finalizeAlbum(album, sourceFiles: library.tracks, formats: extraFormats)
                    } label: {
                        Label("Finalize Album", systemImage: "checkmark.circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(model.busy != nil || model.sessionLoading || album.stage != .raw)
                    Button("Update MP3 Tags") { model.updateAlbumTags(album) }
                        .disabled(model.busy != nil || model.sessionLoading ||
                                  library.assets?.stages?["mp3s"]?.isEmpty != false)
                        .help("Update tags on the existing MP3s without changing their audio or re-rendering the album.")
                    Button("Export Album…") { model.chooseAlbumExport(for: album) }
                        .disabled(!ready || model.busy != nil || model.sessionLoading)
                    if model.reviewedAlbumSource == album {
                        Button("Review Album") {
                            selectedStage = .play
                            model.loopsPassage = false
                            if model.availablePlaybackSides.contains(.reviewed) { model.select(.reviewed) }
                        }
                    }
                    Button("Review Selected WAV") { model.render(); selectedStage = .play }
                        .disabled(model.source == nil || model.busy != nil || model.sessionLoading)
                }
                Button("Add or Update in Apple Music") { model.sendAlbumToMusic(album) }
                    .disabled(!ready || model.busy != nil || model.sessionLoading)
                    .help("Import the finished MP3s into Music, or update tags for tracks SonusTemper already imported.")
                if model.review != nil && model.reviewedAlbumSource == nil {
                    Button("Export Reviewed WAV…") { model.chooseExport() }
                        .disabled(!model.currentReviewMatchesSettings || model.busy != nil)
                }
            } else {
                Text("Render the selected WAV, then listen and export the reviewed file.")
                    .foregroundStyle(.secondary)
                if model.review != nil && !model.currentReviewMatchesSettings {
                    Text("Settings changed. Render a new review to export.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Review WAV") { model.render(); selectedStage = .play }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.source == nil || model.busy != nil || model.sessionLoading)
                    Button("Export Reviewed WAV…") { model.chooseExport() }
                        .disabled(model.review == nil || model.reviewedAlbumSource != nil ||
                                  !model.currentReviewMatchesSettings || model.busy != nil)
                }
            }
            if let review = model.review {
                metrics(review)
            }
            if let album = model.albumReview {
                reviewedDelivery(album)
            }
            if let album = activeAlbum {
                DeliveryControls(album: album, readOnlyRoots: library.roots, model: model)
                Divider()
                Text("Review History").font(.headline)
                Text("Reopen a previous review or manage its cached files.")
                    .font(.caption).foregroundStyle(.secondary)
                if let problem = model.historyProblem {
                    Text(problem).font(.callout).foregroundStyle(.red)
                }
                if model.history.isEmpty && model.historyProblem == nil {
                    Text("No reviews yet.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(model.history) { job in
                    HStack {
                        VStack(alignment: .leading) {
                            if let created = job.createdAt {
                                Text(Date(timeIntervalSince1970: created).formatted(.dateTime.month().day().hour().minute()))
                            }
                            Text(job.stage ?? job.status.capitalized).font(.caption).foregroundStyle(.secondary)
                            if let error = job.error { Text(error).font(.caption).foregroundStyle(.red) }
                            ForEach(job.exports?.indices ?? 0..<0, id: \.self) { index in
                                if let exports = job.exports {
                                    Text(exports[index].destination).lineLimit(1).font(.caption)
                                }
                            }
                        }
                        Spacer()
                        if job.status == "ready" {
                            Button("Reopen Review") {
                                model.reopenReview(job, in: album, tracks: library.tracks)
                                selectedStage = .play
                            }
                            .disabled(model.busy != nil)
                        }
                    }
                }
                HStack {
                    Button("Save Album Draft") { model.saveSession(album) }
                        .disabled(model.sessionLoading || model.busy != nil)
                    Button("Refresh Review History") { Task { await model.refreshHistory(for: album) } }
                        .disabled(model.sessionLoading || model.busy != nil)
                    Button("Free Review Cache Space…") { confirmReviewCleanup = true }
                        .disabled(model.sessionLoading || model.busy != nil)
                }
                .confirmationDialog("Free space by removing expired review files?", isPresented: $confirmReviewCleanup,
                                    titleVisibility: .visible) {
                    Button("Remove Expired Renders", role: .destructive) { model.pruneExpiredReviews(for: album) }
                } message: {
                    Text("This frees space in the private review cache and keeps the history, source files and exports.")
                }
            }
        }
    }

    private func reviewedDelivery(_ album: ReviewedAlbum) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
            GridRow {
                Text("Listen")
                Text("Gain")
                Text("WAV LUFS")
                Text("WAV dBTP")
                Text("MP3 dBTP")
            }
            .font(.caption.bold())
            ForEach(album.tracks.indices, id: \.self) { index in
                let track = album.tracks[index]
                GridRow {
                    if let name = track.name {
                        Button(name) {
                            selectedStage = .play
                            model.openReviewedTrack(name, autoplay: true)
                        }
                            .lineLimit(1)
                    } else {
                        Text("Track \(index + 1)")
                    }
                    decimal(track.gain)
                    decimal(track.reviewedLUFS)
                    decimal(track.truePeak)
                    decimal(track.mp3TruePeak)
                        .foregroundStyle(track.mp3PeakWarning == true ? Color.orange : Color.primary)
                }
            }
        }
        .monospacedDigit()
    }

    private func decimal(_ value: Double?) -> Text {
        if let value, value.isFinite {
            return Text("\(value, specifier: "%.1f")")
        }
        return Text("—")
    }

}

private func formattedTime(_ seconds: Double) -> String {
    let tenths = Int((seconds * 10).rounded(.down))
    return String(format: "%d:%02d.%d", tenths / 600, tenths / 10 % 60, tenths % 10)
}

struct WaveformView: View {
    let waveform: AudioWaveform
    let duration: Double
    let time: Double
    let passage: ClosedRange<Double>?
    let clips: [ClosedRange<Double>]
    let telemetry: StudioPlaybackTelemetry?
    let minimumHeight: CGFloat
    let seek: (Double) -> Void
    @GestureState private var previewPosition: Double?

    init(
        waveform: AudioWaveform, duration: Double, time: Double,
        passage: ClosedRange<Double>? = nil,
        clips: [ClosedRange<Double>] = [], telemetry: StudioPlaybackTelemetry? = nil,
        minimumHeight: CGFloat = 145, seek: @escaping (Double) -> Void
    ) {
        self.waveform = waveform
        self.duration = duration
        self.time = time
        self.passage = passage
        self.clips = clips
        self.telemetry = telemetry
        self.minimumHeight = minimumHeight
        self.seek = seek
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                WaveformSignal(waveform: waveform).equatable()
                if let telemetry {
                    StudioPlaybackValue(telemetry: telemetry, project: { $0.monitorReading?.clips ?? [] }) { clips in
                        WaveformAnnotations(duration: duration, passage: passage, clips: clips).equatable()
                    }
                    PlaybackPlotLayer(telemetry: telemetry,
                                      plot: .cursor(range: 0...max(0, duration), offset: 0,
                                                    clamp: true, preview: previewPosition),
                                      color: .labelColor, lineWidth: 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                } else {
                    WaveformAnnotations(duration: duration, passage: passage, clips: clips).equatable()
                    cursor(at: previewPosition ?? time, width: geometry.size.width)
                }
            }
            .background(.quaternary)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).updating($previewPosition) { drag, position, _ in
                position = Double(min(max(drag.location.x / max(geometry.size.width, 1), 0), 1)) * duration
            }.onEnded { drag in
                seek(Double(min(max(drag.location.x / max(geometry.size.width, 1), 0), 1)) * duration)
            })
        }
        .frame(minHeight: minimumHeight, idealHeight: max(minimumHeight, 200))
        .accessibilityLabel("Audio waveform")
        .accessibilityHint("Adjust to move playback by five seconds.")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: seekBy(5)
            case .decrement: seekBy(-5)
            @unknown default: break
            }
        }
    }

    private func seekBy(_ seconds: Double) {
        let position = telemetry?.frame.time ?? time
        seek(min(duration, max(0, position + seconds)))
    }

    private func cursor(at time: Double, width: CGFloat) -> some View {
        Rectangle().fill(Color.primary).frame(width: 2)
            .offset(x: width * CGFloat(duration > 0 ? time / duration : 0))
            .allowsHitTesting(false)
    }
}

private struct WaveformAnnotations: View, Equatable {
    let duration: Double
    let passage: ClosedRange<Double>?
    let clips: [ClosedRange<Double>]

    var body: some View {
        Canvas(rendersAsynchronously: true) { context, size in
            guard duration > 0 else { return }
            if let passage {
                let left = size.width * CGFloat(passage.lowerBound / duration)
                let right = size.width * CGFloat(passage.upperBound / duration)
                context.fill(Path(CGRect(x: left, y: 0, width: right - left, height: size.height)),
                             with: .color(StudioVisualStyle.selection.opacity(0.26)))
            }
            for span in clips {
                let left = size.width * CGFloat(min(duration, max(0, span.lowerBound)) / duration)
                let right = size.width * CGFloat(min(duration, max(0, span.upperBound)) / duration)
                context.fill(Path(CGRect(x: left, y: 0, width: max(1, right - left), height: size.height)),
                             with: .color(.red.opacity(0.22)))
            }
        }
    }
}

private struct LoudnessWaveforms: View {
    let source: AudioWaveform?
    let rendered: AudioWaveform?
    let savedMaster: URL?
    @State private var loaded: (url: URL, waveform: AudioWaveform)?
    @State private var unavailable: URL?

    private var after: AudioWaveform? {
        rendered ?? (loaded?.url == savedMaster ? loaded?.waveform : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Before and After").font(.headline)
            if let source {
                HStack(spacing: 14) {
                    Label("Source", systemImage: "waveform").foregroundStyle(.orange)
                    Label("Mastered", systemImage: "waveform")
                        .foregroundStyle(after == nil ? Color.secondary : StudioVisualStyle.signal)
                }
                .font(.caption)
                ZStack {
                    WaveformSignal(waveform: source, color: .orange).equatable().opacity(0.75)
                    if let after {
                        WaveformSignal(waveform: after).equatable().opacity(0.62)
                    }
                }
                .frame(height: 105)
                .accessibilityLabel(after == nil ? "Source waveform" : "Overlaid source and mastered waveforms on the same scale")
                if after == nil {
                    if savedMaster == nil {
                        Text("Review or finalize the album to overlay the mastered waveform.")
                    } else if unavailable == savedMaster {
                        Text("The saved mastered waveform couldn’t be loaded.")
                    } else {
                        Text("Loading mastered waveform…")
                    }
                }
            } else {
                Text("Select a song to see its source waveform.")
            }
        }
        .font(.callout)
        .task(id: savedMaster) {
            loaded = nil
            unavailable = nil
            guard let savedMaster else { return }
            do {
                let waveform = try await AudioWaveform.load(savedMaster)
                guard !Task.isCancelled else { return }
                loaded = (savedMaster, waveform)
            } catch {
                if !Task.isCancelled { unavailable = savedMaster }
            }
        }
    }
}

private struct WaveformSignal: View, Equatable {
    let waveform: AudioWaveform
    var color: Color = StudioVisualStyle.signal

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.waveform.displayID == rhs.waveform.displayID && lhs.color == rhs.color
    }

    var body: some View {
        Canvas(rendersAsynchronously: true) { context, size in
            let middle = size.height / 2
            let stride = size.width / CGFloat(max(waveform.peaks.count, 1))
            let center = Path { path in
                path.move(to: CGPoint(x: 0, y: middle))
                path.addLine(to: CGPoint(x: size.width, y: middle))
            }
            context.stroke(center, with: .color(.secondary.opacity(0.25)), lineWidth: 1)
            let peaks = Path { path in
                for (index, peak) in waveform.peaks.enumerated() where peak.low.isFinite && peak.high.isFinite {
                    let x = (CGFloat(index) + 0.5) * stride
                    path.move(to: CGPoint(x: x, y: middle - CGFloat(peak.high) * middle))
                    path.addLine(to: CGPoint(x: x, y: middle - CGFloat(peak.low) * middle))
                }
            }
            context.stroke(peaks, with: .color(color), lineWidth: max(1, stride))
        }
    }
}

private struct RenderProgressView: View {
    @ObservedObject var progress: StudioRenderProgress
    let message: String

    var body: some View {
        HStack {
            ProgressView().controlSize(.small)
            Text(progress.snapshot?.stage ?? message)
            if let completed = progress.snapshot?.completed, let total = progress.snapshot?.total, total > 0 {
                ProgressView(value: Double(completed), total: Double(total))
                    .frame(width: 90)
                Text("\(completed)/\(total)").monospacedDigit()
            }
        }
    }
}

// A slow-changing control subscribes to its own values rather than the
// ObservableObject's full frame, which also carries the playhead and spectrum.
@MainActor
struct StudioPlaybackValue<Value: Equatable, Content: View>: View {
    let telemetry: StudioPlaybackTelemetry
    let project: (StudioPlaybackTelemetry.Frame) -> Value
    @ViewBuilder let content: (Value) -> Content
    @State private var value: Value

    init(telemetry: StudioPlaybackTelemetry, project: @escaping (StudioPlaybackTelemetry.Frame) -> Value,
         @ViewBuilder content: @escaping (Value) -> Content) {
        self.telemetry = telemetry
        self.project = project
        self.content = content
        _value = State(initialValue: project(telemetry.frame))
    }

    var body: some View {
        content(value)
            .onChange(of: project(telemetry.frame)) { next in
                if value != next { value = next }
            }
            .onReceive(telemetry.$frame.map(project).removeDuplicates()) { next in
                if value != next { value = next }
            }
    }
}

private struct OpenToolsWindow: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open Tools") { openWindow(id: "legacy-tools") }
    }
}

private struct OpenStudioHelp: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("SonusTemper Help") { openWindow(id: "documentation") }
    }
}
