import Foundation

struct StudioError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

struct ReviewedAudio: Decodable, Sendable {
    let name: String?
    let originalWAV: String
    let reviewedWAV: String
    let originalLUFS: Double?
    let originalTruePeak: Double?
    let reviewedLUFS: Double?
    let truePeak: Double?
    let sha256: String
    let mp3TruePeak: Double?
    let mp3PeakWarning: Bool?
    let gain: Double?
    let reviewedLRA: Double?

    enum CodingKeys: String, CodingKey {
        case name
        case originalWAV = "original_wav"
        case reviewedWAV = "reviewed_wav"
        case originalLUFS = "original_lufs"
        case originalTruePeak = "original_true_peak"
        case reviewedLUFS = "reviewed_lufs"
        case truePeak = "true_peak"
        case sha256
        case mp3TruePeak = "mp3_true_peak"
        case mp3PeakWarning = "mp3_peak_warning"
        case gain = "gain_db"
        case reviewedLRA = "reviewed_lra"
    }
}

struct ExportedAudio: Decodable, Sendable {
    let sha256: String
}

struct ReviewedAlbum: Decodable, Sendable {
    struct Loudness: Decodable, Sendable {
        struct Limit: Decodable, Identifiable, Sendable {
            let track: String
            let time: Double?
            let shortfall: Double
            var id: String { track }

            enum CodingKeys: String, CodingKey {
                case track, time
                case shortfall = "gain_shortfall_db"
            }
        }

        let targetLUFS: Double
        let achievedLUFS: Double?
        let ceiling: Double
        let balance: String
        let limits: [Limit]?

        enum CodingKeys: String, CodingKey {
            case targetLUFS = "target_lufs"
            case achievedLUFS = "achieved_lufs"
            case ceiling, balance, limits
        }
    }

    let tracks: [ReviewedAudio]
    let loudness: Loudness
}

struct ExportedAlbum: Decodable, Sendable {
    let files: [String]
}

struct StudioFinding: Decodable, Identifiable, Sendable {
    let kind: String
    let start: Double
    let end: Double
    let evidence: Double?
    let low: Double?
    let high: Double?
    let amount: Double?
    let frequency: Double?
    let method: StudioProcessing.Noise.Method?

    var id: String { "\(kind)/\(start)/\(end)/\(low ?? 0)" }

    enum CodingKeys: String, CodingKey {
        case kind, start, end, amount, frequency, method
        case evidence = "evidence_db"
        case low = "f_low"
        case high = "f_high"
    }
}

struct StudioAnalysis: Decodable, Sendable {
    let findings: [StudioFinding]
}

struct StudioAudition: Decodable, Sendable {
    let before: String?
    let after: String?
    let removed: String?
    let audio: String?
    let start: Double?
    let matchedLUFS: Double?

    enum CodingKeys: String, CodingKey {
        case before, after, removed, audio, start
        case matchedLUFS = "matched_lufs"
    }
}

struct StudioAssets: Decodable, Sendable {
    struct Cover: Decodable, Identifiable, Sendable {
        let name: String
        let path: String
        var id: String { name }
    }

    struct LayoutMove: Decodable, Identifiable, Sendable {
        let source: String?
        let target: String
        var id: String { target }
    }

    let covers: [Cover]
    let pending: Int?
    let finalWAVs: [String: String]?
    let processed: [String: Bool]?
    let delivery: [String: [String]]?
    let stages: [String: [String]]?
    let folders: [String: String]?
    let layout: [LayoutMove]?
    let textStatus: [String: [String: Bool]]?

    enum CodingKeys: String, CodingKey {
        case covers, pending, processed, delivery, stages
        case finalWAVs = "final_wavs"
        case folders = "stage_folders"
        case layout = "layout_moves"
        case textStatus = "text_status"
    }
}

struct StudioSpectrogram: Decodable, Sendable {
    let image: String
}

struct StudioCatalog: Decodable, Sendable {
    struct Preset: Decodable, Identifiable, Sendable {
        struct Chain: Decodable, Sendable {
            struct Stereo: Decodable, Sendable { let width: Double? }
            struct Band: Decodable, Sendable {
                let type: String?
                let freq_hz: Double?
                let gain_db: Double?
                let q: Double?
                let enabled: Bool?

                var studioBand: StudioProcessing.Band? {
                    guard let freq_hz else { return nil }
                    return .init(type: type ?? "peaking", frequency: freq_hz,
                                 gain: gain_db ?? 0, q: q ?? 0.7, enabled: enabled ?? true)
                }
            }
            let eq: [Band]?
            let stereo: Stereo?
        }
        let id: String
        let title: String
        let description: String?
        let chain: Chain?
    }

    struct Profile: Decodable, Identifiable, Sendable {
        let id: String
        let title: String
        let lufs: Double?
        let peak: Double?
    }

    struct NoisePreset: Decodable, Identifiable, Sendable {
        struct Values: Decodable, Sendable {
            let f_low: Double?
            let f_high: Double?
            let band_depth_db: Double?
            let afftdn_strength: Double?
            let hp_hz: Double?
            let lp_hz: Double?
        }
        let id: String
        let title: String
        let noise: Values
    }

    let presets: [Preset]
    let profiles: [Profile]
    let noisePresets: [NoisePreset]?

    enum CodingKeys: String, CodingKey {
        case presets, profiles
        case noisePresets = "noise_presets"
    }
}

struct StudioLoudnessReading: Decodable, Sendable {
    struct Metrics: Decodable, Sendable {
        let lufs: Double?
        let lra: Double?
    }

    let source: Metrics?
    let final: Metrics?
    let finalStatus: String?

    enum CodingKeys: String, CodingKey {
        case source, final
        case finalStatus = "final_status"
    }
}

struct StudioLoadedText: Decodable, Sendable {
    let style: String?
    let negative: String?
    let prompt: String?
    let lyrics: String?
    let draft: String?
}

struct StudioLyricsDraft: Decodable, Sendable {
    let draft: String
}

struct StudioSession: Decodable, Sendable {
    let draft: MasteringSettings?
}

struct StudioJob: Decodable, Identifiable, Sendable {
    struct ExportReceipt: Decodable, Sendable {
        let destination: String
    }

    let directory: String
    let status: String
    let stage: String?
    let error: String?
    let createdAt: Double?
    let exports: [ExportReceipt]?

    var id: String { directory }

    enum CodingKeys: String, CodingKey {
        case directory = "job_dir"
        case status, stage, error, exports
        case createdAt = "created_at"
    }
}

struct StudioJobList: Decodable, Sendable {
    let jobs: [StudioJob]
}

struct StudioJobStatus: Decodable, Sendable {
    struct Progress: Decodable, Sendable {
        let completed: Int
        let total: Int
    }

    let status: String
    let stage: String?
    let error: String?
    let review: ReviewedAlbum?
    let request: MasteringSettings?
    let progress: Progress?

    enum CodingKeys: String, CodingKey {
        case status, stage, error, review, request, progress
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        status = try fields.decode(String.self, forKey: .status)
        stage = try fields.decodeIfPresent(String.self, forKey: .stage)
        error = try fields.decodeIfPresent(String.self, forKey: .error)
        review = try? fields.decodeIfPresent(ReviewedAlbum.self, forKey: .review)
        request = try? fields.decodeIfPresent(MasteringSettings.self, forKey: .request)
        progress = try? fields.decodeIfPresent(Progress.self, forKey: .progress)
    }
}

struct LibraryListing: Decodable, Sendable {
    struct Source: Decodable, Identifiable, Sendable {
        let name: String
        let path: String

        var id: String { path }
        var url: URL { URL(fileURLWithPath: path) }
    }

    struct Sources: Decodable, Sendable {
        let raw: [Source]
        let mastered: [Source]
    }

    let artists: [String]?
    let albums: [String]?
    let albumCounts: [String: Int]?
    let masteredAlbumCounts: [String: Int]?
    let songCounts: [String: Int]?
    let masteredAlbums: [String]?
    let looseWAVs: [String]?
    let sources: Sources?
    let albumDirectory: String?

    enum CodingKeys: String, CodingKey {
        case artists, albums, sources
        case albumCounts = "album_counts"
        case masteredAlbumCounts = "mastered_album_counts"
        case songCounts = "song_counts"
        case masteredAlbums = "mastered_albums"
        case looseWAVs = "loose_wavs"
        case albumDirectory = "album_directory"
    }
}

private actor SpectrogramRenderLane {
    private var rendering = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func render(_ arguments: [String]) async throws -> StudioSpectrogram {
        while rendering {
            try Task.checkCancellation()
            await withCheckedContinuation { waiting.append($0) }
        }
        try Task.checkCancellation()
        rendering = true
        defer {
            rendering = false
            let queued = waiting
            waiting.removeAll(keepingCapacity: true)
            for request in queued { request.resume() }
        }
        return try await RenderBridge.run(arguments, as: StudioSpectrogram.self)
    }
}

enum RenderBridge {
    private static let spectrogramLane = SpectrogramRenderLane()
    static func catalog() async throws -> StudioCatalog {
        try await run(["catalog"], as: StudioCatalog.self)
    }

    static func analyze(source: URL) async throws -> StudioAnalysis {
        try await run(["analyze", source.path], as: StudioAnalysis.self)
    }

    static func noiseMatches(source: URL, range: ClosedRange<Double>) async throws -> StudioAnalysis {
        try await run(
            ["noise-matches", source.path, String(range.lowerBound), String(range.upperBound)],
            as: StudioAnalysis.self
        )
    }

    static func audition(
        source: URL, scratch: URL, mode: String, settings: MasteringSettings,
        ids: [String] = [], start: Double
    ) async throws -> StudioAudition {
        let payload = try JSONEncoder().encode(settings)
        var arguments = ["audition", source.path, scratch.path, mode,
                         "--settings", String(decoding: payload, as: UTF8.self), "--start", String(start)]
        for id in ids { arguments.append("--id=\(id)") }
        return try await run(arguments, as: StudioAudition.self)
    }

    static func spectrogram(
        source: URL, output: URL, logarithmic: Bool, range: ClosedRange<Double>? = nil,
        frequencies: ClosedRange<Int> = 0...24_000, width: Int = 1200, dynamicRange: Int = 120
    ) async throws -> StudioSpectrogram {
        var arguments = ["spectrogram", source.path, output.path, "--mode", logarithmic ? "log" : "lin",
                         "--width", String(width), "--dynamic-range", String(dynamicRange)]
        if let range {
            arguments += ["--start", String(range.lowerBound), "--end", String(range.upperBound),
                          "--low", String(frequencies.lowerBound), "--high", String(frequencies.upperBound)]
        }
        return try await spectrogramLane.render(arguments)
    }

    static func assets(album: AlbumSource) async throws -> StudioAssets {
        try await run(["album-assets", album.url.path, album.stage.rawValue], as: StudioAssets.self)
    }

    static func loudness(album: AlbumSource, track: String) async throws -> StudioLoudnessReading {
        try await run(
            ["track-loudness", album.url.path, album.stage.rawValue, "--", track],
            as: StudioLoudnessReading.self
        )
    }

    static func trackText(album: AlbumSource, track: String) async throws -> StudioLoadedText {
        try await run(
            ["track-text", album.url.path, album.stage.rawValue, "--", track],
            as: StudioLoadedText.self
        )
    }

    static func lyricsDraft(text: String) async throws -> StudioLyricsDraft {
        try await run(["lyrics-draft", "--text", text], as: StudioLyricsDraft.self)
    }

    static func session(database: URL, album: AlbumSource, draft: MasteringSettings? = nil) async throws -> StudioSession {
        var arguments = ["session", database.path, album.url.path, album.stage.rawValue]
        if let draft {
            arguments += ["--draft", String(decoding: try JSONEncoder().encode(draft), as: UTF8.self)]
        }
        return try await run(arguments, as: StudioSession.self)
    }

    static func jobs(root: URL, album: AlbumSource) async throws -> StudioJobList {
        try await run(
            ["jobs", root.path, "--album", album.url.path, "--stage", album.stage.rawValue],
            as: StudioJobList.self
        )
    }

    static func jobStatus(directory: URL) async throws -> StudioJobStatus {
        try await run(["job-status", directory.path], as: StudioJobStatus.self)
    }

    static func render(source: URL, job: URL, settings: MasteringSettings) async throws -> ReviewedAudio {
        let payload = try JSONEncoder().encode(settings)
        return try await run(
            ["render", source.path, job.path, "--settings", String(decoding: payload, as: UTF8.self)],
            as: ReviewedAudio.self
        )
    }

    static func renderAlbum(_ album: AlbumSource, job: URL, settings: MasteringSettings) async throws -> ReviewedAlbum {
        let payload = try JSONEncoder().encode(settings)
        return try await run(
            ["render-album", album.url.path, album.stage.rawValue, job.path,
             "--settings", String(decoding: payload, as: UTF8.self)],
            as: ReviewedAlbum.self
        )
    }

    static func export(job: URL, destination: URL) async throws -> ExportedAudio {
        try await run(
            ["export", job.appendingPathComponent("review.json").path, destination.path],
            as: ExportedAudio.self
        )
    }

    static func exportAlbum(job: URL, destination: URL) async throws -> ExportedAlbum {
        try await run(
            ["export-album", job.appendingPathComponent("review.json").path, destination.path],
            as: ExportedAlbum.self
        )
    }

    static func listLibrary(root: URL, artist: String?, album: String?) async throws -> LibraryListing {
        var arguments = ["library", root.path]
        if let artist { arguments.append("--artist=\(artist)") }
        if let album { arguments.append("--album=\(album)") }
        return try await run(arguments, as: LibraryListing.self)
    }

    static func run<Result: Decodable & Sendable>(
        _ arguments: [String], as type: Result.Type
    ) async throws -> Result {
        try await Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            let executable = Bundle.main.bundleURL
                .appendingPathComponent("Contents/Resources/sonustemper-engine/sonustemper-engine")
            guard manager.isExecutableFile(atPath: executable.path) else {
                throw StudioError("The SonusTemper render helper is missing. Open the built SonusTemper.app.")
            }

            let scratch = manager.temporaryDirectory
                .appendingPathComponent("SonusTemper-command-\(UUID().uuidString)", isDirectory: true)
            try manager.createDirectory(
                at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
            defer { try? manager.removeItem(at: scratch) }
            let errorURL = scratch.appendingPathComponent("stderr")
            try Data().write(to: errorURL)
            let errorHandle = try FileHandle(forWritingTo: errorURL)
            defer { try? errorHandle.close() }

            var command = arguments
            var inputHandle: FileHandle?
            if let flag = command.indices.dropLast().first(where: {
                ["--settings", "--draft", "--text", "--mapping"].contains(command[$0])
            }) {
                let inputURL = scratch.appendingPathComponent("stdin")
                try Data(command[flag + 1].utf8).write(to: inputURL)
                command[flag + 1] = "-"
                command.insert("--stdin-payload", at: 0)
                inputHandle = try FileHandle(forReadingFrom: inputURL)
            }
            defer { try? inputHandle?.close() }

            let process = Process()
            let output = Pipe()
            process.executableURL = executable
            process.arguments = command
            process.standardOutput = output
            process.standardError = errorHandle
            process.standardInput = inputHandle ?? FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            guard process.terminationStatus == 0 else {
                let reader = try FileHandle(forReadingFrom: errorURL)
                defer { try? reader.close() }
                let size = try reader.seekToEnd()
                try reader.seek(toOffset: size > 2_048 ? size - 2_048 : 0)
                let detail = String(decoding: try reader.readToEnd() ?? Data(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw StudioError(detail.isEmpty ? "The audio engine exited with code \(process.terminationStatus)." : detail)
            }
            return try JSONDecoder().decode(type, from: data)
        }.value
    }
}
