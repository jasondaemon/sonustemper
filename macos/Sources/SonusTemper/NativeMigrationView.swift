import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

private struct MigrationReport: Decodable, Sendable {
    struct Counts: Decodable, Sendable {
        let ready: Int
        let existing: Int
        let blocked: Int
    }

    struct Row: Decodable, Identifiable, Sendable {
        let kind: String
        let recordID: String
        let status: String
        let reason: String?
        let album: String?
        let stage: String?
        var id: String { "\(kind):\(recordID)" }

        enum CodingKeys: String, CodingKey {
            case kind, status, reason, album, stage
            case recordID = "id"
        }
    }

    let approval: String?
    let imported: Int?
    let counts: [String: Counts]
    let rows: [Row]
}

private struct MigrationHistory: Decodable, Sendable {
    struct Selection: Decodable, Sendable {
        let origin: String
        let kind: String
        let id: String
        let media: String?
        var recordKey: String { "\(origin):\(kind):\(id)" }
    }

    struct Record: Decodable, Identifiable, Sendable {
        struct Payload: Decodable, Sendable {
            struct Media: Decodable, Hashable, Sendable {
                let relative: String
                let path: String
                let available: Bool?
                let originalPath: String?
                let replacementPath: String?
                let reconciled: Bool?
                let hasHistoricChecksum: Bool?
                let historicChecksumVerified: Bool?
                var url: URL { URL(fileURLWithPath: path) }
                var originalURL: URL { URL(fileURLWithPath: originalPath ?? path) }

                enum CodingKeys: String, CodingKey {
                    case relative, path, available, reconciled
                    case originalPath = "original_path"
                    case replacementPath = "replacement_path"
                    case hasHistoricChecksum = "has_historic_checksum"
                    case historicChecksumVerified = "historic_checksum_verified"
                }
            }

            struct Rendition: Decodable, Sendable { let media: Media }
            let media: Media?
            let renditions: [Rendition]?
            let outputs: [Media]?

            var files: [Media] {
                var seen = Set<String>()
                return ([media].compactMap { $0 } + (renditions ?? []).map(\.media) + (outputs ?? []))
                    .filter { seen.insert($0.relative).inserted }
            }
        }

        let origin: String
        let kind: String
        let recordID: String
        let album: String?
        let stage: String?
        let payload: Payload?
        let title: String?
        let originalTitle: String?
        let hidden: Bool?
        let hiddenByParent: Bool?
        let parentID: String?
        let preferredVersion: String?
        let preferred: Bool?
        var id: String { "\(origin):\(kind):\(recordID)" }
        var displayName: String { title ?? album ?? recordID }
        var isLibraryRecord: Bool { kind == "song" || kind == "version" }

        enum CodingKeys: String, CodingKey {
            case origin, kind, album, stage, payload, title, hidden, preferred
            case recordID = "id"
            case originalTitle = "original_title"
            case hiddenByParent = "hidden_by_parent"
            case parentID = "parent_id"
            case preferredVersion = "preferred_version"
        }
    }

    let records: [Record]
    let selection: Selection?
}

private struct ArchiveChange: Decodable, Sendable {
    let ok: Bool
}

private struct ArchiveExport: Decodable, Sendable {
    let exportedPath: String
    let warning: String?

    enum CodingKeys: String, CodingKey {
        case exportedPath = "exported_path"
        case warning
    }
}

private struct ArchiveResolved: Decodable, Sendable {
    let path: String
}

private struct ArchiveReconciliation: Decodable, Sendable {
    let replacementPath: String
    let sha256: String
    let approval: String
    let requiresConfirmation: Bool

    enum CodingKeys: String, CodingKey {
        case replacementPath = "replacement_path"
        case sha256, approval
        case requiresConfirmation = "requires_confirmation"
    }
}

@MainActor
struct NativeMigrationView: View {
    let database: URL
    let openStudio: (URL) -> Void
    let compare: (URL, Bool) -> Void

    private struct LocationMapping: Identifiable, Equatable {
        var id = UUID()
        var label = ""
        var root: URL?
    }

    private struct Request: Equatable, Encodable {
        let origin: String
        let locations: [String: String]
        let mediaRoot: String?

        enum CodingKeys: String, CodingKey {
            case origin, locations
            case mediaRoot = "media_root"
        }
    }

    private struct PendingReconciliation: Identifiable {
        let record: MigrationHistory.Record
        let media: MigrationHistory.Record.Payload.Media
        let plan: ArchiveReconciliation
        var id: String { plan.approval }
    }

    private enum ArchiveOpen {
        case studio, compare(Bool), finder
    }

    @State private var source: URL?
    @State private var mediaRoot: URL?
    @State private var origin = ""
    @State private var mappings = [LocationMapping()]
    @State private var preview: MigrationReport?
    @State private var records: [MigrationHistory.Record] = []
    @State private var savedSelection: MigrationHistory.Selection?
    @State private var showHidden = false
    @State private var renameRecord: MigrationHistory.Record?
    @State private var displayName = ""
    @State private var pendingReconciliation: PendingReconciliation?
    @State private var busy = false
    @State private var confirm = false
    @State private var status: String?
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Import Web Studio History").font(.title2.bold())
                Text("Choose an offline copy of the web SQLite database. Map its storage labels to their corresponding folders. Preview shows entries that can be copied to this Mac’s Studio database.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button(source?.lastPathComponent ?? "Choose Web Database…") { selectSource() }
                    TextField("Origin name", text: $origin)
                }
                GroupBox("Album locations") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach($mappings) { $entry in
                            HStack {
                                TextField("Web storage label", text: $entry.label)
                                Button(entry.root?.lastPathComponent ?? "Choose Corresponding Folder…") {
                                    if let root = selectFolder() { entry.root = root }
                                }
                                Button("Remove") {
                                    let id = entry.id
                                    mappings.removeAll { $0.id == id }
                                }
                            }
                        }
                        Button("Add Location") { mappings.append(LocationMapping()) }
                    }
                    .padding(3)
                }
                Button(mediaRoot?.lastPathComponent ?? "Choose Copied Web Media Folder (Optional)…") {
                    if let root = selectFolder() { mediaRoot = root }
                }
                HStack {
                    Button("Preview Import") { loadPlan(commit: false) }.disabled(source == nil || request == nil)
                    Button("Import Ready Records…") { confirm = true }
                        .disabled(preview?.approval == nil || readyCount == 0)
                    Button("Refresh Imported History") { loadHistory() }
                }
                if busy { ProgressView() }
                if let status { Text(status).foregroundStyle(.secondary) }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                if let preview { report(preview) }
                if !records.isEmpty {
                    Divider()
                    HStack {
                        Text("Imported History").font(.headline)
                        Spacer()
                        Toggle("Show Hidden", isOn: $showHidden)
                    }
                    ForEach(visibleRecords) { item in archiveRow(item) }
                }
            }
            .padding(12)
            .disabled(busy)
        }
        .onAppear { if records.isEmpty && !busy { loadHistory() } }
        .onChange(of: request) { _ in preview = nil }
        .sheet(item: $renameRecord) { record in
            VStack(alignment: .leading, spacing: 14) {
                Text("Rename in Archive").font(.headline)
                TextField("Display name", text: $displayName)
                HStack {
                    Button("Reset to Imported Name") {
                        renameRecord = nil
                        archiveChange(["archive-rename", database.path, record.origin, record.kind,
                                       record.recordID, "--title="])
                    }.disabled(record.originalTitle == record.title)
                    Spacer()
                    Button("Cancel") { renameRecord = nil }
                    Button("Save") {
                        renameRecord = nil
                        archiveChange(["archive-rename", database.path, record.origin, record.kind,
                                       record.recordID, "--title=\(displayName)"])
                    }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
            .frame(minWidth: 380)
        }
        .sheet(item: $pendingReconciliation) { request in
            reconciliationSheet(request)
        }
        .confirmationDialog("Import \(readyCount) ready records?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Import to Native Studio") { loadPlan(commit: true) }
        } message: {
            Text("The source database is read-only. Existing native records and unavailable locations will be kept.")
        }
    }

    private var visibleRecords: [MigrationHistory.Record] {
        records.filter { showHidden || ($0.hidden != true && $0.hiddenByParent != true) }
    }

    private func archiveRow(_ item: MigrationHistory.Record) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(item.kind.capitalized) · \(item.displayName)")
                if item.preferred == true { Text("Preferred").font(.caption).foregroundStyle(.secondary) }
                if item.hidden == true || item.hiddenByParent == true { Text("Hidden").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if savedSelection?.recordKey == item.id {
                    Label("Selected", systemImage: "checkmark.circle.fill").font(.caption)
                } else {
                    Button("Select") { selectArchive(item, media: nil) }
                }
                if item.isLibraryRecord {
                    Menu {
                        Button("Rename Display Name…") {
                            displayName = item.title ?? ""
                            renameRecord = item
                        }
                        if item.kind == "version", let song = item.parentID {
                            Button(item.preferred == true ? "Clear Preference" : "Make Preferred") {
                                var arguments = ["archive-prefer", database.path, item.origin, song]
                                if item.preferred != true { arguments.append("--version=\(item.recordID)") }
                                archiveChange(arguments)
                            }
                        }
                        Button(item.hidden == true ? "Restore to Archive" : "Hide in Archive") {
                            var arguments = ["archive-hide", database.path, item.origin, item.kind, item.recordID]
                            if item.hidden == true { arguments.append("--restore") }
                            archiveChange(arguments)
                        }
                    } label: {
                        Label("Archive Actions", systemImage: "ellipsis.circle")
                    }
                }
            }
            Text("\(item.origin)\(item.stage.map { " · \($0)" } ?? "")")
                .font(.caption).foregroundStyle(.secondary)
            if let preferred = item.preferredVersion,
               let version = records.first(where: { $0.origin == item.origin && $0.kind == "version" && $0.recordID == preferred }) {
                HStack {
                    Text("Preferred version: \(version.displayName)").font(.caption).foregroundStyle(.secondary)
                    if version.hidden != true && version.hiddenByParent != true,
                       let media = version.payload?.files.first(where: { $0.available == true }) {
                        if media.url.pathExtension.lowercased() == "wav" {
                            Button("Open Preferred WAV") { openArchive(version, media: media, action: .studio) }
                        } else {
                            Button("Compare Preferred") { openArchive(version, media: media, action: .compare(false)) }
                        }
                    }
                }
            }
            ForEach(item.payload?.files ?? [], id: \.relative) { file in
                mediaRow(file, for: item)
            }
        }
    }

    private func mediaRow(_ file: MigrationHistory.Record.Payload.Media, for item: MigrationHistory.Record) -> some View {
        let url = file.url
        let available = file.available != false && FileManager.default.isReadableFile(atPath: url.path)
        let suffix = url.pathExtension.lowercased()
        let audio = ["wav", "mp3", "m4a", "aac", "flac", "aif", "aiff"].contains(suffix)
        return HStack {
            Text(file.originalURL.lastPathComponent).lineLimit(1).help(file.relative)
            if file.reconciled == true {
                Text(file.historicChecksumVerified == true ? "Verified Link" : "Confirmed Link")
                    .foregroundStyle(.secondary)
                    .help(file.replacementPath ?? file.path)
            }
            Spacer()
            if available {
                if savedSelection?.recordKey == item.id && savedSelection?.media == file.relative {
                    Image(systemName: "checkmark").accessibilityLabel("Selected file")
                } else {
                    Button("Select") { selectArchive(item, media: file.relative) }
                }
                if suffix == "wav" { Button("Open in Studio") { openArchive(item, media: file, action: .studio) } }
                if audio {
                    Button("Compare Source") { openArchive(item, media: file, action: .compare(true)) }
                    Button("Compare Processed") { openArchive(item, media: file, action: .compare(false)) }
                }
                Button("Show in Finder") { openArchive(item, media: file, action: .finder) }
                Button("Export Copy…") { exportArchive(item, media: file) }
                if file.hasHistoricChecksum == true {
                    Button("Locate Replacement…") { chooseReplacement(for: item, media: file) }
                }
            } else {
                Text(file.reconciled == true ? "Linked file unavailable or changed" : "Unavailable").foregroundStyle(.secondary)
                Button("Locate Replacement…") { chooseReplacement(for: item, media: file) }
            }
            if file.reconciled == true {
                Button("Restore Original Path") {
                    archiveChange(archiveArguments("archive-reconcile-remove", item, media: file))
                }
            }
        }
        .font(.caption)
    }

    private var request: Request? {
        let normalizedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedOrigin.isEmpty else { return nil }
        var locations: [String: String] = [:]
        for mapping in mappings {
            let label = mapping.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, let root = mapping.root, locations[label] == nil else { return nil }
            locations[label] = root.path
        }
        return Request(origin: normalizedOrigin, locations: locations, mediaRoot: mediaRoot?.path)
    }

    private var readyCount: Int { preview?.counts.values.reduce(0) { $0 + $1.ready } ?? 0 }

    private func report(_ value: MigrationReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Results").font(.headline)
            ForEach(value.counts.keys.sorted(), id: \.self) { kind in
                if let counts = value.counts[kind] {
                    Text("\(kind.capitalized) · \(counts.ready) ready, \(counts.existing) existing, \(counts.blocked) blocked")
                }
            }
            ForEach(value.rows.filter { $0.status == "blocked" }, id: \.id) { row in
                Text("\(row.kind.capitalized) \(row.album ?? row.recordID): \(row.reason ?? "Unavailable")")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private func selectSource() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.data]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let file = panel.url else { return }
        source = file
        if origin.isEmpty { origin = file.deletingPathExtension().lastPathComponent }
        preview = nil
    }

    private func selectFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func loadPlan(commit: Bool) {
        guard let source, let request, !busy else { return }
        let approval = preview?.approval
        if commit && approval == nil { return }
        busy = true
        status = nil
        error = nil
        Task {
            defer { busy = false }
            do {
                let mapping = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
                var command = [commit ? "migration-import" : "migration-preview",
                               source.path, database.path, "--mapping", mapping]
                if commit, let approval { command += ["--approval", approval] }
                let result = try await RenderBridge.run(command, as: MigrationReport.self)
                preview = result
                if let imported = result.imported {
                    status = "Imported \(imported) records."
                    try await history()
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func history() async throws {
        let result = try await RenderBridge.run(["migration-history", database.path], as: MigrationHistory.self)
        records = result.records
        savedSelection = result.selection
    }

    private func loadHistory() {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await history() } catch { self.error = error.localizedDescription }
        }
    }

    private func selectArchive(_ item: MigrationHistory.Record, media: String?) {
        var arguments = ["archive-select", database.path, item.origin, item.kind, item.recordID]
        if let media { arguments.append("--media=\(media)") }
        archiveChange(arguments)
    }

    private func archiveChange(_ arguments: [String]) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                _ = try await RenderBridge.run(arguments, as: ArchiveChange.self)
                try await history()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func archiveArguments(
        _ command: String, _ record: MigrationHistory.Record, media: MigrationHistory.Record.Payload.Media,
        options: [String] = [], extra: [String] = []
    ) -> [String] {
        [command, database.path, record.origin, record.kind, record.recordID] + options + ["--", media.relative] + extra
    }

    private func openArchive(
        _ record: MigrationHistory.Record, media: MigrationHistory.Record.Payload.Media, action: ArchiveOpen
    ) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let resolution = try await RenderBridge.run(
                    archiveArguments("archive-resolve", record, media: media), as: ArchiveResolved.self
                )
                let url = URL(fileURLWithPath: resolution.path)
                switch action {
                case .studio: openStudio(url)
                case .compare(let source): compare(url, source)
                case .finder: NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            } catch {
                try? await history()
                self.error = error.localizedDescription
            }
        }
    }

    private func chooseReplacement(for record: MigrationHistory.Record, media: MigrationHistory.Record.Payload.Media) {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if let type = UTType(filenameExtension: media.originalURL.pathExtension) { panel.allowedContentTypes = [type] }
        panel.prompt = "Verify Replacement"
        guard panel.runModal() == .OK, let candidate = panel.url else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let plan = try await RenderBridge.run(
                    archiveArguments("archive-reconcile-preview", record, media: media, extra: [candidate.path]),
                    as: ArchiveReconciliation.self
                )
                pendingReconciliation = PendingReconciliation(record: record, media: media, plan: plan)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func reconciliationSheet(_ request: PendingReconciliation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Link Replacement Media").font(.headline)
            Text(URL(fileURLWithPath: request.plan.replacementPath).lastPathComponent)
            Text(request.plan.requiresConfirmation
                 ? "This archive has no historical checksum. Confirm that you chose the intended file. SonusTemper will require these exact bytes whenever you use this link."
                 : "The replacement matches the historical checksum. SonusTemper will verify the file whenever you use this link.")
                .foregroundStyle(.secondary)
            Text("SHA-256 \(request.plan.sha256)").font(.caption.monospaced()).textSelection(.enabled)
            HStack {
                Spacer()
                Button("Cancel") { pendingReconciliation = nil }
                Button(request.plan.requiresConfirmation ? "Confirm Replacement" : "Link Verified File") {
                    var options = ["--approval", request.plan.approval]
                    if request.plan.requiresConfirmation { options.append("--confirm-unverified") }
                    let arguments = archiveArguments(
                        "archive-reconcile-apply", request.record, media: request.media,
                        options: options, extra: [request.plan.replacementPath]
                    )
                    pendingReconciliation = nil
                    archiveChange(arguments)
                }
            }
        }
        .padding(16)
        .frame(width: 460)
    }

    private func exportArchive(_ item: MigrationHistory.Record, media: MigrationHistory.Record.Payload.Media) {
        guard !busy else { return }
        let panel = NSSavePanel()
        if let type = UTType(filenameExtension: media.url.pathExtension) { panel.allowedContentTypes = [type] }
        panel.nameFieldStringValue = media.originalURL.lastPathComponent
        panel.prompt = "Export Copy"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let result = try await RenderBridge.run(
                    ["archive-export", database.path, item.origin, item.kind, item.recordID, "--",
                     media.relative, destination.path],
                    as: ArchiveExport.self
                )
                status = result.warning ?? "Exported \(URL(fileURLWithPath: result.exportedPath).lastPathComponent)."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
