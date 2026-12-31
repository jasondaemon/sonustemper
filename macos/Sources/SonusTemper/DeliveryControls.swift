import AppKit
import SwiftUI

private struct DeliveryCopy: Decodable, Sendable {
    let album: String
    let disposable: Bool
}

private struct DeliveryPreview: Decodable, Sendable {
    let tracks: Int
    let existing: [String]
    let unmanaged: [String]
    let canUpdateTags: Bool
    let disposable: Bool

    enum CodingKeys: String, CodingKey {
        case tracks, existing, unmanaged, disposable
        case canUpdateTags = "can_update_tags"
    }
}

private struct DeliveryResult: Decodable, Sendable {
    let status: String
}

private struct LayoutResult: Decodable, Sendable {
    let moves: [StudioAssets.LayoutMove]
}

private struct LocationLayout: Decodable, Sendable {
    struct Item: Decodable, Identifiable, Sendable {
        let artist: String
        let album: String
        let moves: [StudioAssets.LayoutMove]?
        let error: String?
        var id: String { "\(artist)/\(album)" }

        enum CodingKeys: String, CodingKey {
            case artist = "artist_folder"
            case album = "album_folder"
            case moves, error
        }
    }

    let albums: [Item]
    let errors: [Item]
}

@MainActor
struct DeliveryControls: View {
    private enum Operation: String {
        case direct = "Render into Delivery Copy"
        case reviewed = "Copy Reviewed Files"
        case tags = "Update MP3 Tags Only"
    }

    private struct Pending {
        let operation: Operation
        let copy: URL
        let arguments: [String]
        let replaces: Bool
    }

    let album: AlbumSource
    let readOnlyRoots: [URL]
    @ObservedObject var model: StudioModel
    @State private var copy: URL?
    @State private var checking = false
    @State private var replace = false
    @State private var preview: DeliveryPreview?
    @State private var layout: [StudioAssets.LayoutMove]?
    @State private var pending: Pending?
    @State private var applyLayout = false
    @State private var problem: String?
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Divider()
            HStack {
                Text("Delivery Copy").font(.headline)
                Spacer()
                ProgressView().controlSize(.small)
                    .opacity(checking ? 1 : 0)
                    .accessibilityLabel("Checking delivery")
                    .accessibilityHidden(!checking)
            }
            Text("Use a separate, writable album folder to keep the source library untouched.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(copy == nil ? "Create Delivery Copy…" : "Create Another Copy…") { chooseCopyDestination() }
                Button("Check Source Album") { preflight(copy: album.url) }
                    .help("Check track and output readiness without writing to the source.")
            }
            if let copy {
                Label(copy.path, systemImage: "folder").font(.caption).textSelection(.enabled)
                Toggle("Allow replacing files from a previous delivery", isOn: $replace)
                HStack {
                    Button("Check Delivery Copy") { preflight(copy: copy) }
                    Button("Preview Folder Layout") { inspectLayout(copy: copy, apply: false) }
                    Button("Apply Folder Layout…") { applyLayout = true }
                        .disabled(layout?.isEmpty != false)
                }
                HStack {
                    Button("Render into Copy…") { prepare(.direct, copy: copy) }
                    Button("Copy Reviewed Files…") { prepare(.reviewed, copy: copy) }
                        .disabled(model.reviewManifest(for: album) == nil)
                    Button("Update MP3 Tags Only…") { prepare(.tags, copy: copy) }
                }
            }
            if let preview {
                Text("\(preview.tracks) tracks · \(preview.existing.count) existing outputs")
                    .font(.callout)
                ForEach(preview.unmanaged, id: \.self) { path in
                    Text("Unmanaged: \(path)").font(.caption).foregroundStyle(.orange)
                }
                if preview.disposable && !preview.canUpdateTags {
                    Text("Tags-only delivery requires a previously owned MP3 for every track.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let layout {
                if layout.isEmpty {
                    Text("Folder layout needs no changes.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(layout) { move in
                    Text(move.source.map { "\($0) → \(move.target)" } ?? "Create \(move.target)")
                        .font(.caption)
                }
            }
            if let notice { Text(notice).font(.callout).foregroundStyle(.secondary) }
            if let problem { Text(problem).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            Divider()
            BulkLayoutControls(readOnlyRoots: readOnlyRoots)
        }
        .disabled(checking)
        .task(id: album.url) {
            copy = registeredDeliveryCopy(for: album)
            preview = nil
            noticesReset()
        }
        .confirmationDialog("Confirm delivery to copy", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible, presenting: pending) { request in
            Button(request.operation.rawValue, role: request.replaces ? .destructive : nil) { publish(request) }
        } message: { request in
            Text(request.copy.path)
        }
        .confirmationDialog("Apply the previewed folder layout?", isPresented: $applyLayout, titleVisibility: .visible) {
            if let copy {
                Button("Apply to Delivery Copy", role: .destructive) { inspectLayout(copy: copy, apply: true) }
            }
        } message: {
            if let copy { Text(copy.path) }
        }
    }

    private func chooseCopyDestination() {
        let panel = NSSavePanel()
        panel.prompt = "Create Copy"
        panel.nameFieldStringValue = album.url.lastPathComponent + " — Delivery Copy"
        panel.message = "Choose a new folder outside registered library locations."
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        guard !isWithinLibrary(destination, roots: readOnlyRoots) else {
            problem = "Choose a delivery folder outside the registered library."
            return
        }
        let source = album
        perform {
            let response = try await RenderBridge.run(
                ["copy-for-delivery", source.url.path, destination.path], as: DeliveryCopy.self
            )
            guard response.disposable else { throw StudioError("The engine did not register a writable copy.") }
            let selected = URL(fileURLWithPath: response.album, isDirectory: true)
            var copies = UserDefaults.standard.dictionary(forKey: "nativeDeliveryCopies") ?? [:]
            copies[source.url.path] = selected.path
            UserDefaults.standard.set(copies, forKey: "nativeDeliveryCopies")
            copy = selected
            layout = nil
            preview = nil
            notice = "Delivery copy registered."
        }
    }

    private func preflight(copy: URL) {
        perform {
            let arguments = try deliveryArguments("preflight-album", for: copy)
            preview = try await RenderBridge.run(arguments, as: DeliveryPreview.self)
        }
    }

    private func prepare(_ operation: Operation, copy: URL) {
        guard !isWithinLibrary(copy, roots: readOnlyRoots) else {
            problem = "Choose a delivery copy outside the registered library."
            return
        }
        let manifest = model.reviewManifest(for: album)
        let replaces = replace
        perform {
            let preflightArguments = try deliveryArguments("preflight-album", for: copy, tagsOnly: operation == .tags)
            let directArguments = ["publish-album"] + Array(preflightArguments.dropFirst())
            let assessment = try await RenderBridge.run(
                preflightArguments,
                as: DeliveryPreview.self
            )
            preview = assessment
            guard assessment.disposable else { throw StudioError("Create a registered delivery copy first.") }
            if operation == .tags && !assessment.canUpdateTags {
                throw StudioError("Deliver every track before updating its MP3 tags.")
            }
            if operation != .tags && !replaces && !assessment.existing.isEmpty {
                throw StudioError("Existing outputs require explicit replacement approval.")
            }
            let arguments: [String]
            if operation == .reviewed {
                guard let manifest else { throw StudioError("Review the current album settings first.") }
                arguments = ["publish-review", manifest.path, copy.path] + (replaces ? ["--replace"] : [])
            } else {
                arguments = directArguments
            }
            pending = Pending(operation: operation, copy: copy, arguments: arguments, replaces: replaces)
        }
    }

    private func publish(_ request: Pending) {
        perform {
            let result = try await RenderBridge.run(request.arguments, as: DeliveryResult.self)
            guard result.status == "complete" else { throw StudioError("Delivery did not complete.") }
            preview = nil
            notice = "Delivery complete in \(request.copy.lastPathComponent)."
        }
    }

    private func inspectLayout(copy: URL, apply: Bool) {
        guard !apply || !isWithinLibrary(copy, roots: readOnlyRoots) else {
            problem = "Choose a delivery copy outside the registered library."
            return
        }
        perform {
            let result = try await RenderBridge.run(
                ["organize-album", copy.path] + (apply ? ["--apply"] : []), as: LayoutResult.self
            )
            layout = apply ? [] : result.moves
            if apply { notice = "Applied \(result.moves.count) folder changes to the delivery copy." }
        }
    }

    private func deliveryArguments(_ command: String, for path: URL, tagsOnly: Bool = false) throws -> [String] {
        let settings = String(decoding: try JSONEncoder().encode(model.settings), as: UTF8.self)
        var arguments = [command, path.path, album.stage.rawValue, "--settings", settings]
        if replace { arguments.append("--replace") }
        if tagsOnly { arguments.append("--metadata-only") }
        return arguments
    }

    private func noticesReset() {
        problem = nil
        notice = nil
    }

    private func perform(_ operation: @escaping () async throws -> Void) {
        noticesReset()
        checking = true
        Task {
            defer { checking = false }
            do { try await operation() } catch { problem = error.localizedDescription }
        }
    }
}

func registeredDeliveryCopy(for album: AlbumSource) -> URL? {
    guard let saved = UserDefaults.standard.dictionary(forKey: "nativeDeliveryCopies")?[album.url.path] as? String else {
        return nil
    }
    return URL(fileURLWithPath: saved, isDirectory: true)
}

func isWithinLibrary(_ destination: URL, roots: [URL]) -> Bool {
    let target = destination.deletingLastPathComponent().resolvingSymlinksInPath()
        .appendingPathComponent(destination.lastPathComponent).standardizedFileURL.pathComponents
    return roots.contains { root in
        let parent = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return target.count >= parent.count && zip(target, parent).allSatisfy {
            $0.0.caseInsensitiveCompare($0.1) == .orderedSame
        }
    }
}

@MainActor
private struct BulkLayoutControls: View {
    let readOnlyRoots: [URL]
    @State private var target: URL?
    @State private var plan: LocationLayout?
    @State private var busy = false
    @State private var problem: String?
    @State private var confirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Organize Delivery Folders").font(.headline)
            Text("Preview folder changes across multiple delivery copies before applying them.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Preview Folder Changes…") { choose() }
                Button("Apply Folder Changes…") { confirm = true }
                    .disabled(target == nil || plan?.errors.isEmpty != true || plan?.albums.isEmpty != false)
                ProgressView().controlSize(.small)
                    .opacity(busy ? 1 : 0)
                    .accessibilityLabel("Checking folder changes")
                    .accessibilityHidden(!busy)
            }
            if let target { Text(target.path).font(.caption.monospaced()) }
            if let plan {
                ForEach(plan.albums) { result in
                    Text("\(result.artist) / \(result.album) · \(result.moves?.count ?? 0) folder changes")
                }
                ForEach(plan.errors) { result in
                    Text("\(result.artist) / \(result.album): \(result.error ?? "Unknown error")")
                        .foregroundStyle(.red)
                }
                if plan.albums.isEmpty && plan.errors.isEmpty {
                    Text("No folder changes needed.").foregroundStyle(.secondary)
                }
            }
            if let problem { Text(problem).foregroundStyle(.red) }
        }
        .disabled(busy)
        .confirmationDialog("Organize albums at this location?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Apply to Registered Delivery Copies", role: .destructive) {
                if let target { inspect(target, apply: true) }
            }
        } message: {
            if let target { Text(target.path) }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "Preview Layout"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        inspect(folder, apply: false)
    }

    private func inspect(_ folder: URL, apply: Bool) {
        if apply {
            let overlaps = isWithinLibrary(folder, roots: readOnlyRoots) ||
                readOnlyRoots.contains { isWithinLibrary($0, roots: [folder]) }
            guard !overlaps else {
                problem = "Choose a delivery location outside the registered library."
                return
            }
        }
        target = folder
        busy = true
        problem = nil
        plan = nil
        Task {
            defer { busy = false }
            do {
                plan = try await RenderBridge.run(
                    ["organize-location", folder.path] + (apply ? ["--apply"] : []), as: LocationLayout.self
                )
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
