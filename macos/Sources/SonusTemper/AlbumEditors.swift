import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct AlbumTagsEditor: View {
    let album: AlbumSource
    let tracks: [LibraryListing.Source]
    @Binding var settings: MasteringSettings
    let readOnlyRoots: [URL]
    let coverAdded: () async -> Void
    @State private var coverToImport: URL?
    @State private var coverProblem: String?
    @State private var editor: LibraryListing.Source?
    private enum TagField: Hashable {
        case album, artist, albumArtist
        case number(String), title(String)
    }

    @State private var trackOrder: [String] = []
    @State private var clearedField: TagField?
    @FocusState private var focusedField: TagField?
    @State private var assets: StudioAssets?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                let folderArtist = album.url.deletingLastPathComponent().lastPathComponent
                albumField("Album", field: .album, value: $settings.album, fallback: album.url.lastPathComponent)
                albumField("Album Artist", field: .albumArtist, value: $settings.albumArtist,
                           fallback: settings.artist.isEmpty ? folderArtist : settings.artist)
                albumField("Artist", field: .artist, value: $settings.artist, fallback: folderArtist)
                let prefix = album.url.lastPathComponent.prefix(4)
                if album.url.lastPathComponent.dropFirst(4).hasPrefix(" - "),
                   let year = Int(prefix), (1000...9999).contains(year) {
                    Text("Year: \(String(year))").foregroundStyle(.secondary)
                }
            }
            HStack {
                Text("Album artwork").font(.headline)
                Button("Add Cover…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.jpeg, .png]
                    panel.message = "Choose a 3000 × 3000 pixel JPEG or PNG."
                    guard panel.runModal() == .OK else { return }
                    coverProblem = nil
                    coverToImport = panel.url
                }
                .disabled(coverToImport != nil)
                if !settings.cover.isEmpty {
                    Button("Clear selection") { settings.cover = "" }
                }
            }
            Group {
                if let assets {
                    if assets.covers.isEmpty {
                        Text("No 3000 × 3000 images found in this album folder.").foregroundStyle(.secondary)
                    } else {
                        ScrollView(.horizontal) {
                            HStack(alignment: .top, spacing: 10) {
                                ForEach(assets.covers) { cover in
                                    Button {
                                        settings.cover = cover.name
                                    } label: {
                                        VStack(alignment: .leading, spacing: 5) {
                                            CoverThumbnail(path: cover.path)
                                            Text(cover.name).lineLimit(2)
                                        }
                                        .frame(width: 112)
                                        .padding(6)
                                        .background(
                                            settings.cover == cover.name ? Color.accentColor.opacity(0.18) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 6)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityAddTraits(settings.cover == cover.name ? .isSelected : [])
                                }
                            }
                        }
                    }
                } else if let problem {
                    Text(problem).font(.callout).foregroundStyle(.red)
                } else {
                    ProgressView("Finding artwork…")
                }
            }
            .frame(height: 160, alignment: .topLeading)
            Divider()
            Text("Album tracks").font(.headline)
            ForEach(displayTracks) { track in
                HStack {
                    Image(systemName: "line.3.horizontal")
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                        .draggable(track.id)
                        .help("Drag to reorder")
                        .accessibilityLabel("Reorder \(track.name)")
                        .accessibilityAction(named: Text("Move up")) { move(track, by: -1) }
                        .accessibilityAction(named: Text("Move down")) { move(track, by: 1) }
                    TextField("Track number", text: tag(track, \.number))
                        .focused($focusedField, equals: .number(track.id))
                        .onSubmit { focusedField = nil }
                        .frame(width: 65)
                        .accessibilityLabel("Track number for \(track.name)")
                    TextField("Title", text: tag(track, \.title))
                        .focused($focusedField, equals: .title(track.id))
                        .accessibilityLabel("Title for \(track.name)")
                    Text(track.name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: 180, alignment: .leading)
                        .help(track.name)
                    if StudioLayoutExperiment.includes("prompts") {
                        Button("Prompts & Lyrics…") { editor = track }
                            .fixedSize()
                            .accessibilityLabel("Edit prompts and lyrics for \(track.name)")
                    }
                }
                .dropDestination(for: String.self) { ids, _ in
                    guard ids.count == 1, let id = ids.first,
                          let from = displayTracks.firstIndex(where: { $0.id == id }),
                          let to = displayTracks.firstIndex(where: { $0.id == track.id }) else { return false }
                    return moveTrack(from: from, to: to)
                }
            }
        }
        .onChange(of: tracks.map(\.id)) { _ in trackOrder = [] }
        .onChange(of: focusedField) { _ in
            clearedField = nil
            trackOrder = []
        }
        .alert("Couldn’t Add Cover", isPresented: Binding(
            get: { coverProblem != nil },
            set: { if !$0 { coverProblem = nil } }
        )) {
            Button("OK") { coverProblem = nil }
        } message: {
            Text(coverProblem ?? "")
        }
        .sheet(item: $editor) { track in
            TrackEditor(album: album, track: track, existing: settings.trackText[track.name], readOnlyRoots: readOnlyRoots) { value in
                settings.trackText[track.name] = value
                editor = nil
            }
        }
        .task(id: coverToImport) {
            guard let coverToImport else { return }
            defer { self.coverToImport = nil }
            do {
                let cover = try await RenderBridge.run(
                    ["add-album-cover", album.url.path, coverToImport.path], as: StudioAssets.Cover.self
                )
                guard !Task.isCancelled else { return }
                settings.cover = cover.name
                assets = try await RenderBridge.assets(album: album)
                await coverAdded()
            } catch {
                if !Task.isCancelled { coverProblem = error.localizedDescription }
            }
        }
        .task(id: album) {
            assets = nil
            problem = nil
            do {
                let listing = try await RenderBridge.assets(album: album)
                if !Task.isCancelled { assets = listing }
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    private func albumField(_ label: String, field: TagField, value: Binding<String>, fallback: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            TextField(label, text: Binding(
                get: {
                    if focusedField == field, clearedField == field { return "" }
                    return value.wrappedValue.isEmpty ? fallback : value.wrappedValue
                },
                set: {
                    clearedField = $0.isEmpty ? field : nil
                    value.wrappedValue = $0
                }
            ))
            .focused($focusedField, equals: field)
        }
    }

    private var displayTracks: [LibraryListing.Source] {
        if trackOrder.isEmpty { return settings.orderedTracks(tracks, name: \.name) }
        let byID = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        return trackOrder.compactMap { byID[$0] }
    }

    private func move(_ track: LibraryListing.Source, by step: Int) {
        guard let from = displayTracks.firstIndex(where: { $0.id == track.id }) else { return }
        _ = moveTrack(from: from, to: from + step)
    }

    private func moveTrack(from: Int, to: Int) -> Bool {
        var ordered = displayTracks
        guard from != to, ordered.indices.contains(to) else { return false }
        let moved = ordered.remove(at: from)
        ordered.insert(moved, at: to)
        trackOrder = ordered.map(\.id)
        var tags = settings.tags
        for (index, track) in ordered.enumerated() {
            tags[track.name, default: StudioTrackTags()].number = String(index + 1)
        }
        settings.tags = tags
        return true
    }

    private func tag(_ track: LibraryListing.Source, _ field: WritableKeyPath<StudioTrackTags, String>) -> Binding<String> {
        let input: TagField = field == \StudioTrackTags.number ? .number(track.id) : .title(track.id)
        return Binding(
            get: {
                if focusedField == input, clearedField == input { return "" }
                let value = (settings.tags[track.name] ?? StudioTrackTags())[keyPath: field]
                let index = tracks.firstIndex { $0.id == track.id } ?? 0
                return value.isEmpty ? StudioTrackTags.defaults(for: track.name, position: index + 1)[keyPath: field] : value
            },
            set: { value in
                clearedField = value.isEmpty ? input : nil
                if field == \StudioTrackTags.number, trackOrder.isEmpty { trackOrder = displayTracks.map(\.id) }
                var tags = settings.tags[track.name] ?? StudioTrackTags()
                tags[keyPath: field] = String(value.prefix(200))
                if tags.title.isEmpty && tags.number.isEmpty {
                    settings.tags.removeValue(forKey: track.name)
                } else {
                    settings.tags[track.name] = tags
                }
            }
        )
    }
}

struct CoverThumbnail: View {
    let path: String
    var size: CGFloat = 112
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .background(.quaternary)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .task(id: path) {
            let thumbnail = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil as CGImage? }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 384,
                ]
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            }.value
            if !Task.isCancelled { image = thumbnail }
        }
    }
}

@MainActor
private struct TrackEditor: View {
    enum Field: String, CaseIterable {
        case style = "Style Prompt"
        case negative = "Negative Prompt"
        case prompt = "Lyrics Prompt"
        case lyrics = "Submission Lyrics"

        var engineKind: String {
            switch self {
            case .style: return "style"
            case .negative: return "negative"
            case .prompt: return "prompt"
            case .lyrics: return "lyrics"
            }
        }
    }

    let album: AlbumSource
    let track: LibraryListing.Source
    let existing: StudioTrackText?
    let readOnlyRoots: [URL]
    let save: (StudioTrackText) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var field = Field.style
    @State private var draft = StudioTrackText()
    @State private var loaded = false
    @State private var generating = false
    @State private var saveCopyConfirmation = false
    @State private var problem: String?
    @State private var savedMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(track.name).font(.headline)
            if loaded {
                Picker("Text", selection: $field) {
                    ForEach(Field.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                TextEditor(text: currentText)
                    .font(.system(.body, design: .monospaced))
                    .accessibilityLabel(field.rawValue)
                    .frame(minHeight: 220)
                    .border(Color.secondary.opacity(0.25))
                if field == .prompt {
                    Text("Finalizing uses the cleaned lyrics from this prompt when Submission Lyrics is empty.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button(field == .lyrics ? "Copy for DistroKid" : "Copy Prompt") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(currentText.wrappedValue, forType: .string)
                    }
                    .disabled(currentText.wrappedValue.isEmpty)
                    Button("Build Lyrics Draft from Prompt") { generateDraft() }
                        .disabled(generating || (draft.prompt ?? "").isEmpty)
                }
            } else if problem == nil {
                ProgressView("Reading track text…")
            }
            if let problem {
                Text(problem).foregroundStyle(.red).textSelection(.enabled)
            }
            if let savedMessage { Text(savedMessage).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if registeredDeliveryCopy(for: album) != nil {
                    Button("Save Field to Delivery Copy…") { saveCopyConfirmation = true }
                        .disabled(!loaded || generating)
                }
                Button("Save to Album Draft") { save(draft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!loaded || generating)
            }
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 380)
        .confirmationDialog("Save \(field.rawValue) to the delivery copy?", isPresented: $saveCopyConfirmation,
                            titleVisibility: .visible) {
            Button("Save to Delivery Copy") { saveFieldToCopy() }
        } message: {
            if let copy = registeredDeliveryCopy(for: album) { Text(copy.path) }
        }
        .task {
            do {
                let text = try await RenderBridge.trackText(album: album, track: track.name)
                guard !Task.isCancelled else { return }
                draft = StudioTrackText(
                    style: existing?.style ?? text.style,
                    negative: existing?.negative ?? text.negative,
                    prompt: existing?.prompt ?? text.prompt,
                    lyrics: existing?.lyrics ?? text.lyrics
                )
                loaded = true
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    private var currentText: Binding<String> {
        let key: WritableKeyPath<StudioTrackText, String?>
        switch field {
        case .style: key = \.style
        case .negative: key = \.negative
        case .prompt: key = \.prompt
        case .lyrics: key = \.lyrics
        }
        return Binding(
            get: { draft[keyPath: key] ?? "" },
            set: { draft[keyPath: key] = String($0.prefix(30_000)) }
        )
    }

    private func generateDraft() {
        let text = draft.prompt ?? ""
        problem = nil
        generating = true
        Task {
            defer { generating = false }
            do {
                draft.lyrics = try await RenderBridge.lyricsDraft(text: text).draft
                field = .lyrics
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private struct SavedField: Decodable, Sendable {
        let saved: Bool
    }

    private func saveFieldToCopy() {
        guard let copy = registeredDeliveryCopy(for: album),
              !isWithinLibrary(copy, roots: readOnlyRoots) else { return }
        let text = currentText.wrappedValue
        let field = field
        generating = true
        problem = nil
        savedMessage = nil
        Task {
            defer { generating = false }
            do {
                let result = try await RenderBridge.run(
                    ["save-track-text", "--kind", field.engineKind, "--text", text,
                     copy.path, album.stage.rawValue, "--", track.name],
                    as: SavedField.self
                )
                guard result.saved else { throw StudioError("The copy did not save the selected field.") }
                savedMessage = "Saved \(field.rawValue) to the delivery copy."
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
