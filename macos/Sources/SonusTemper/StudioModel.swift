import AppKit
import AVFoundation
import Combine
import CryptoKit
import Foundation
import os.signpost
import UniformTypeIdentifiers

var nativeStudioSupport: URL {
    let base = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library", isDirectory: true)
        .appendingPathComponent("Application Support", isDirectory: true)
        .appendingPathComponent("SonusTemper Native", isDirectory: true)
    guard let identifier = Bundle.main.bundleIdentifier,
          identifier != "net.jasondaemon.sonustemper.native-preview" else { return base }
    return base.appendingPathComponent(identifier, isDirectory: true)
}

let studioPlaybackTrace = OSLog(subsystem: "net.jasondaemon.sonustemper", category: .pointsOfInterest)

enum PlaybackSide: String, CaseIterable, Hashable, Sendable {
    case original = "Original"
    case reviewed = "Reviewed WAV"
    case live = "Live Monitor"
    case before = "Before"
    case after = "After"
    case removed = "Removed"
    case preview = "Audition"
}

@MainActor
final class StudioPlaybackTelemetry: ObservableObject {
    struct Frame {
        var time = 0.0
        var readoutTime = 0.0
        var channelPeaks: [Double] = []
        var heldPeaks = [-60.0, -60.0]
        var monitorReading: LiveMonitorReading?
    }

    @Published private(set) var frame = Frame()
    private var peakDeadlines = [0.0, 0.0]
    private var lastPeakSample: Double?
    private var lastReadoutSample: Double?

    fileprivate func update(
        time: Double, channelPeaks: [Double], monitorReading: LiveMonitorReading? = nil,
        sampledAt clock: Double? = nil
    ) {
        var next = frame
        next.time = time
        next.channelPeaks = channelPeaks
        next.monitorReading = monitorReading
        if let clock {
            next.heldPeaks = peakMarkers(for: channelPeaks, at: clock)
            if clock - (lastReadoutSample ?? -.infinity) >= 0.095 {
                next.readoutTime = time
                lastReadoutSample = clock
            }
        } else {
            next.readoutTime = time
            lastReadoutSample = nil
        }
        frame = next
    }

    fileprivate func move(to time: Double) {
        guard time != frame.time || time != frame.readoutTime else { return }
        var next = frame
        next.time = time
        next.readoutTime = time
        lastReadoutSample = nil
        frame = next
    }

    fileprivate func resetPeakMarkers() {
        peakDeadlines = [0, 0]
        lastPeakSample = nil
        if frame.heldPeaks != [-60, -60] { frame.heldPeaks = [-60, -60] }
    }

    fileprivate func releasePeakMarkers() -> Bool {
        guard frame.heldPeaks.contains(where: { $0 > -60 }) else { return false }
        let peaks = peakMarkers(for: [], at: ProcessInfo.processInfo.systemUptime)
        if peaks != frame.heldPeaks { frame.heldPeaks = peaks }
        return true
    }

    private func peakMarkers(for levels: [Double], at clock: Double) -> [Double] {
        let previous = lastPeakSample ?? clock
        lastPeakSample = clock
        return frame.heldPeaks.enumerated().map { channel, held in
            let sample = levels.indices.contains(channel) ? levels[channel] : -60
            let peak = sample.isFinite ? min(6, max(-60, sample)) : -60
            if peak > -60, peak >= held {
                peakDeadlines[channel] = clock + 1.15
                return peak
            }
            let release = max(0, clock - max(previous, peakDeadlines[channel]))
            return max(peak, held - 12 * release)
        }
    }
}

@MainActor
final class StudioRenderProgress: ObservableObject {
    struct Snapshot: Equatable {
        let stage: String?
        let completed: Int?
        let total: Int?
    }

    @Published private(set) var snapshot: Snapshot?

    @discardableResult
    func update(stage: String?, progress: StudioJobStatus.Progress?) -> Bool {
        let next = Snapshot(stage: stage, completed: progress?.completed, total: progress?.total)
        guard snapshot != next else { return false }
        snapshot = next
        return true
    }

    func clear() { snapshot = nil }
}

@MainActor
final class StudioModel: ObservableObject {
    @Published private(set) var source: URL?
    @Published private(set) var sourceAlbum: AlbumSource?
    @Published private(set) var waveform: AudioWaveform?
    @Published private(set) var review: ReviewedAudio?
    @Published private(set) var albumReview: ReviewedAlbum?
    @Published private var finalizedManifest: URL?
    @Published private(set) var finalizationID: String?
    @Published private(set) var reviewedAlbumSource: AlbumSource?
    @Published private(set) var renderedSettings: MasteringSettings?
    @Published private(set) var side = PlaybackSide.original
    @Published private(set) var duration = 0.0
    @Published private(set) var isPlaying = false
    @Published private(set) var busy: String?
    @Published private(set) var notice: String?
    @Published private(set) var error: String?
    @Published private(set) var passage: ClosedRange<Double>?
    @Published private(set) var monitorSource: String?
    @Published var monitorMono = false { didSet { updateVolume() } }
    @Published var protectMonitorPeaks = true { didSet { updateVolume() } }
    @Published private(set) var findings: [StudioFinding]?
    @Published private(set) var noiseMatches: [StudioFinding]?
    @Published private(set) var auditionTitle: String?
    @Published private(set) var measurements: [String: StudioLoudnessReading] = [:]
    @Published private(set) var measurementProblems: [String: String] = [:]
    @Published private(set) var measurementsAlbum: AlbumSource?
    @Published private(set) var sessionAlbum: AlbumSource?
    @Published private(set) var sessionLoading = false
    @Published private(set) var history: [StudioJob] = []
    @Published private(set) var historyProblem: String?
    @Published private(set) var isRenderingAlbum = false
    @Published private var browsingRenderAlbum: AlbumSource?
    @Published var loopsPassage = false
    @Published var listeningVolume = 1.0 {
        didSet { updateVolume() }
    }
    @Published var settings = StudioModel.newDraftSettings()
    @Published var matchLoudness = true {
        didSet { updateVolume() }
    }

    private static let loudnessDefaultKey = "nativeDefaultLoudnessProfile"

    var preferredLoudnessProfileID: String? {
        UserDefaults.standard.dictionary(forKey: Self.loudnessDefaultKey)?["id"] as? String
    }

    private static func newDraftSettings() -> MasteringSettings {
        var draft = MasteringSettings()
        let saved = UserDefaults.standard.dictionary(forKey: loudnessDefaultKey)
        if let lufs = saved?["lufs"] as? Double, (-70.0 ... -5.0).contains(lufs),
           let peak = saved?["peak"] as? Double, (-9.0 ... 0.0).contains(peak) {
            draft.lufs = lufs
            draft.peak = peak
        }
        return draft
    }

    func selectLoudnessProfile(_ profile: StudioCatalog.Profile) {
        guard let lufs = profile.lufs, let peak = profile.peak else { return }
        let ceiling = min(0, peak)
        let preference: [String: Any] = ["id": profile.id, "lufs": lufs, "peak": ceiling]
        UserDefaults.standard.set(preference, forKey: Self.loudnessDefaultKey)
        var updated = settings
        updated.lufs = lufs
        updated.peak = ceiling
        settings = updated
    }

    let playback = StudioPlaybackTelemetry()
    let renderProgress = StudioRenderProgress()
    var canChooseSource: Bool { busy == nil || (waveformTask != nil && !isRenderingAlbum) }
    func canBrowseSongs(in album: AlbumSource?) -> Bool {
        canChooseSource || (album != nil && album == browsingRenderAlbum && album == sessionAlbum)
    }

    private(set) var time: Double {
        get { playback.frame.time }
        set { playback.move(to: newValue) }
    }

    var channelPeaks: [Double] { playback.frame.channelPeaks }
    var monitorReading: LiveMonitorReading? { playback.frame.monitorReading }

    private var originalPlayer: AVAudioPlayer?
    private var reviewedPlayer: AVAudioPlayer?
    private var monitorTracks: [PlaybackSide: NativeLiveMonitor] = [:]
    private var liveParameters = LiveMonitorParameters()
    private var monitorSpectrumEnabled = true
    private var monitorInput: URL?
    private var originalAudio: URL?
    private var liveWaveform: AudioWaveform?
    private var cleanupPreview: (audio: URL, waveform: AudioWaveform, settings: StudioProcessing)?
    var loudnessWaveforms: (before: AudioWaveform, after: AudioWaveform)? {
        guard currentReviewMatchesSettings, let originalWaveform, let reviewedWaveform else { return nil }
        return (originalWaveform, reviewedWaveform)
    }

    private(set) var originalWaveform: AudioWaveform?
    private var reviewedWaveform: AudioWaveform?
    private var auditionPlayers: [PlaybackSide: AVAudioPlayer] = [:]
    private var auditionWaveforms: [PlaybackSide: AudioWaveform] = [:]
    private var auditionOffset = 0.0
    private var toneAudition: (id: UUID, processing: StudioProcessing)?
    private var job: URL?
    private var albumSourceFiles: [LibraryListing.Source] = []
    private var draftBaseline: MasteringSettings?
    private var draftTask: Task<Void, Never>?
    private var draftDelays: [AlbumSource: Task<Void, Never>] = [:]
    private var sessionID = UUID()
    private var waveformTask: Task<Void, Never>?
    private var waveformToken = UUID()
    private var pendingWaveformAlbum: AlbumSource?
    private var pendingWaveformSource: URL?
    private var auditionTask: Task<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var playbackToken = UUID()

    private var player: AVAudioPlayer? { player(for: side) }
    private var activeMonitor: NativeLiveMonitor? { monitorTracks[side] }
    var monitorAvailable: Bool { activeMonitor != nil }
    var sourceDuration: Double { originalPlayer?.duration ?? 0 }
    var sourcePlayhead: Double { time + offset(for: side) }

    var availablePlaybackSides: [PlaybackSide] {
        PlaybackSide.allCases.filter { player(for: $0) != nil || monitorTracks[$0] != nil }
    }

    private func offset(for side: PlaybackSide) -> Double {
        side == .original || side == .reviewed || side == .live ? 0 : auditionOffset
    }

    var visiblePassage: ClosedRange<Double>? {
        guard let passage else { return nil }
        let anchor = offset(for: side)
        let start = max(0, passage.lowerBound - anchor)
        let end = min(duration, passage.upperBound - anchor)
        return start < end ? start...end : nil
    }

    private func player(for side: PlaybackSide) -> AVAudioPlayer? {
        switch side {
        case .original: return originalPlayer
        case .reviewed: return reviewedPlayer
        case .live: return nil
        default: return auditionPlayers[side]
        }
    }

    var canMatchLoudness: Bool {
        guard let original = review?.originalLUFS, let reviewed = review?.reviewedLUFS else { return false }
        return original.isFinite && reviewed.isFinite
    }

    var currentReviewMatchesSettings: Bool {
        renderedSettings == settings
    }

    func reviewManifest(for album: AlbumSource) -> URL? {
        guard reviewedAlbumSource == album, currentReviewMatchesSettings else { return nil }
        return job?.appendingPathComponent("review.json")
    }

    func canExportFinalizedAlbum(_ album: AlbumSource) -> Bool {
        guard let manifest = reviewManifest(for: album) else { return false }
        return manifest == finalizedManifest
    }

    func chooseSource() {
        guard canChooseSource else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.wav]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Open one WAV for mastering and review."
        if panel.runModal() == .OK, let url = panel.url {
            _ = open(url)
        }
    }

    @discardableResult
    func open(
        _ url: URL, keepingPlayback: Bool = false, processing: StudioProcessing? = nil,
        preset: StudioCatalog.Preset? = nil, album: AlbumSource? = nil, autoplay: Bool = false
    ) -> Bool {
        guard canBrowseSongs(in: album) else { return false }
        guard url.isFileURL, ["wav", "wave"].contains(url.pathExtension.lowercased()) else {
            error = "Choose one local WAV file."
            return false
        }
        let previousSide = side
        let resume = autoplay || (keepingPlayback && isPlaying)
        let keepCleanup = keepingPlayback && side == .preview && auditionTitle == "Post Cleanup"
        cancelWaveformLoad()
        pause()
        if !isRenderingAlbum { start("Reading WAV…") }
        let token = waveformToken
        pendingWaveformAlbum = album
        pendingWaveformSource = url
        waveformTask = Task {
            defer { finishWaveformLoad(token) }
            do {
                let newWaveform = try await AudioWaveform.load(url)
                guard waveformToken == token, !Task.isCancelled,
                      album == nil || sessionAlbum == album else { return }
                let newPlayer = try AVAudioPlayer(contentsOf: url)
                newPlayer.isMeteringEnabled = true
                guard newPlayer.prepareToPlay() else {
                    throw StudioError("The WAV could not be prepared for playback.")
                }
                sourceAlbum = album
                source = url
                originalPlayer = newPlayer
                originalAudio = url
                monitorTracks = [:]
                monitorTracks[.original] = try? NativeLiveMonitor(url: url)
                monitorInput = nil
                cleanupPreview = nil
                monitorSource = nil
                originalWaveform = newWaveform
                reviewedPlayer = nil
                reviewedWaveform = nil
                review = nil
                albumReview = nil
                reviewedAlbumSource = nil
                renderedSettings = nil
                albumSourceFiles = []
                job = nil
                side = .original
                waveform = newWaveform
                playback.update(time: 0, channelPeaks: [])
                duration = newPlayer.duration
                clearPassage()
                clearTrackTools()
                finishWaveformLoad(token)
                if keepingPlayback || autoplay {
                    resumeTransport(
                        side: keepingPlayback ? previousSide : .original, cleanup: keepCleanup, playing: resume, processing: processing, preset: preset
                    )
                }
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
        return true
    }

    func render() {
        guard busy == nil, let source else { return }
        pause()
        start("Rendering reviewed WAV…")
        let folder: URL
        do {
            folder = try newReviewFolder()
        } catch {
            self.error = error.localizedDescription
            busy = nil
            return
        }
        var settings = settings
        if let override = settings.trackOverrides[source.lastPathComponent] {
            settings.processing = override
            if settings.shareTone { settings.processing.copyTone(from: self.settings.processing) }
        }
        settings.trackOverrides = [:]
        settings.tags = settings.tags.filter { $0.key == source.lastPathComponent }
        settings.trackText = settings.trackText.filter { $0.key == source.lastPathComponent }
        settings.cover = ""
        let appliedSettings = self.settings
        Task {
            let monitor = trackProgress(folder)
            defer { monitor.cancel(); renderProgress.clear(); busy = nil }
            do {
                let result = try await RenderBridge.render(source: source, job: folder, settings: settings)
                try await loadReview(result, playhead: time, expectedSource: source)
                albumReview = nil
                reviewedAlbumSource = nil
                albumSourceFiles = []
                renderedSettings = appliedSettings
                job = folder
                notice = "Review ready. Listen before exporting."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private struct FinalizationReceipt: Decodable, Sendable {
        let id: String
        let status: String
    }

    func updateAlbumTags(_ album: AlbumSource) {
        guard busy == nil, !sessionLoading, sessionAlbum == album else { return }
        start("Updating MP3 tags…")
        let settings = settings
        Task {
            defer { busy = nil }
            do {
                let payload = try JSONEncoder().encode(settings)
                let result = try await RenderBridge.run(
                    ["publish-album", album.url.path, album.stage.rawValue, "--in-library", "--metadata-only",
                     "--settings", String(decoding: payload, as: UTF8.self)],
                    as: FinalizationReceipt.self
                )
                guard result.status == "complete" else { throw StudioError("The MP3 tags were not updated.") }
                finalizationID = result.id
                notice = "MP3 tags updated in the library. Audio was not re-rendered."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func finalizeAlbum(_ album: AlbumSource, sourceFiles: [LibraryListing.Source], formats: [String]) {
        guard busy == nil, !sessionLoading, sessionAlbum == album, !sourceFiles.isEmpty else { return }
        start("Finalizing album…")
        let folder: URL
        do {
            folder = try newReviewFolder()
        } catch {
            self.error = error.localizedDescription
            busy = nil
            return
        }
        let settings = settings
        isRenderingAlbum = true
        browsingRenderAlbum = album
        Task {
            let monitor = trackProgress(folder)
            defer {
                monitor.cancel()
                cancelWaveformLoad()
                renderProgress.clear()
                browsingRenderAlbum = nil
                isRenderingAlbum = false
                busy = nil
            }
            do {
                let result = try await RenderBridge.renderAlbum(album, job: folder, settings: settings)
                browsingRenderAlbum = nil
                let openFile = (pendingWaveformSource ?? source)?.standardizedFileURL
                let preferredTrack = sourceFiles.first { $0.url.standardizedFileURL == openFile }?.name
                cancelWaveformLoad()
                try await activateReview(
                    result, in: album, files: sourceFiles, settings: settings, folder: folder, preferredTrack: preferredTrack
                )
                start("Writing finished files to the library…")
                try await publishFinalizedAlbum(album, manifest: folder.appendingPathComponent("review.json"), formats: formats)
            } catch {
                self.error = error.localizedDescription
            }
            await refreshHistory(for: album)
        }
    }

    private func publishFinalizedAlbum(_ album: AlbumSource, manifest: URL, formats: [String]) async throws {
        var arguments = ["publish-review", manifest.path, album.url.path, "--in-library", "--compact", "--replace"]
        arguments += formats.flatMap { ["--format", $0] }
        let result = try await RenderBridge.run(arguments, as: FinalizationReceipt.self)
        guard result.status == "complete" else {
            throw StudioError("The album files were not finalized.")
        }
        finalizedManifest = manifest
        finalizationID = result.id
        notice = "Finished files saved in the library. Listen here or export a separate copy."
    }

    private struct MusicDeliveryReceipt: Decodable, Sendable {
        let added: Int
        let updated: Int
        let unchanged: Int
        let audioChanged: Int

        enum CodingKeys: String, CodingKey {
            case added, updated, unchanged
            case audioChanged = "audio_changed"
        }
    }

    func sendAlbumToMusic(_ album: AlbumSource) {
        guard busy == nil, canExportFinalizedAlbum(album), let manifest = reviewManifest(for: album) else { return }
        start("Sending album to Music…")
        Task {
            defer { busy = nil }
            do {
                let result = try await RenderBridge.run(
                    ["send-to-music", manifest.path, sessionDatabase.path], as: MusicDeliveryReceipt.self
                )
                var message = "Music: \(result.added) added, \(result.updated) tag updates, \(result.unchanged) skipped."
                if result.audioChanged > 0 {
                    message += " \(result.audioChanged) linked tracks have newer audio in SonusTemper. Music kept the existing audio."
                }
                notice = message
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func activateReview(
        _ result: ReviewedAlbum, in album: AlbumSource, files: [LibraryListing.Source],
        settings: MasteringSettings?, folder: URL, preferredTrack: String? = nil
    ) async throws {
        guard let first = result.tracks.first, result.tracks.allSatisfy({ $0.name != nil }) else {
            throw StudioError("The engine did not return a reviewable album.")
        }
        let track = result.tracks.first { preferredTrack != nil && $0.name == preferredTrack } ?? first
        try await loadReview(track, playhead: 0, expectedAlbum: album)
        clearPassage()
        clearTrackTools()
        albumReview = result
        reviewedAlbumSource = album
        albumSourceFiles = files
        sourceAlbum = album
        source = files.first { $0.name == track.name }?.url
        renderedSettings = settings
        job = folder
    }

    func loadSession(_ selected: AlbumSource?, tracks: [LibraryListing.Source]) async {
        if let pendingWaveformAlbum, pendingWaveformAlbum != selected { cancelWaveformLoad() }
        if let sourceAlbum, sourceAlbum != selected { clearLibrarySource() }
        guard let album = selected else {
            sessionID = UUID()
            sessionAlbum = nil
            sessionLoading = false
            draftBaseline = nil
            history = []
            historyProblem = nil
            return
        }
        if sourceAlbum == nil, let source,
           tracks.contains(where: { $0.url.standardizedFileURL == source.standardizedFileURL }) {
            sourceAlbum = album
            renderedSettings = nil
            if sessionAlbum == album, let draftBaseline { settings = draftBaseline }
        }
        guard sessionAlbum != album else { return }
        let id = UUID()
        sessionID = id
        sessionAlbum = album
        sessionLoading = true
        history = []
        historyProblem = nil
        var applied = false
        defer {
            if sessionID == id {
                sessionLoading = false
                if !applied && Task.isCancelled { sessionAlbum = nil }
            }
        }
        do {
            let pending = pendingDraftURL(for: album)
            var recovery: (draft: MasteringSettings, bytes: Data)?
            var recoveryProblem: String?
            if FileManager.default.fileExists(atPath: pending.path) {
                do {
                    let bytes = try Data(contentsOf: pending)
                    recovery = (try JSONDecoder().decode(MasteringSettings.self, from: bytes), bytes)
                } catch {
                    recoveryProblem = "A pending album draft could not be read. \(error.localizedDescription)"
                }
            }
            let restored: MasteringSettings?
            if let recovery {
                restored = recovery.draft
            } else {
                restored = try await RenderBridge.session(database: sessionDatabase, album: album).draft
            }
            guard sessionID == id, !Task.isCancelled else { return }
            let loaded = restored ?? Self.newDraftSettings()
            draftBaseline = loaded
            if source == nil || sourceAlbum != nil { settings = loaded }
            if let recovery { queueDraft(recovery.draft, bytes: recovery.bytes, album: album, delay: false) }
            if let recoveryProblem { error = recoveryProblem }
            applied = true
        } catch {
            guard sessionID == id, !Task.isCancelled else { return }
            let defaults = Self.newDraftSettings()
            draftBaseline = defaults
            if source == nil || sourceAlbum != nil { settings = defaults }
            self.error = error.localizedDescription
            applied = true
        }
        await refreshHistory(for: album)
    }

    private func clearLibrarySource() {
        cancelWaveformLoad()
        pause()
        clearTrackTools()
        clearPassage()
        source = nil
        sourceAlbum = nil
        originalPlayer = nil
        reviewedPlayer = nil
        originalAudio = nil
        monitorTracks = [:]
        monitorInput = nil
        cleanupPreview = nil
        monitorSource = nil
        originalWaveform = nil
        reviewedWaveform = nil
        liveWaveform = nil
        waveform = nil
        review = nil
        albumReview = nil
        reviewedAlbumSource = nil
        renderedSettings = nil
        albumSourceFiles = []
        job = nil
        side = .original
        duration = 0
        playback.update(time: 0, channelPeaks: [])
    }

    func saveSession(_ album: AlbumSource, automatically: Bool = false) {
        guard !sessionLoading, sessionAlbum == album, !automatically || settings != draftBaseline else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let bytes = try encoder.encode(settings)
            guard bytes.count <= 512_000 else { throw StudioError("The album draft is too large.") }
            let pending = pendingDraftURL(for: album)
            try FileManager.default.createDirectory(at: pending.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try bytes.write(to: pending, options: .atomic)
            draftBaseline = settings
            queueDraft(settings, bytes: bytes, album: album, delay: automatically, notify: !automatically)
        } catch {
            self.error = "Album draft could not be saved. \(error.localizedDescription)"
        }
    }

    private func pendingDraftURL(for album: AlbumSource) -> URL {
        let identifier = SHA256.hash(data: Data((album.stage.rawValue + "\u{0}" + album.url.path).utf8))
            .map { String(format: "%02x", $0) }.joined()
        return nativeStudioSupport.appendingPathComponent("Pending drafts", isDirectory: true)
            .appendingPathComponent(identifier + ".json")
    }

    private func queueDraft(_ draft: MasteringSettings, bytes: Data, album: AlbumSource,
                            delay: Bool, notify: Bool = false) {
        draftDelays[album]?.cancel()
        let pending = pendingDraftURL(for: album)
        draftDelays[album] = Task { [weak self] in
            if delay { try? await Task.sleep(for: .milliseconds(350)) }
            guard let self, !Task.isCancelled else { return }
            draftDelays[album] = nil
            let previous = draftTask
            draftTask = Task { [weak self] in
                await previous?.value
                guard let self, (try? Data(contentsOf: pending)) == bytes else { return }
                do {
                    _ = try await RenderBridge.session(database: sessionDatabase, album: album, draft: draft)
                    if (try? Data(contentsOf: pending)) == bytes { try FileManager.default.removeItem(at: pending) }
                    if notify && sessionAlbum == album { notice = "Album draft saved on this Mac." }
                } catch {
                    if sessionAlbum == album {
                        self.error = "Album draft is saved locally. SQLite update failed. \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    func refreshHistory(for album: AlbumSource) async {
        do {
            let result = try await RenderBridge.jobs(root: reviewRoot, album: album)
            guard sessionAlbum == album, !Task.isCancelled else { return }
            history = result.jobs
            historyProblem = nil
        } catch {
            guard sessionAlbum == album, !Task.isCancelled else { return }
            historyProblem = error.localizedDescription
        }
    }

    func reopenReview(_ previousJob: StudioJob, in album: AlbumSource, tracks: [LibraryListing.Source]) {
        guard busy == nil, !sessionLoading, sessionAlbum == album else { return }
        pause()
        start("Opening previous review…")
        let folder = URL(fileURLWithPath: previousJob.directory, isDirectory: true)
        Task {
            defer { busy = nil }
            do {
                let snapshot = try await RenderBridge.jobStatus(directory: folder)
                guard snapshot.status == "ready", let result = snapshot.review else {
                    throw StudioError(snapshot.error ?? "This review is \(snapshot.status). Render again to export.")
                }
                try await activateReview(result, in: album, files: tracks, settings: snapshot.request, folder: folder)
                notice = "Previous review reopened."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func openLibraryTrack(_ track: LibraryListing.Source, in album: AlbumSource, autoplay: Bool = false) {
        if isRenderingAlbum {
            if waveformTask != nil || source?.standardizedFileURL != track.url.standardizedFileURL {
                open(track.url, keepingPlayback: true, album: album)
            }
            return
        }
        if source != nil, sourceAlbum == nil, sessionAlbum == album, let draftBaseline {
            settings = draftBaseline
        }
        if reviewedAlbumSource == album, albumReview?.tracks.contains(where: { $0.name == track.name }) == true {
            openReviewedTrack(track.name, autoplay: autoplay)
        } else if waveformTask != nil || sourceAlbum != album || source?.standardizedFileURL != track.url.standardizedFileURL {
            open(track.url, album: album, autoplay: autoplay)
        } else if autoplay {
            select(.original)
            seek(to: 0)
            if !isPlaying { beginPlayback() }
        }
    }

    func openReviewedTrack(
        _ name: String, at position: Double? = nil, autoplay: Bool = false, keepingPlayback: Bool = false,
        processing: StudioProcessing? = nil, preset: StudioCatalog.Preset? = nil
    ) {
        guard busy == nil || waveformTask != nil, let track = albumReview?.tracks.first(where: { $0.name == name }) else { return }
        cancelWaveformLoad()
        if review?.name == name {
            if !keepingPlayback { select(.reviewed) }
            if let position { seek(to: position) }
            if autoplay && !isPlaying { beginPlayback() }
            return
        }
        let previousSide = side
        let resume = autoplay || (keepingPlayback && isPlaying)
        let keepCleanup = keepingPlayback && side == .preview && auditionTitle == "Post Cleanup"
        pause()
        start("Loading reviewed track…")
        let token = waveformToken
        pendingWaveformAlbum = reviewedAlbumSource
        waveformTask = Task {
            defer { finishWaveformLoad(token) }
            do {
                try await loadReview(track, playhead: position ?? 0, expectedAlbum: reviewedAlbumSource)
                clearPassage()
                clearTrackTools()
                source = albumSourceFiles.first { $0.name == name }?.url
                finishWaveformLoad(token)
                resumeTransport(
                    side: keepingPlayback ? previousSide : .reviewed, cleanup: keepCleanup, playing: resume,
                    processing: processing, preset: preset
                )
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func neighboringReviewedTrack(by step: Int) -> String? {
        guard let reviewed = albumReview?.tracks else { return nil }
        let tracks = settings.orderedTracks(reviewed) { $0.name ?? "" }
        guard let name = review?.name, let current = tracks.firstIndex(where: { $0.name == name }),
              tracks.indices.contains(current + step) else { return nil }
        return tracks[current + step].name
    }

    private func resumeTransport(
        side: PlaybackSide, cleanup: Bool, playing: Bool, processing: StudioProcessing?, preset: StudioCatalog.Preset?
    ) {
        if cleanup, let processing {
            audition("cleanup", title: "Post Cleanup", processing: processing, autoplay: playing)
            return
        }
        if side == .live, let processing {
            chooseLiveMonitor(processing: processing, preset: preset)
        } else {
            select(side == .reviewed && review != nil ? .reviewed : .original)
        }
        if playing && !isPlaying { beginPlayback() }
    }

    private func loadReview(_ result: ReviewedAudio, playhead: Double,
                            expectedAlbum: AlbumSource? = nil, expectedSource: URL? = nil) async throws {
        func checkSelection() throws {
            try Task.checkCancellation()
            if let expectedAlbum, sessionAlbum != expectedAlbum {
                throw StudioError("The review is ready in the original album’s history.")
            }
            if let expectedSource, source != expectedSource {
                throw StudioError("The source changed while the review was prepared.")
            }
        }
        try checkSelection()
        let originalURL = URL(fileURLWithPath: result.originalWAV)
        let reviewedURL = URL(fileURLWithPath: result.reviewedWAV)
        let originalWave = try await AudioWaveform.load(originalURL)
        try checkSelection()
        let reviewedWave = try await AudioWaveform.load(reviewedURL)
        try checkSelection()
        let preparedOriginal = try AVAudioPlayer(contentsOf: originalURL)
        let preparedReview = try AVAudioPlayer(contentsOf: reviewedURL)
        preparedOriginal.isMeteringEnabled = true
        preparedReview.isMeteringEnabled = true
        guard preparedOriginal.prepareToPlay(), preparedReview.prepareToPlay() else {
            throw StudioError("The review files could not be prepared for playback.")
        }
        pause()
        originalPlayer = preparedOriginal
        reviewedPlayer = preparedReview
        originalAudio = originalURL
        monitorTracks[.original] = try? NativeLiveMonitor(url: originalURL)
        monitorTracks[.reviewed] = try? NativeLiveMonitor(url: reviewedURL)
        monitorTracks[.live] = nil
        monitorInput = nil
        cleanupPreview = nil
        monitorSource = nil
        originalWaveform = originalWave
        reviewedWaveform = reviewedWave
        review = result
        time = playhead
        select(.reviewed)
    }

    func select(_ selection: PlaybackSide) {
        guard player(for: selection) != nil || monitorTracks[selection] != nil else { return }
        let resume = isPlaying
        pause()
        let sourcePosition = time + offset(for: side)
        side = selection
        playback.resetPeakMarkers()
        playback.update(time: time, channelPeaks: [])
        switch side {
        case .original: waveform = originalWaveform
        case .reviewed: waveform = reviewedWaveform
        case .live: waveform = liveWaveform
        default: waveform = auditionWaveforms[side]
        }
        duration = activeMonitor?.duration ?? player?.duration ?? 0
        seek(to: sourcePosition - offset(for: selection))
        updateVolume()
        if resume && time < duration {
            beginPlayback()
        }
    }

    func seek(to seconds: Double) {
        guard activeMonitor != nil || player != nil else { return }
        time = min(max(seconds, 0), duration)
        if activeMonitor != nil {
            if isPlaying { beginPlayback() }
        } else {
            player?.currentTime = time
        }
    }

    func selectPassage(from start: Double, to end: Double) {
        let lower = max(0, min(start, end))
        let upper = min(originalPlayer?.duration ?? duration, max(start, end))
        if upper - lower >= 0.05 { passage = lower...upper }
    }

    func selectWaveformPassage(from start: Double, to end: Double) {
        let anchor = offset(for: side)
        selectPassage(from: start + anchor, to: end + anchor)
    }

    func locateSource(at time: Double) {
        select(.original)
        seek(to: time)
    }

    func chooseLiveMonitor(processing: StudioProcessing, preset: StudioCatalog.Preset?) {
        guard busy == nil, let originalAudio, let originalWaveform else { return }
        let cleanup = cleanupPreview.flatMap { preview -> (URL, AudioWaveform)? in
            var matches = preview.settings
            matches.copyTone(from: processing)
            return matches == processing ? (preview.audio, preview.waveform) : nil
        }
        let input = cleanup?.0 ?? originalAudio
        let wasPlaying = isPlaying
        do {
            if monitorInput != input || monitorTracks[.live] == nil {
                pause()
                monitorTracks[.live] = try NativeLiveMonitor(url: input)
                monitorInput = input
                liveWaveform = cleanup?.1 ?? originalWaveform
            }
            monitorSource = cleanup == nil ? "Original" : "Post Cleanup"
            updateLiveMonitor(processing: processing, preset: preset)
            select(.live)
            if wasPlaying && !isPlaying && time < duration { beginPlayback() }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func updateLiveMonitor(processing: StudioProcessing, preset: StudioCatalog.Preset?) {
        let requestedWidth = processing.width ?? preset?.chain?.stereo?.width ?? 1
        let effectiveWidth = processing.usesCuratedToneStrength
            ? 1 + (requestedWidth - 1) * processing.toneScale : requestedWidth
        liveParameters.bands = processing.effectiveEQ(presetBands: preset?.chain?.eq?.compactMap(\.studioBand) ?? [])
        liveParameters.width = processing.eqBypass || !processing.voicingEnabled
            ? 1 : min(1.5, max(0.5, effectiveWidth))
        if side == .live { updateVolume() }
    }

    func resetMonitorMeasurements(peakOnly: Bool) {
        if peakOnly { playback.resetPeakMarkers() }
        guard let monitor = activeMonitor else { return }
        let token = playbackToken
        let position = monitor.time
        Task {
            guard activeMonitor === monitor, playbackToken == token,
                  let reading = await monitor.resetMeasurements(peakOnly: peakOnly, at: position),
                  activeMonitor === monitor, playbackToken == token else { return }
            playback.update(time: time, channelPeaks: reading.peaks, monitorReading: reading)
        }
    }

    func clearPassage() {
        passage = nil
        loopsPassage = false
    }

    func analyze(findSimilarNoise: Bool = false) {
        guard busy == nil, let source else { return }
        let range = passage
        if findSimilarNoise && range == nil { return }
        start(findSimilarNoise ? "Finding similar noise…" : "Analyzing full song…")
        Task {
            defer { busy = nil }
            do {
                let result: StudioAnalysis
                if findSimilarNoise, let range {
                    result = try await RenderBridge.noiseMatches(source: source, range: range)
                } else {
                    result = try await RenderBridge.analyze(source: source)
                }
                if findSimilarNoise { noiseMatches = result.findings } else { findings = result.findings }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func audition(
        _ mode: String, title: String, processing: StudioProcessing, ids: [String] = [], autoplay: Bool = false, initialSide: PlaybackSide? = nil
    ) {
        guard busy == nil, let source else { return }
        pause()
        endAudition()
        start("Preparing \(title)…")
        let folder = newJobFolder()
        var auditionSettings = settings
        auditionSettings.processing = processing
        auditionSettings.trackOverrides = [:]
        let startTime = passage?.lowerBound ?? time
        let toneID = mode == "tone" || mode == "eq" ? UUID() : nil
        if let toneID { toneAudition = (toneID, processing) }
        auditionTask = Task {
            defer {
                auditionTask = nil
                busy = nil
            }
            do {
                let result = try await RenderBridge.audition(
                    source: source, scratch: folder, mode: mode,
                    settings: auditionSettings, ids: ids, start: startTime
                )
                let paths: [PlaybackSide: URL] = [
                    .before: result.before, .after: result.after, .removed: result.removed, .preview: result.audio,
                ].compactMapValues { $0.map { URL(fileURLWithPath: $0) } }
                try Task.checkCancellation()
                if let toneID, toneID != toneAudition?.id { return }
                var waveforms: [PlaybackSide: AudioWaveform] = [:]
                for (side, path) in paths {
                    waveforms[side] = try await AudioWaveform.load(path)
                }
                try Task.checkCancellation()
                let players = try paths.mapValues { url in
                    let player = try AVAudioPlayer(contentsOf: url)
                    player.isMeteringEnabled = true
                    guard player.prepareToPlay() else { throw StudioError("An audition could not be prepared for playback.") }
                    return player
                }
                let preferred = initialSide.map { [$0] } ?? []
                guard let side = (preferred + [.after, .preview, .before, .removed]).first(where: { players[$0] != nil }) else {
                    throw StudioError("The engine did not return audition audio.")
                }
                auditionPlayers = players
                auditionWaveforms = waveforms
                auditionTitle = result.matchedLUFS.map { title + String(format: " · Matched %.1f LUFS", $0) } ?? title
                auditionOffset = result.start ?? 0
                for (side, url) in paths { monitorTracks[side] = try? NativeLiveMonitor(url: url) }
                if mode == "cleanup", let url = paths[.preview], let clock = waveforms[.preview] {
                    cleanupPreview = (url, clock, processing)
                }
                time = result.start ?? startTime
                select(side)
                if autoplay && !isPlaying { beginPlayback() }
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func endAudition() {
        auditionTask?.cancel()
        let auditionSides: [PlaybackSide] = [.before, .after, .removed, .preview]
        if auditionSides.contains(side) { select(.original) }
        for side in auditionSides { monitorTracks.removeValue(forKey: side) }
        auditionPlayers = [:]
        auditionWaveforms = [:]
        auditionOffset = 0
        auditionTitle = nil
        toneAudition = nil
    }

    func validateToneAudition(_ processing: StudioProcessing) {
        if let toneAudition, toneAudition.processing != processing { endAudition() }
    }

    func measureAlbum(_ album: AlbumSource, tracks: [LibraryListing.Source]) {
        guard busy == nil, !tracks.isEmpty else { return }
        measurements = [:]
        measurementProblems = [:]
        measurementsAlbum = album
        start("Measuring full songs…")
        Task {
            defer { busy = nil }
            for (index, track) in tracks.enumerated() {
                do {
                    busy = "Measuring \(index + 1) of \(tracks.count)…"
                    measurements[track.name] = try await RenderBridge.loudness(album: album, track: track.name)
                } catch {
                    measurementProblems[track.name] = error.localizedDescription
                }
            }
            notice = measurementProblems.isEmpty ? "Full-song measurements ready."
                : "\(measurements.count) of \(tracks.count) songs measured."
        }
    }

    private func clearTrackTools() {
        endAudition()
        findings = nil
        noiseMatches = nil
    }

    func togglePlayback() {
        if isPlaying {
            pause()
        } else {
            if let passage = visiblePassage, loopsPassage, !passage.contains(time) || time == passage.upperBound {
                seek(to: passage.lowerBound)
            } else if time >= duration {
                seek(to: 0)
            }
            beginPlayback()
        }
    }

    func refreshPlaybackDisplay(publishTelemetry: Bool) -> Bool {
        if !isPlaying { return publishTelemetry && playback.releasePeakMarkers() }
        updatePlayhead(publishTelemetry: publishTelemetry)
        return true
    }

    private func updatePlayhead(publishTelemetry: Bool) {
        guard isPlaying, playbackTask == nil else { return }
        let trace = OSSignpostID(log: studioPlaybackTrace)
        os_signpost(.begin, log: studioPlaybackTrace, name: "Playback display sample", signpostID: trace)
        defer { os_signpost(.end, log: studioPlaybackTrace, name: "Playback display sample", signpostID: trace) }
        let clock = ProcessInfo.processInfo.systemUptime
        if let monitor = activeMonitor {
            let position = monitor.time
            let reading = monitor.reading(at: position)
            if publishTelemetry {
                playback.update(time: position, channelPeaks: reading.peaks, monitorReading: reading, sampledAt: clock)
            }
            if let failure = reading.failure {
                monitor.stop()
                isPlaying = false
                error = failure
                return
            }
            if loopsPassage, let passage = visiblePassage, position >= passage.upperBound {
                seek(to: passage.lowerBound)
            } else if position >= duration {
                monitor.stop()
                finishPlayback()
            }
            return
        }
        guard let player else { return }
        if player.isPlaying {
            let position = player.currentTime
            if loopsPassage, let passage = visiblePassage, position >= passage.upperBound {
                seek(to: passage.lowerBound)
                return
            }
            player.updateMeters()
            let peaks = (0..<min(player.numberOfChannels, 2)).map {
                Double(player.peakPower(forChannel: $0))
            }
            if publishTelemetry { playback.update(time: position, channelPeaks: peaks, sampledAt: clock) }
        } else if loopsPassage, let passage = visiblePassage {
            seek(to: passage.lowerBound)
            beginPlayback()
        } else {
            finishPlayback()
        }
    }

    private func finishPlayback() {
        isPlaying = false
        time = duration
        if side == .reviewed, currentReviewMatchesSettings, let next = neighboringReviewedTrack(by: 1) {
            openReviewedTrack(next, autoplay: true)
        }
    }

    func chooseExport() {
        guard busy == nil, currentReviewMatchesSettings, albumReview == nil,
              let source, let review, let job else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = source.deletingPathExtension().lastPathComponent + " — Master.wav"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            error = "Choose a new filename. The existing file was left intact."
            return
        }
        start("Exporting reviewed WAV…")
        Task {
            defer { busy = nil }
            do {
                let result = try await RenderBridge.export(job: job, destination: destination)
                guard result.sha256 == review.sha256 else {
                    throw StudioError("The export checksum does not match the reviewed WAV.")
                }
                notice = "Exported \(destination.lastPathComponent)."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func chooseAlbumExport(for selection: AlbumSource?) {
        guard busy == nil, currentReviewMatchesSettings,
              let album = reviewedAlbumSource, album == selection, let job else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.message = "Choose a name and location for the new album export folder."
        panel.prompt = "Export Album"
        panel.nameFieldStringValue = album.url.lastPathComponent + " — Mastered"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            error = "Choose a new folder name. The existing folder was left intact."
            return
        }
        start("Exporting reviewed album…")
        Task {
            defer { busy = nil }
            do {
                let result = try await RenderBridge.exportAlbum(job: job, destination: destination)
                notice = "Exported \(result.files.count) files to \(destination.lastPathComponent)."
                await refreshHistory(for: album)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func newJobFolder() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SonusTemper-\(UUID().uuidString)", isDirectory: true)
    }

    var sessionDatabase: URL { nativeStudioSupport.appendingPathComponent("Studio.sqlite3") }

    private var reviewRoot: URL { nativeStudioSupport.appendingPathComponent("Reviews", isDirectory: true) }

    private struct PruneReviewReceipt: Decodable, Sendable {
        struct Skipped: Decodable, Sendable { let reason: String }
        let pruned: Int
        let skipped: [Skipped]
    }

    func pruneExpiredReviews(for album: AlbumSource) {
        guard busy == nil else { return }
        start("Cleaning expired review renders…")
        Task {
            defer { busy = nil }
            do {
                let result = try await RenderBridge.run(["prune-reviews", reviewRoot.path], as: PruneReviewReceipt.self)
                await refreshHistory(for: album)
                notice = "Removed renders for \(result.pruned) expired reviews."
                if let skipped = result.skipped.first {
                    error = "\(result.skipped.count) review folders were kept. \(skipped.reason)"
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func newReviewFolder() throws -> URL {
        let parent = reviewRoot
        try FileManager.default.createDirectory(
            at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        return parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func trackProgress(_ folder: URL) -> Task<Void, Never> {
        Task {
            var interval: UInt64 = 1_000_000_000
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled else { return }
                guard FileManager.default.fileExists(atPath: folder.path),
                      let snapshot = try? await RenderBridge.jobStatus(directory: folder),
                      !Task.isCancelled else {
                    interval = min(interval + 500_000_000, 3_000_000_000)
                    continue
                }
                if snapshot.status == "ready" || snapshot.status == "failed" { return }
                let changed = renderProgress.update(stage: snapshot.stage, progress: snapshot.progress)
                interval = changed ? 1_000_000_000 : min(interval + 500_000_000, 3_000_000_000)
            }
        }
    }

    private func cancelWaveformLoad() {
        waveformTask?.cancel()
        finishWaveformLoad(waveformToken)
        waveformToken = UUID()
    }

    private func finishWaveformLoad(_ token: UUID) {
        guard waveformToken == token, waveformTask != nil else { return }
        waveformTask = nil
        pendingWaveformAlbum = nil
        pendingWaveformSource = nil
        if !isRenderingAlbum { busy = nil }
    }

    func dismissError() { error = nil }

    func dismissNotice(_ message: String) {
        if notice == message { notice = nil }
    }

    private func start(_ message: String) {
        busy = message
        error = nil
        notice = nil
    }

    private func pause() {
        guard isPlaying else { return }
        if let monitor = activeMonitor {
            if playbackTask == nil { time = monitor.time }
            playbackTask?.cancel()
            playbackTask = nil
            playbackToken = UUID()
            monitor.stop()
        } else if let player {
            time = player.currentTime
            player.pause()
        }
        isPlaying = false
    }

    private func beginPlayback() {
        if let monitor = activeMonitor {
            let position = time
            if position >= duration {
                pause()
                time = position
                return
            }
            updateVolume()
            playbackTask?.cancel()
            let token = UUID()
            playbackToken = token
            if !isPlaying { isPlaying = true }
            playbackTask = Task {
                defer {
                    if playbackToken == token { playbackTask = nil }
                }
                do {
                    try await monitor.play(from: position)
                } catch is CancellationError {
                    return
                } catch {
                    guard playbackToken == token else { return }
                    isPlaying = false
                    self.error = error.localizedDescription
                }
            }
            return
        }
        guard let player else { return }
        updateVolume()
        isPlaying = player.play()
        if !isPlaying {
            error = "Playback could not start. Check the Mac’s audio output."
        }
    }

    func setMonitorSpectrumEnabled(_ enabled: Bool) {
        monitorSpectrumEnabled = enabled
        activeMonitor?.setSpectrumEnabled(enabled)
    }

    private func updateVolume() {
        var volume = listeningVolume
        if side == .original || side == .reviewed, matchLoudness, canMatchLoudness,
           let original = review?.originalLUFS, let reviewed = review?.reviewedLUFS {
            var reference = min(original, reviewed)
            if let originalPeak = review?.originalTruePeak, let reviewedPeak = review?.truePeak {
                reference = min(reference, original - originalPeak - 2, reviewed - reviewedPeak - 2)
            }
            let current = side == .original ? original : reviewed
            volume *= pow(10, (reference - current) / 20)
        }
        if let monitor = activeMonitor {
            monitor.setSpectrumEnabled(monitorSpectrumEnabled)
            var parameters = side == .live ? liveParameters : LiveMonitorParameters()
            parameters.mono = monitorMono
            parameters.protection = side == .live && protectMonitorPeaks
            parameters.volume = volume
            monitor.update(parameters)
        } else {
            player?.volume = Float(volume)
        }
    }
}
