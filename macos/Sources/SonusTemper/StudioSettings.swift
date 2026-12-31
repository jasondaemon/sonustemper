import Foundation

struct StudioProcessing: Codable, Equatable, Sendable {
    struct Band: Codable, Equatable, Identifiable, Sendable {
        var id: String { "\(frequency)-\(type)" }
        var type = "peaking"
        var frequency = 1_000.0
        var gain = 0.0
        var q = 0.7
        var enabled = true

        enum CodingKeys: String, CodingKey {
            case type, q, enabled
            case frequency = "freq_hz"
            case gain = "gain_db"
        }
    }

    struct Repair: Codable, Equatable, Identifiable, Sendable {
        enum Kind: String, CaseIterable, Codable, Sendable {
            case rumble, presence, highs
        }

        var id = UUID().uuidString
        var kind = Kind.rumble
        var enabled = true
        var frequency = 45.0
        var amount = 2.0
        var start = 0.0
        var end: Double?
    }

    struct Noise: Codable, Equatable, Identifiable, Sendable {
        enum Method: String, CaseIterable, Codable, Sendable {
            case legacy, spectral, profile
        }

        enum Scope: String, CaseIterable, Codable, Sendable {
            case global, selection
        }

        var id = UUID().uuidString
        var enabled = true
        var low = 120.0
        var high = 600.0
        var depth = 18.0
        var strength = 0.0
        var highPass = 0.0
        var lowPass = 0.0
        var scope = Scope.selection
        var start = 0.0
        var end = 1.0
        var method = Method.spectral
        var label: String?

        enum CodingKeys: String, CodingKey {
            case id, enabled, method, label
            case low = "f_low"
            case high = "f_high"
            case depth = "band_depth_db"
            case strength = "afftdn_strength"
            case highPass = "hp_hz"
            case lowPass = "lp_hz"
            case scope = "apply_scope"
            case start = "t0_sec"
            case end = "t1_sec"
        }
    }

    struct VoiceEffect: Codable, Equatable, Sendable {
        var enabled = false
        var frequency: Double?
        var amount: Double?

        enum CodingKeys: String, CodingKey {
            case enabled
            case frequency = "freq_hz"
            case amount = "amount_db"
        }
    }

    struct VoiceControls: Codable, Equatable, Sendable {
        var bypass = false
        var deesser = VoiceEffect(enabled: false, frequency: 6_000, amount: -3)
        var vocalSmooth = VoiceEffect(enabled: false, frequency: 4_500, amount: -2)
        var deharsh = VoiceEffect(enabled: false, frequency: 4_500, amount: -2)

        enum CodingKeys: String, CodingKey {
            case bypass, deesser, deharsh
            case vocalSmooth = "vocal_smooth"
        }
    }

    struct Correction: Codable, Equatable, Sendable {
        var enabled = false
        var value = 0.0
        var options: [String: Double] = [:]
    }

    var cleanup = false
    var preset = "none"
    var strength = 100
    var width: Double?
    var guardrails = true
    var bands: [Band]?
    var manualBands: [Band] = []
    var eqBypass = false
    var voicingEnabled = true
    var cleanupEnabled = true
    var cleanupVersion: Int? = 2
    var noiseEnabled = true
    var repairs: [Repair] = []
    var noiseSelections: [Noise] = []
    var voiceControls = VoiceControls()
    var corrections: [String: Correction] = [:]

    var usesCuratedToneStrength: Bool { preset != "none" && !preset.hasPrefix("builtin/") }

    var toneScale: Double { Double(min(strength, usesCuratedToneStrength ? 200 : 100)) / 100 }

    func effectiveEQ(presetBands: [Band]) -> [Band] {
        guard !eqBypass else { return [] }
        guard voicingEnabled, !usesCuratedToneStrength || toneScale > 0 else { return manualBands }
        return (bands ?? presetBands).map { band in
            var scaled = band
            scaled.gain *= toneScale
            return scaled
        } + manualBands
    }

    enum CodingKeys: String, CodingKey {
        case cleanup, preset, strength, width, guardrails, bands, repairs, corrections
        case manualBands = "manual_bands"
        case eqBypass = "eq_bypass"
        case voicingEnabled = "voicing_enabled"
        case cleanupEnabled = "cleanup_enabled"
        case cleanupVersion = "cleanup_version"
        case noiseEnabled = "noise_enabled"
        case noiseSelections = "noise_selections"
        case voiceControls = "voice_controls"
    }

    mutating func inheritUntouched(from previous: Self, updated: Self) {
        if cleanup == previous.cleanup { cleanup = updated.cleanup }
        if preset == previous.preset { preset = updated.preset }
        if strength == previous.strength { strength = updated.strength }
        if width == previous.width { width = updated.width }
        if guardrails == previous.guardrails { guardrails = updated.guardrails }
        if bands == previous.bands { bands = updated.bands }
        if manualBands == previous.manualBands { manualBands = updated.manualBands }
        if eqBypass == previous.eqBypass { eqBypass = updated.eqBypass }
        if voicingEnabled == previous.voicingEnabled { voicingEnabled = updated.voicingEnabled }
        if cleanupEnabled == previous.cleanupEnabled { cleanupEnabled = updated.cleanupEnabled }
        if cleanupVersion == previous.cleanupVersion { cleanupVersion = updated.cleanupVersion }
        if noiseEnabled == previous.noiseEnabled { noiseEnabled = updated.noiseEnabled }
        if repairs == previous.repairs { repairs = updated.repairs }
        if noiseSelections == previous.noiseSelections { noiseSelections = updated.noiseSelections }
        if voiceControls == previous.voiceControls { voiceControls = updated.voiceControls }
        if corrections == previous.corrections { corrections = updated.corrections }
    }

    mutating func copyTone(from album: Self) {
        preset = album.preset
        strength = album.strength
        width = album.width
        guardrails = album.guardrails
        bands = album.bands
        manualBands = album.manualBands
        eqBypass = album.eqBypass
        voicingEnabled = album.voicingEnabled
    }
}

struct StudioTrackTags: Codable, Equatable, Sendable {
    var title = ""
    var number = ""

    static func defaults(for filename: String, position: Int) -> Self {
        let stem = (filename as NSString).deletingPathExtension
        guard let prefix = stem.range(of: #"^(?:[0-9]+\.\s*|[0-9]{2,3}\s+)"#, options: .regularExpression),
              prefix.upperBound < stem.endIndex else {
            return Self(title: stem, number: String(position))
        }
        return Self(title: String(stem[prefix.upperBound...]),
                    number: String(stem[prefix].prefix(while: \.isNumber)))
    }
}

extension MasteringSettings {
    func orderedTracks<Track>(_ tracks: [Track], name: (Track) -> String) -> [Track] {
        tracks.enumerated().map { index, track in
            let filename = name(track)
            let automatic = StudioTrackTags.defaults(for: filename, position: index + 1)
            let number = tags[filename].flatMap { Int($0.number) } ?? Int(automatic.number) ?? index + 1
            return (track, number, index)
        }
        .sorted { ($0.1, $0.2) < ($1.1, $1.2) }
        .map { $0.0 }
    }
}

struct StudioTrackText: Codable, Equatable, Sendable {
    var style: String?
    var negative: String?
    var prompt: String?
    var lyrics: String?
}

struct MasteringSettings: Codable, Equatable, Sendable {
    enum Balance: String, CaseIterable, Codable, Sendable {
        case album, track
    }

    var processing = StudioProcessing()
    var lufs = -16.0
    var peak = -1.5
    var balance = Balance.album
    var shareTone = false
    var trackOverrides: [String: StudioProcessing] = [:]
    var artist = ""
    var albumArtist = ""
    var album = ""
    var cover = ""
    var tags: [String: StudioTrackTags] = [:]
    var trackText: [String: StudioTrackText] = [:]

    enum CodingKeys: String, CodingKey {
        case lufs, peak, balance, artist, album, cover, tags
        case trackOverrides = "track_overrides"
        case albumArtist = "album_artist"
        case trackText = "track_text"
        case shareTone = "share_tone"
    }

    init() {}

    mutating func setAlbumProcessing(_ value: StudioProcessing) {
        let previous = processing
        for track in Array(trackOverrides.keys) {
            trackOverrides[track]?.inheritUntouched(from: previous, updated: value)
        }
        processing = value
    }

    mutating func setSharedTone(_ value: StudioProcessing) {
        processing.copyTone(from: value)
        for track in Array(trackOverrides.keys) {
            trackOverrides[track]?.copyTone(from: value)
        }
    }

    init(from decoder: Decoder) throws {
        processing = try StudioProcessing(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        lufs = try values.decode(Double.self, forKey: .lufs)
        peak = try values.decode(Double.self, forKey: .peak)
        balance = try values.decode(Balance.self, forKey: .balance)
        shareTone = try values.decodeIfPresent(Bool.self, forKey: .shareTone) ?? false
        trackOverrides = try values.decode([String: StudioProcessing].self, forKey: .trackOverrides)
        artist = try values.decode(String.self, forKey: .artist)
        albumArtist = try values.decode(String.self, forKey: .albumArtist)
        album = try values.decode(String.self, forKey: .album)
        cover = try values.decode(String.self, forKey: .cover)
        tags = try values.decode([String: StudioTrackTags].self, forKey: .tags)
        trackText = try values.decode([String: StudioTrackText].self, forKey: .trackText)
    }

    func encode(to encoder: Encoder) throws {
        try processing.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(lufs, forKey: .lufs)
        try values.encode(peak, forKey: .peak)
        try values.encode(balance, forKey: .balance)
        try values.encode(shareTone, forKey: .shareTone)
        try values.encode(trackOverrides, forKey: .trackOverrides)
        try values.encode(artist, forKey: .artist)
        try values.encode(albumArtist, forKey: .albumArtist)
        try values.encode(album, forKey: .album)
        try values.encode(cover, forKey: .cover)
        try values.encode(tags, forKey: .tags)
        try values.encode(trackText, forKey: .trackText)
    }
}
