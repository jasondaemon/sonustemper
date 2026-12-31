import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

private enum MasterFormat: String, CaseIterable, Hashable {
    case wav, mp3, m4a, aac, ogg, flac

    var title: String { rawValue.uppercased() }
}

private struct BatchCodec: Encodable {
    var sampleRate: Int?
    var bitDepth: Int?
    var bitrate: Int?
    var vbr: String?
    var quality: Double?
    var compression: Int?

    enum CodingKeys: String, CodingKey {
        case bitrate, vbr, quality, compression
        case sampleRate = "sample_rate"
        case bitDepth = "bit_depth"
    }
}

private struct BatchRequest: Encodable {
    let sources: [String]
    let formats: [String: BatchCodec]
    let preset: String
    let strength: Int
    let lufs: Double
    let peak: Double
    let width: Double?
    let guardrails: Bool
}

private struct BatchMasterReceipt: Decodable, Identifiable, Sendable {
    struct Metrics: Decodable, Sendable {
        let lufs: Double?
        let truePeak: Double?
        let lra: Double?
        enum CodingKeys: String, CodingKey {
            case lufs, lra
            case truePeak = "true_peak"
        }
    }

    struct Track: Decodable, Identifiable, Sendable {
        struct Rendition: Decodable, Identifiable, Sendable {
            let format: String
            let path: String
            let sha256: String
            let metrics: Metrics
            var id: String { path }
        }

        let source: String
        let sourceHash: String
        let original: Metrics
        let mastered: Metrics
        let renditions: [Rendition]
        var id: String { source }
        enum CodingKeys: String, CodingKey {
            case source, original, mastered, renditions
            case sourceHash = "source_sha256"
        }
    }

    let id: String
    let destination: String
    let status: String
    let createdAt: Double
    let tracks: [Track]
    enum CodingKeys: String, CodingKey {
        case id, destination, status, tracks
        case createdAt = "created_at"
    }
}

private struct BatchMasterHistory: Decodable, Sendable {
    let jobs: [BatchMasterReceipt]
}

private struct BatchUserVoicings: Decodable, Sendable {
    struct Item: Decodable, Identifiable, Sendable {
        let name: String
        let origin: String
        let title: String
        var id: String { "\(origin)/\(name)" }
    }

    let items: [Item]
}

@MainActor
struct LegacyBatchMasterView: View {
    let database: URL
    let compare: (URL, URL) -> Void
    @State private var inputs: [URL] = []
    @State private var chosenFormats: Set<MasterFormat> = [.wav, .mp3]
    @State private var catalog: StudioCatalog?
    @State private var userVoicings: [BatchUserVoicings.Item] = []
    @State private var preset = "none"
    @State private var profile = ""
    @State private var strength = 100
    @State private var lufs = -14.0
    @State private var peak = -1.0
    @State private var applyWidth = false
    @State private var width = 1.0
    @State private var guardrails = true
    @State private var sampleRate = 48_000
    @State private var bitDepth = 24
    @State private var mp3Rate = 320
    @State private var mp3Mode = ""
    @State private var aacRate = 256
    @State private var oggQuality = 5.0
    @State private var flacCompression = 5
    @State private var history: [BatchMasterReceipt] = []
    @State private var receipt: BatchMasterReceipt?
    @State private var running = false
    @State private var status: String?
    @State private var error: String?

    private var curated: Bool { preset.hasPrefix("album-v1/") }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Batch Mastering").font(.title2.bold())
                GroupBox("Input queue") { inputsPanel }
                GroupBox("Tone and delivery") { tonePanel }
                GroupBox("Output formats") { formatsPanel }
                controls
                if let receipt {
                    results(receipt)
                }
                if !history.isEmpty {
                    GroupBox("Previous batches") { historyPanel }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await reload() }
    }

    private var inputsPanel: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Button("Add Audio Files…") { chooseInputs() }
                Button("Clear") { inputs = [] }.disabled(inputs.isEmpty)
                Spacer()
                Text("\(inputs.count) of 100 files").foregroundStyle(.secondary)
            }
            if inputs.isEmpty {
                Text("Choose WAV, AIFF, CAF, MP3, AAC, OGG or FLAC files.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(inputs, id: \.self) { input in
                    HStack {
                        Text(input.lastPathComponent).lineLimit(1).help(input.path)
                        Spacer()
                        Button("Remove", role: .destructive) {
                            inputs.removeAll { $0 == input }
                        }
                        .accessibilityLabel("Remove \(input.lastPathComponent)")
                    }
                }
            }
        }
        .padding(5)
        .disabled(running)
    }

    private var tonePanel: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Picker("Voicing or preset", selection: $preset) {
                    Text("None").tag("none")
                    if let catalog {
                        ForEach(catalog.presets) { voice in
                            Text(voice.title + (voice.id.hasPrefix("album-v1/") ? " · Curated" : " · Built-in")).tag(voice.id)
                        }
                    }
                    ForEach(userVoicings) { voice in Text(voice.title + " · User").tag(voice.id) }
                }
                Stepper(value: $strength, in: 0...(curated ? 200 : 100), step: curated ? 2 : 1) {
                    Text("Strength: \(curated ? strength / 2 : strength)%")
                }
                .disabled(preset == "none")
            }
            .onChange(of: curated) { if !$0 { strength = min(strength, 100) } }
            HStack {
                if let catalog {
                    Picker("Loudness profile", selection: $profile) {
                        Text("Manual").tag("")
                        ForEach(catalog.profiles.filter {
                            (-30 ... -6).contains($0.lufs ?? 0) && (-3...0).contains($0.peak ?? 1)
                        }) { item in
                            Text(item.title).tag(item.id)
                        }
                    }
                    .onChange(of: profile) { value in
                        if let selected = catalog.profiles.first(where: { $0.id == value }),
                           let target = selected.lufs, let ceiling = selected.peak {
                            lufs = target
                            peak = ceiling
                        }
                    }
                }
                Stepper(value: $lufs, in: -30 ... -6, step: 0.5) {
                    Text("\(lufs, specifier: "%.1f") LUFS")
                }
                Stepper(value: $peak, in: -3...0, step: 0.1) {
                    Text("\(peak, specifier: "%.1f") dBTP")
                }
            }
            .onChange(of: lufs) { _ in clearChangedProfile() }
            .onChange(of: peak) { _ in clearChangedProfile() }
            HStack {
                Toggle("Override stereo width", isOn: $applyWidth)
                if applyWidth {
                    Stepper(value: $width, in: 0.5...1.5, step: 0.05) {
                        Text("\(width, specifier: "%.2f")×")
                    }
                }
                Toggle("Stereo guardrails", isOn: $guardrails)
            }
            Text("Loudness is measured and applied independently to each file.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(5)
        .disabled(running)
    }

    private var formatsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                ForEach(MasterFormat.allCases, id: \.self) { format in
                    Toggle(format.title, isOn: Binding(
                        get: { chosenFormats.contains(format) },
                        set: { if $0 { chosenFormats.insert(format) } else { chosenFormats.remove(format) } }
                    ))
                    .toggleStyle(.button)
                }
            }
            if chosenFormats.contains(.wav) {
                HStack {
                    Picker("WAV sample rate", selection: $sampleRate) {
                        ForEach([44_100, 48_000, 88_200, 96_000, 176_400, 192_000], id: \.self) {
                            Text("\(String($0)) Hz").tag($0)
                        }
                    }
                    Picker("WAV bit depth", selection: $bitDepth) {
                        ForEach([16, 24, 32], id: \.self) { Text("\($0)-bit").tag($0) }
                    }
                }
            }
            if chosenFormats.contains(.mp3) {
                HStack {
                    Picker("MP3 rate control", selection: $mp3Mode) {
                        Text("CBR").tag("")
                        Text("V0").tag("v0")
                        Text("V2").tag("v2")
                    }
                    Stepper("MP3 \(mp3Rate) kbps", value: $mp3Rate, in: 64...320, step: 32)
                        .disabled(!mp3Mode.isEmpty)
                }
            }
            if !chosenFormats.isDisjoint(with: [.aac, .m4a]) {
                Stepper("AAC / M4A \(aacRate) kbps", value: $aacRate, in: 64...320, step: 32)
            }
            if chosenFormats.contains(.ogg) {
                Stepper(value: $oggQuality, in: -1...10, step: 0.5) {
                    Text("OGG quality: \(oggQuality, specifier: "%.1f")")
                }
            }
            if chosenFormats.contains(.flac) {
                Stepper("FLAC compression: \(flacCompression)", value: $flacCompression, in: 0...8)
            }
        }
        .padding(5)
        .disabled(running)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Button("Master to New Folder…") { startBatch() }
                    .buttonStyle(.borderedProminent)
                    .disabled(inputs.isEmpty || chosenFormats.isEmpty || running)
                Button("Refresh Presets and History") { Task { await reload() } }
                    .disabled(running)
                if running { ProgressView().controlSize(.small) }
            }
            if let status { Text(status).font(.callout).foregroundStyle(.secondary) }
            if let error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
        }
    }

    private var historyPanel: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(history) { row in
                HStack {
                    VStack(alignment: .leading) {
                        Text(URL(fileURLWithPath: row.destination).lastPathComponent)
                        Text("\(Date(timeIntervalSince1970: row.createdAt).formatted()) · \(row.status.capitalized)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("View Results") { receipt = row }.disabled(row.status != "complete" || running)
                }
            }
        }
        .padding(5)
    }

    private func results(_ receipt: BatchMasterReceipt) -> some View {
        GroupBox("Batch results") {
            VStack(alignment: .leading, spacing: 10) {
                Button("Reveal Export Folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: receipt.destination)])
                }
                ForEach(receipt.tracks) { track in
                    let source = URL(fileURLWithPath: track.source)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(source.lastPathComponent).font(.headline)
                        HStack {
                            Text("Source \(description(track.original))")
                            Text("Master \(description(track.mastered))")
                        }
                        .font(.caption.monospacedDigit())
                        ForEach(track.renditions) { rendition in
                            let output = URL(fileURLWithPath: rendition.path)
                            HStack {
                                Text(rendition.format.uppercased()).font(.caption.bold())
                                Text(description(rendition.metrics)).font(.caption.monospacedDigit())
                                Spacer()
                                Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
                                    .help(rendition.path)
                                Button("Compare") { compare(source, output) }
                            }
                        }
                    }
                    Divider()
                }
            }
            .padding(5)
        }
    }

    private func description(_ metrics: BatchMasterReceipt.Metrics) -> String {
        func measured(_ value: Double?, unit: String) -> String {
            guard let value else { return "— \(unit)" }
            return String(format: "%.1f %@", value, unit)
        }
        return [measured(metrics.lufs, unit: "LUFS"), measured(metrics.truePeak, unit: "dBTP"),
                measured(metrics.lra, unit: "LU range")].joined(separator: " · ")
    }

    private func reload() async {
        error = nil
        do {
            catalog = try await RenderBridge.catalog()
            let options = try await RenderBridge.run(
                ["legacy-presets", database.path, "--settings", #"{"action":"list","kind":"voicing"}"#],
                as: BatchUserVoicings.self
            )
            userVoicings = options.items.filter { $0.origin == "user" }
            history = try await RenderBridge.run(["master-history", database.path], as: BatchMasterHistory.self).jobs
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func chooseInputs() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        for source in panel.urls.map(\.standardizedFileURL) where !inputs.contains(source) {
            if inputs.count >= 100 { error = "A batch can contain up to 100 audio files."; break }
            inputs.append(source)
        }
    }

    private func clearChangedProfile() {
        if let selection = catalog?.profiles.first(where: { $0.id == profile }),
           selection.lufs != lufs || selection.peak != peak {
            profile = ""
        }
    }

    private func startBatch() {
        guard !running, !inputs.isEmpty, !chosenFormats.isEmpty else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "SonusTemper Masters"
        panel.message = "Choose a new folder for the completed batch."
        panel.prompt = "Master Batch"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let configs = Dictionary(uniqueKeysWithValues: chosenFormats.map { ($0.rawValue, codec($0)) })
        let request = BatchRequest(
            sources: inputs.map(\.path), formats: configs, preset: preset, strength: strength,
            lufs: lufs, peak: peak, width: applyWidth ? width : nil, guardrails: guardrails
        )
        running = true
        error = nil
        status = "Mastering \(inputs.count) audio files…"
        Task {
            defer { running = false }
            do {
                let data = try JSONEncoder().encode(request)
                let result = try await RenderBridge.run(
                    ["master-batch", folder.path, database.path, "--settings", String(decoding: data, as: UTF8.self)],
                    as: BatchMasterReceipt.self
                )
                receipt = result
                history.insert(result, at: 0)
                status = "Mastered \(result.tracks.count) files in \(folder.lastPathComponent)."
            } catch {
                status = nil
                self.error = error.localizedDescription
            }
        }
    }

    private func codec(_ format: MasterFormat) -> BatchCodec {
        switch format {
        case .wav: return BatchCodec(sampleRate: sampleRate, bitDepth: bitDepth)
        case .mp3: return BatchCodec(bitrate: mp3Rate, vbr: mp3Mode)
        case .m4a, .aac: return BatchCodec(bitrate: aacRate)
        case .ogg: return BatchCodec(quality: oggQuality)
        case .flac: return BatchCodec(compression: flacCompression)
        }
    }
}
