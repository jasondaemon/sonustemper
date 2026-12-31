import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

private struct SavedTone: Codable, Sendable {
    let preset: String
    let bands: [StudioProcessing.Band]?
    let manualBands: [StudioProcessing.Band]
    let strength: Int
    let width: Double?
    let guardrails: Bool
    let eqBypass: Bool
    let voicingEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case preset, bands, strength, width, guardrails
        case manualBands = "manual_bands"
        case eqBypass = "eq_bypass"
        case voicingEnabled = "voicing_enabled"
    }

    init(_ processing: StudioProcessing) {
        preset = processing.preset
        bands = processing.bands
        manualBands = processing.manualBands
        strength = processing.strength
        width = processing.width
        guardrails = processing.guardrails
        eqBypass = processing.eqBypass
        voicingEnabled = processing.voicingEnabled
    }

    func apply(to processing: inout StudioProcessing) {
        processing.preset = preset
        processing.bands = bands
        processing.manualBands = manualBands
        processing.strength = strength
        processing.width = width
        processing.guardrails = guardrails
        processing.eqBypass = eqBypass
        processing.voicingEnabled = voicingEnabled
    }
}

private struct TonePresetList: Decodable, Sendable {
    struct Preset: Decodable, Identifiable, Sendable {
        let name: String
        let tone: SavedTone
        var id: String { name }
    }

    let presets: [Preset]
}

private struct TonePresetExport: Decodable, Sendable {
    let exportedPath: String
    enum CodingKeys: String, CodingKey { case exportedPath = "exported_path" }
}

@MainActor
struct TonePresetControls: View {
    @Binding var processing: StudioProcessing
    let database: URL

    @State private var presets: [TonePresetList.Preset] = []
    @State private var selected = ""
    @State private var name = ""
    @State private var loading = false
    @State private var error: String?
    @State private var confirmRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Saved tone", selection: $selected) {
                    Text("Choose a preset").tag("")
                    ForEach(presets) { preset in Text(preset.name).tag(preset.name) }
                }
                Button("Apply") {
                    if let tone = chosen?.tone {
                        var updated = processing
                        tone.apply(to: &updated)
                        processing = updated
                    }
                }
                .disabled(chosen == nil)
                Button("Export…") { export() }.disabled(chosen == nil)
                Button("Delete…", role: .destructive) { confirmRemoval = true }.disabled(chosen == nil)
            }
            HStack {
                TextField("New tone preset name", text: $name)
                Button("Save Current Tone") { save() }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Import…") { importPresets() }
            }
            if loading { ProgressView().controlSize(.small) }
            if let error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
        }
        .disabled(loading)
        .task { run(["tone-presets", database.path]) }
        .confirmationDialog("Delete the saved tone preset?", isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button("Delete \(selected)", role: .destructive) {
                run(["delete-tone-preset", database.path, selected])
            }
        } message: {
            Text("Albums that already use this tone keep their current settings.")
        }
    }

    private var chosen: TonePresetList.Preset? { presets.first { $0.name == selected } }

    private func save() {
        do {
            let data = try JSONEncoder().encode(SavedTone(processing))
            run(["save-tone-preset", database.path, name, "--settings", String(decoding: data, as: UTF8.self)],
                prefer: name.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func importPresets() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let file = panel.url else { return }
        run(["import-tone-presets", database.path, file.path])
    }

    private func export() {
        guard let chosen else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = chosen.name.replacingOccurrences(of: "/", with: "-") + ".json"
        guard panel.runModal() == .OK, let output = panel.url else { return }
        loading = true
        error = nil
        Task {
            defer { loading = false }
            do {
                _ = try await RenderBridge.run(["export-tone-preset", database.path, chosen.name, output.path],
                                               as: TonePresetExport.self)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func run(_ arguments: [String], prefer: String? = nil) {
        loading = true
        error = nil
        Task {
            defer { loading = false }
            do {
                presets = try await RenderBridge.run(arguments, as: TonePresetList.self).presets
                if let prefer, presets.contains(where: { $0.name == prefer }) {
                    selected = prefer
                    name = ""
                } else if chosen == nil {
                    selected = ""
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
