import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

private struct LegacyPresetResponse: Decodable, Sendable {
    struct Item: Decodable, Identifiable, Sendable {
        let name: String
        let origin: String
        let title: String
        var id: String { name }
    }
    let items: [Item]?
    let document: String?
    let message: String?
    let name: String?
}

@MainActor
struct LegacyPresetManager: View {
    let database: URL

    private enum Kind: String, CaseIterable, Hashable {
        case profile, voicing, noise
        var title: String {
            switch self {
            case .profile: "Profiles"
            case .voicing: "Voicings"
            case .noise: "Noise presets"
            }
        }
    }

    @State private var kind = Kind.profile
    @State private var items: [LegacyPresetResponse.Item] = []
    @State private var selected: String?
    @State private var search = ""
    @State private var document = ""
    @State private var newName = ""
    @State private var busy = false
    @State private var confirmDelete = false
    @State private var notice: String?
    @State private var error: String?

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Kind", selection: $kind) {
                    ForEach(Kind.allCases, id: \.self) { kind in Text(kind.title).tag(kind) }
                }
                .pickerStyle(.segmented)
                TextField("Search presets", text: $search)
                List(selection: $selected) {
                    ForEach(filtered) { item in
                        VStack(alignment: .leading) {
                            Text(item.title)
                            Text(item.origin.capitalized).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(item.name)
                    }
                }
                Button("Import JSON…") { importFile() }
                Button("Generate from Reference…") { generate() }.disabled(kind == .noise)
            }
            .frame(minWidth: 240, idealWidth: 280)
            VStack(alignment: .leading, spacing: 8) {
                if let item = current {
                    Text(item.title).font(.headline)
                    TextEditor(text: $document).font(.system(.body, design: .monospaced))
                        .disabled(item.origin == "builtin")
                        .accessibilityLabel("Preset JSON")
                    HStack {
                        Button("Save") { change("save", extra: ["document": document]) }
                            .disabled(item.origin == "builtin")
                        Button("Move to User") { change("move") }.disabled(item.origin != "staging")
                        Button("Export…") { exportFile(item) }
                        Button("Delete…", role: .destructive) { confirmDelete = true }
                            .disabled(item.origin == "builtin")
                    }
                    HStack {
                        TextField("Name for duplicate", text: $newName)
                        Button("Duplicate into Staging") { change("duplicate", extra: ["new_name": newName]) }
                            .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } else {
                    Text("Choose a preset to inspect its settings.").foregroundStyle(.secondary)
                    Spacer()
                }
                if busy { ProgressView().controlSize(.small) }
                if let notice { Text(notice).foregroundStyle(.secondary) }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
            .frame(minWidth: 360)
        }
        .padding(8)
        .disabled(busy)
        .task { refresh() }
        .onChange(of: kind) { _ in selected = nil; document = ""; refresh() }
        .onChange(of: selected) { _ in readSelection() }
        .confirmationDialog("Delete the selected preset?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { change("delete") }
        }
    }

    private var filtered: [LegacyPresetResponse.Item] {
        guard !search.isEmpty else { return items }
        return items.filter {
            $0.title.localizedCaseInsensitiveContains(search) || $0.name.localizedCaseInsensitiveContains(search)
        }
    }

    private var current: LegacyPresetResponse.Item? { items.first { $0.name == selected } }

    private func call(_ action: String, extra: [String: String] = [:]) async throws -> LegacyPresetResponse {
        let request = ["action": action, "kind": kind.rawValue].merging(extra) { _, new in new }
        let body = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        return try await RenderBridge.run(["legacy-presets", database.path, "--settings", body],
                                          as: LegacyPresetResponse.self)
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await operation() } catch { self.error = error.localizedDescription }
        }
    }

    private func refresh() {
        perform { items = try await call("list").items ?? [] }
    }

    private func readSelection() {
        guard let selected else { document = ""; return }
        perform {
            let result = try await call("read", extra: ["name": selected])
            if self.selected == selected {
                document = result.document ?? ""
                newName = selected + "-copy"
            }
        }
    }

    private func change(_ action: String, extra: [String: String] = [:]) {
        guard let selected else { return }
        mutate(action, extra: ["name": selected].merging(extra) { _, new in new })
    }

    private func mutate(_ action: String, extra: [String: String]) {
        perform {
            let result = try await call(action, extra: extra)
            notice = result.message
            items = try await call("list").items ?? []
            selected = action == "delete" ? nil : result.name ?? selected
        }
    }

    private func importFile() {
        if let url = choose([.json]) {
            mutate("import", extra: ["name": url.deletingPathExtension().lastPathComponent, "path": url.path])
        }
    }

    private func generate() {
        if let url = choose([.audio]) {
            let name = url.deletingPathExtension().lastPathComponent + "-reference"
            mutate("generate", extra: ["name": name, "path": url.path])
        }
    }

    private func exportFile(_ item: LegacyPresetResponse.Item) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = item.name + ".json"
        guard panel.runModal() == .OK, let output = panel.url else { return }
        perform { notice = try await call("export", extra: ["name": item.name, "path": output.path]).message }
    }

    private func choose(_ types: [UTType]) -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = types
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }
}
