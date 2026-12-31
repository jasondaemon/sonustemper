import AppKit
import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    static let nativeAddSongs = Self("SonusTemper.addSongs")
}

enum SourceStage: String, CaseIterable, Hashable, Sendable {
    case raw, mastered

    var title: String { self == .raw ? "Raw WAVs" : "Existing masters" }
}

struct AlbumSource: Hashable, Sendable {
    let url: URL
    let stage: SourceStage
}

@MainActor
final class NativeLibrary: ObservableObject {
    enum Availability: String {
        case unknown = "Not checked"
        case checking = "Checking"
        case online = "Available"
        case offline = "Unavailable"
    }

    private struct Position: Codable {
        var artist: String?
        var album: String?
        var track: String?
    }

    @Published private(set) var roots: [URL] = []
    @Published private(set) var root: URL?
    @Published private(set) var artist: String?
    @Published private(set) var album: String?
    @Published private(set) var artists: [String] = []
    @Published private(set) var albums: [String] = []
    @Published private(set) var albumCounts: [String: Int] = [:]
    @Published private(set) var masteredAlbumCounts: [String: Int] = [:]
    @Published private(set) var songCounts: [String: Int] = [:]
    @Published private(set) var masteredAlbums = Set<String>()
    @Published private(set) var looseWAVs: [URL] = []
    @Published private(set) var importProblem: String?
    @Published private(set) var importing = false
    @Published private(set) var sources: LibraryListing.Sources?
    @Published private(set) var assets: StudioAssets?
    @Published private(set) var stage = SourceStage.raw
    @Published private(set) var availability: [String: Availability] = [:]
    @Published private(set) var restoredTrack: LibraryListing.Source?
    @Published private(set) var loading = false
    @Published private(set) var problem: String?

    private static let rootKey = "nativeLibraryRoot"
    private static let rootsKey = "nativeLibraryRoots"
    private static let positionsKey = "nativeLibraryPositions"
    private var hasStarted = false
    private var requestID = UUID()
    private var albumDirectory: URL?
    private var initializedRoots = Set<String>()
    private var positions: [String: Position] = [:]

    var selectedAlbum: AlbumSource? {
        guard let root, let artist, let album, sources != nil, !tracks.isEmpty, !loading else { return nil }
        let folder = albumDirectory ?? root
            .appendingPathComponent(artist, isDirectory: true)
            .appendingPathComponent(album, isDirectory: true)
        return AlbumSource(url: folder, stage: stage)
    }

    var tracks: [LibraryListing.Source] {
        (stage == .raw ? sources?.raw : sources?.mastered) ?? []
    }

    init() {
        let defaults = UserDefaults.standard
        roots = (defaults.stringArray(forKey: Self.rootsKey) ?? []).filter { $0.hasPrefix("/") }.map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        if let path = UserDefaults.standard.string(forKey: Self.rootKey), path.hasPrefix("/") {
            root = URL(fileURLWithPath: path, isDirectory: true)
            if let root, !roots.contains(root) { roots.append(root) }
        }
        if let stored = defaults.data(forKey: Self.positionsKey),
           let decoded = try? JSONDecoder().decode([String: Position].self, from: stored) {
            positions = decoded
        }
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        if roots.isEmpty, root == nil, !UserDefaults.standard.bool(forKey: "nativeDefaultLibraryCreated") {
            do {
                let music = try FileManager.default.url(
                    for: .musicDirectory, in: .userDomainMask, appropriateFor: nil, create: true
                )
                let folder = music.appendingPathComponent("SonusTemper", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                roots = [folder]
                UserDefaults.standard.set([folder.path], forKey: Self.rootsKey)
                UserDefaults.standard.set(true, forKey: "nativeDefaultLibraryCreated")
                selectRoot(folder)
            } catch {
                problem = error.localizedDescription
            }
        } else {
            restore()
        }
    }

    func chooseRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add Library"
        panel.message = "Choose the folder containing your artist folders."
        if let root { panel.directoryURL = root }
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        let folder = selected.resolvingSymlinksInPath().standardizedFileURL
        if !roots.contains(folder) {
            roots.append(folder)
            UserDefaults.standard.set(roots.map(\.path), forKey: Self.rootsKey)
        }
        hasStarted = true
        if folder == root { retry() } else { selectRoot(folder) }
    }

    func selectRoot(_ selected: URL?) {
        guard root != selected else { return }
        requestID = UUID()
        root = selected
        looseWAVs = []
        importProblem = nil
        artist = nil
        album = nil
        artists = []
        albumCounts = [:]
        masteredAlbumCounts = [:]
        albums = []
        songCounts = [:]
        masteredAlbums = []
        sources = nil
        assets = nil
        albumDirectory = nil
        restoredTrack = nil
        problem = nil
        loading = false
        stage = .raw
        if let selected {
            UserDefaults.standard.set(selected.path, forKey: Self.rootKey)
            restore()
        } else {
            UserDefaults.standard.removeObject(forKey: Self.rootKey)
        }
    }

    func forgetRoot(_ location: URL) {
        if root == location { selectRoot(nil) }
        roots.removeAll { $0 == location }
        availability[location.path] = nil
        initializedRoots.remove(location.path)
        positions[location.path] = nil
        UserDefaults.standard.set(roots.map(\.path), forKey: Self.rootsKey)
        savePositions()
    }

    func checkAvailability() {
        for location in roots {
            availability[location.path] = .checking
            Task {
                let found = try? await RenderBridge.listLibrary(root: location, artist: nil, album: nil)
                guard roots.contains(location) else { return }
                availability[location.path] = found?.artists == nil ? .offline : .online
            }
        }
    }

    func retry() {
        guard let root else { return }
        if initializedRoots.contains(root.path) {
            refresh()
        } else {
            restore()
        }
    }

    private func restore() {
        guard let root else { return }
        let id = UUID()
        requestID = id
        problem = nil
        loading = true
        availability[root.path] = .checking
        let saved = positions[root.path]
        artist = nil
        album = nil
        albums = []
        songCounts = [:]
        masteredAlbums = []
        sources = nil
        albumDirectory = nil
        restoredTrack = nil
        Task {
            defer { if requestID == id { loading = false } }
            do {
                let listing = try await RenderBridge.listLibrary(root: root, artist: nil, album: nil)
                guard requestID == id, let names = listing.artists else { return }
                artists = names
                looseWAVs = (listing.looseWAVs ?? []).map { URL(fileURLWithPath: $0) }
                albumCounts = listing.albumCounts ?? [:]
                masteredAlbumCounts = listing.masteredAlbumCounts ?? [:]
                availability[root.path] = .online
                initializedRoots.insert(root.path)
                if let savedArtist = saved?.artist, names.contains(savedArtist) {
                    let listing = try await RenderBridge.listLibrary(root: root, artist: savedArtist, album: nil)
                    guard requestID == id, let names = listing.albums else { return }
                    artist = savedArtist
                    albums = names
                    songCounts = listing.songCounts ?? [:]
                        masteredAlbums = Set(listing.masteredAlbums ?? [])
                    if let savedAlbum = saved?.album, names.contains(savedAlbum) {
                        let listing = try await RenderBridge.listLibrary(root: root, artist: savedArtist, album: savedAlbum)
                        guard requestID == id, let found = listing.sources else { return }
                        album = savedAlbum
                        sources = found
                        albumDirectory = listing.albumDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
                        stage = preferredStage(in: found)
                        restoredTrack = tracks.first { $0.name == saved?.track } ?? tracks.first
                    }
                }
            } catch {
                guard requestID == id else { return }
                availability[root.path] = .offline
                initializedRoots.remove(root.path)
                problem = error.localizedDescription
            }
        }
    }

    func selectArtist(_ selected: String?) {
        guard artist != selected else { return }
        artist = selected
        album = nil
        albums = []
        songCounts = [:]
        masteredAlbums = []
        sources = nil
        albumDirectory = nil
        stage = .raw
        remember(track: nil)
        refresh()
    }

    func selectAlbum(_ selected: String?) {
        guard album != selected else { return }
        album = selected
        sources = nil
        albumDirectory = nil
        stage = .raw
        remember(track: nil)
        refresh()
    }

    func remember(track: String?) {
        guard let root else { return }
        restoredTrack = nil
        positions[root.path] = Position(artist: artist, album: album, track: track)
        savePositions()
    }

    func takeRestoredTrack() -> LibraryListing.Source? {
        let result = restoredTrack
        restoredTrack = nil
        return result
    }

    private func savePositions() {
        if let data = try? JSONEncoder().encode(positions) {
            UserDefaults.standard.set(data, forKey: Self.positionsKey)
        }
    }

    func refresh() {
        guard let root else { return }
        let id = UUID()
        requestID = id
        let artist = artist
        let album = album
        problem = nil
        loading = true
        Task {
            defer {
                if requestID == id { loading = false }
            }
            do {
                let listing = try await RenderBridge.listLibrary(root: root, artist: artist, album: album)
                guard requestID == id else { return }
                availability[root.path] = .online
                if let album, !album.isEmpty {
                    guard let tracks = listing.sources else { throw StudioError("The album listing is incomplete.") }
                    let opening = sources == nil
                    sources = tracks
                    stage = preferredStage(in: tracks)
                    if opening { restoredTrack = self.tracks.first }
                    albumDirectory = listing.albumDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
                } else if let artist, !artist.isEmpty {
                    guard let found = listing.albums else { throw StudioError("The artist listing is incomplete.") }
                    albums = found
                    songCounts = listing.songCounts ?? [:]
                    masteredAlbums = Set(listing.masteredAlbums ?? [])
                } else {
                    guard let found = listing.artists else { throw StudioError("The library listing is incomplete.") }
                    artists = found
                    looseWAVs = (listing.looseWAVs ?? []).map { URL(fileURLWithPath: $0) }
                    albumCounts = listing.albumCounts ?? [:]
                    masteredAlbumCounts = listing.masteredAlbumCounts ?? [:]
                }
            } catch {
                guard requestID == id else { return }
                sources = nil
                availability[root.path] = .offline
                problem = error.localizedDescription
            }
        }
    }

    func refreshIndex() async {
        guard let root else { return }
        let artist = artist
        let rootListing = try? await RenderBridge.listLibrary(root: root, artist: nil, album: nil)
        guard self.root == root else { return }
        if let rootListing {
            artists = rootListing.artists ?? []
            albumCounts = rootListing.albumCounts ?? [:]
            masteredAlbumCounts = rootListing.masteredAlbumCounts ?? [:]
            looseWAVs = (rootListing.looseWAVs ?? []).map { URL(fileURLWithPath: $0) }
        }
        if let artist, let listing = try? await RenderBridge.listLibrary(root: root, artist: artist, album: nil),
           self.root == root, self.artist == artist {
            albums = listing.albums ?? []
            songCounts = listing.songCounts ?? [:]
            masteredAlbums = Set(listing.masteredAlbums ?? [])
        }
    }

    private struct ImportReceipt: Decodable, Sendable { let imported: Int }

    func importSongs(_ draft: SongImport) async -> Bool {
        guard let root, !importing else { return false }
        importing = true
        importProblem = nil
        defer { importing = false }
        let artist = draft.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = draft.album.trimmingCharacters(in: .whitespacesAndNewlines)
        let songs = draft.songs.flatMap { ["--song", $0.url.path, $0.title.trimmingCharacters(in: .whitespacesAndNewlines)] }
        do {
            _ = try await RenderBridge.run(
                ["import-library-wavs", root.path, artist, album] + songs, as: ImportReceipt.self
            )
            if self.root == root {
                rememberImportedAlbum(artist: artist, album: album, firstSong: draft.songs.first?.title)
                restore()
            }
            return true
        } catch {
            importProblem = error.localizedDescription
            return false
        }
    }

    private func rememberImportedAlbum(artist: String, album: String, firstSong: String?) {
        guard let root else { return }
        let track = firstSong.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) + ".wav" }
        positions[root.path] = Position(artist: artist, album: album, track: track)
        savePositions()
    }

    private func preferredStage(in sources: LibraryListing.Sources) -> SourceStage {
        sources.raw.isEmpty && !sources.mastered.isEmpty ? .mastered : .raw
    }

    func loadAssets(for album: AlbumSource?) async {
        assets = nil
        guard let album else { return }
        do {
            let result = try await RenderBridge.assets(album: album)
            guard selectedAlbum == album, !Task.isCancelled else { return }
            assets = result
        } catch {
            // The independent read-only track browser is still usable.
        }
    }
}

struct SongImport: Identifiable {
    struct Song: Identifiable {
        let url: URL
        var id: URL { url }
        var title: String
    }

    let id = UUID()
    var artist: String
    var album: String
    var songs: [Song]
}

@MainActor
private struct SongImportSheet: View {
    @State var draft: SongImport
    @ObservedObject var library: NativeLibrary
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Songs to Library").font(.headline)
            TextField("Artist", text: $draft.artist)
            TextField("Album", text: $draft.album)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach($draft.songs) { $song in
                        TextField(song.url.lastPathComponent, text: $song.title)
                    }
                }
            }
            .frame(height: min(220, CGFloat(draft.songs.count) * 34))
            Text("Copies the WAVs into the album’s Demo folder for new albums. The original files stay in place.")
                .font(.caption).foregroundStyle(.secondary)
            if let error = library.importProblem {
                Text(error).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Songs") {
                    Task { if await library.importSongs(draft) { dismiss() } }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(([draft.artist, draft.album] + draft.songs.map(\.title)).contains {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                })
            }
        }
        .padding(20)
        .frame(width: 470)
        .disabled(library.importing)
        .interactiveDismissDisabled(library.importing)
    }
}

@MainActor
struct NativeLibrarySidebar: View {
    @ObservedObject var library: NativeLibrary
    @ObservedObject var studio: StudioModel
    @AppStorage("nativeShowNewAlbums") private var showNew = true
    @AppStorage("nativeShowMasteredAlbums") private var showMastered = true
    @State private var songImport: SongImport?

    private var filteredAlbumCounts: [String: Int] {
        library.albumCounts.reduce(into: [:]) { counts, entry in
            let mastered = library.masteredAlbumCounts[entry.key, default: 0]
            counts[entry.key] = (showNew ? entry.value - mastered : 0) + (showMastered ? mastered : 0)
        }
    }

    private var visibleAlbums: [String] {
        library.albums.filter { library.masteredAlbums.contains($0) ? showMastered : showNew }
    }

    private func addSongs(_ files: [URL]? = nil) {
        guard library.root != nil, studio.canChooseSource, !library.loading else { return }
        let chosen: [URL]
        if let files {
            chosen = files
        } else {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.wav]
            panel.allowsMultipleSelection = true
            guard panel.runModal() == .OK else { return }
            chosen = panel.urls
        }
        songImport = SongImport(artist: library.artist ?? "", album: library.album ?? "", songs: chosen.map {
            SongImport.Song(url: $0, title: $0.deletingPathExtension().lastPathComponent)
        })
    }

    var body: some View {
        GeometryReader { geometry in
            sidebar(folderRows: min(7, max(4, Int(geometry.size.height / 110))))
        }
    }

    private func sidebar(folderRows: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Library").font(.title3.bold())
                Spacer()
                ProgressView()
                    .controlSize(.small)
                    .opacity(library.loading ? 1 : 0)
                    .accessibilityLabel("Reading library")
                    .accessibilityHidden(!library.loading)
                if library.root != nil {
                    Button { library.retry(); Task { await library.refreshIndex() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Refresh this library location")
                    .accessibilityLabel("Refresh library")
                    .disabled(studio.isRenderingAlbum)
                }
            }
            if !library.roots.isEmpty {
                Picker("Storage", selection: Binding(
                    get: { library.root?.path ?? "" },
                    set: { path in library.selectRoot(library.roots.first { $0.path == path }) }
                )) {
                    Text("Choose storage").tag("")
                    ForEach(library.roots, id: \.path) { location in
                        let state = library.availability[location.path] ?? .unknown
                        Text(location.lastPathComponent + (state == .offline ? " · offline" : "")).tag(location.path)
                    }
                }
                .disabled(!studio.canChooseSource)
            }
            if let root = library.root {
                Text(root.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(root.path)
                HStack {
                    Button("Add Song…") { addSongs() }
                    if !library.looseWAVs.isEmpty {
                        Button("Review Dropped WAVs…") { addSongs(library.looseWAVs) }
                    }
                }
                .disabled(!studio.canChooseSource || library.loading || library.problem != nil)
                HStack {
                    Toggle("New", isOn: $showNew)
                    Toggle("Mastered", isOn: $showMastered)
                }
                .toggleStyle(.checkbox)
                if let problem = library.problem {
                    Text("Couldn’t read the library").font(.headline)
                    Text(problem).font(.callout).textSelection(.enabled)
                    Button("Retry") { library.retry() }
                    Button("Add Library Folder…") { library.chooseRoot() }
                } else {
                    folderList("Artists", names: library.artists, counts: filteredAlbumCounts,
                               selected: library.artist, maxRows: folderRows) {
                        library.selectArtist($0)
                    }
                    .disabled(studio.isRenderingAlbum)
                    if library.artist != nil {
                        folderList("Albums", names: visibleAlbums, counts: library.songCounts,
                                   selected: library.album, maxRows: folderRows) {
                            library.selectAlbum($0)
                        }
                        .disabled(studio.isRenderingAlbum)
                    }
                    if library.album != nil && library.sources != nil {
                        songList
                    }
                }
            } else {
                Text("Choose the local or mounted folder that contains your artist folders.")
                    .foregroundStyle(.secondary)
                Button("Add Library Folder…") { library.chooseRoot() }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { library.start() }
        .sheet(item: $songImport) { SongImportSheet(draft: $0, library: library) }
        .onReceive(NotificationCenter.default.publisher(for: .nativeAddSongs)) { event in
            addSongs(event.object as? [URL])
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await library.refreshIndex() }
        }
        .onChange(of: studio.finalizationID) { _ in
            Task {
                await library.refreshIndex()
                await library.loadAssets(for: library.selectedAlbum)
            }
        }
        .task(id: library.selectedAlbum) {
            let album = library.selectedAlbum
            loadPendingTrack()
            await library.loadAssets(for: album)
        }
        .onChange(of: studio.canChooseSource) { ready in
            if ready { loadPendingTrack() }
        }
    }

    private func loadPendingTrack() {
        guard let album = library.selectedAlbum, studio.canChooseSource, let track = library.takeRestoredTrack()
        else { return }
        studio.openLibraryTrack(track, in: album)
        library.remember(track: track.name)
    }

    private func folderList(
        _ title: String, names: [String], counts: [String: Int], selected: String?,
        maxRows: Int, choose: @escaping (String) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider()
            Text(title).font(.headline)
            if names.isEmpty && !library.loading {
                Text("No \(title.lowercased()) found.").foregroundStyle(.secondary)
            }
            if !names.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(names, id: \.self) { name in
                            row(name, selected: selected == name, count: counts[name]) { choose(name) }
                        }
                    }
                }
                .frame(height: names.count > maxRows ? CGFloat(maxRows) * 30 + 15 : CGFloat(names.count) * 30 - 1)
                .scrollIndicators(.visible)
                .accessibilityLabel(title)
            }
        }
    }

    private var songList: some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider()
            Text("Songs").font(.headline)
            if let moves = library.assets?.layout, !moves.isEmpty {
                DisclosureGroup("Folder layout preview") {
                    ForEach(moves) { move in
                        Text(move.source.map { "\($0) → \(move.target)" } ?? "Create \(move.target)")
                            .lineLimit(2)
                    }
                }
                .font(.caption)
            }
            if library.tracks.isEmpty {
                Text("No WAVs in this source stage.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(library.tracks) { track in
                            let selected = studio.source?.standardizedFileURL == track.url.standardizedFileURL
                            row(track.name, selected: selected, delivered: library.assets?.processed?[track.name]) {
                                guard let album = library.selectedAlbum else { return }
                                studio.openLibraryTrack(track, in: album)
                                library.remember(track: track.name)
                            }
                            .disabled(!studio.canBrowseSongs(in: library.selectedAlbum) || library.loading)
                        }
                    }
                }
                .accessibilityLabel("Songs")
            }
        }
    }

    private func row(
        _ name: String, selected: Bool, count: Int? = nil, delivered: Bool? = nil, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(name).lineLimit(1)
                if let count {
                    Text("(\(count))")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .fixedSize()
                }
                Spacer(minLength: 4)
                if let delivered {
                    Image(systemName: delivered ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(delivered ? Color.green : Color.secondary)
                        .accessibilityLabel(delivered ? "Processed" : "To process")
                }
                if selected {
                    Image(systemName: "checkmark").accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 29)
            .background(selected ? Color.accentColor.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

@MainActor
struct NativeLibrarySettings: View {
    @ObservedObject var library: NativeLibrary

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Library Locations").font(.headline)
            Text("Add local folders or shares mounted in Finder.")
                .foregroundStyle(.secondary)
            HStack {
                Button("Add Library Folder…") { library.chooseRoot() }
                Button("Check Availability") { library.checkAvailability() }
                    .disabled(library.roots.isEmpty)
            }
            if library.roots.isEmpty {
                Text("No library locations selected.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(library.roots, id: \.path) { location in
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(location.path).textSelection(.enabled).lineLimit(2)
                                    Text((library.availability[location.path] ?? .unknown).rawValue)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if library.root == location {
                                    Text("Current").foregroundStyle(.secondary)
                                } else {
                                    Button("Select") { library.selectRoot(location) }
                                }
                                Button("Forget") { library.forgetRoot(location) }
                            }
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 255)
            }
        }
        .padding(24)
        .frame(width: 560, alignment: .leading)
    }
}
