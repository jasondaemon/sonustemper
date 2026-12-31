import SwiftUI

@MainActor
struct NoiseControls: View {
    @Binding var processing: StudioProcessing
    @ObservedObject var model: StudioModel
    let catalog: StudioCatalog?
    let manual: Bool
    let showSpectrum: Bool
    @State private var draft = StudioProcessing.Noise()
    @State private var editing: String?
    @State private var editorOpen = false
    @State private var focusedTime: ClosedRange<Double>?
    @State private var showAdvanced = false
    @State private var preset = ""

    private var canRun: Bool { model.source != nil && model.busy == nil }
    private var activeCount: Int { processing.noiseSelections.filter(\.enabled).count }
    private var canSaveDraft: Bool {
        canRun && validDraft && (editing != nil || processing.noiseSelections.count < 24)
    }
    private var validDraft: Bool {
        (20...20_000).contains(draft.low) && (20...20_000).contains(draft.high) && draft.high > draft.low &&
            (draft.scope == .global ? draft.method != .profile :
                (draft.start >= 0 && draft.end - draft.start >= 0.01 &&
                 draft.end <= min(36_000, model.sourceDuration + 0.001)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            if manual {
                Text("Drag a box to select a time and frequency range. Use Detail to refine it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Button("Analyze full song") { model.analyze() }
                    .disabled(!canRun)
            }
            if showSpectrum, let source = model.source, model.sourceDuration > 0 {
                NoiseSpectrum(
                    source: source, duration: model.sourceDuration, playback: model.playback,
                    sourceOffset: model.sourcePlayhead - model.time,
                    findings: manual ? [] : model.findings ?? [],
                    allowsSelection: manual,
                    selections: processing.noiseSelections, selectionsEnabled: processing.noiseEnabled,
                    editing: editing, draft: editorOpen && validDraft ?
                        NoiseBox.from(draft, duration: model.sourceDuration) : nil,
                    focusedTime: focusedTime, passage: model.passage, chooseBox: chooseSpectrum,
                    scrub: { time in
                        if model.side == .original { model.seek(to: time) } else { model.locateSource(at: time) }
                    }
                )
                .id(source)
            }
            if manual {
                selectionWorkbench
                if let title = model.auditionTitle, isNoiseAudition(title),
                   title != "Draft noise comparison" || draft.scope == .global {
                    auditionControls
                }
            }
        }
        .onChange(of: model.source) { _ in closeDraft() }
        .onChange(of: processing.noiseSelections) { _ in stopNoiseAudition() }
        .onChange(of: processing.noiseEnabled) { _ in stopNoiseAudition() }
        .onChange(of: draft) { _ in
            if model.auditionTitle == "Draft noise comparison" || preparingNoiseTitle == "Draft noise comparison…" {
                model.endAudition()
            }
        }
    }

    private var selectionWorkbench: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) {
                if editorOpen {
                    draftEditor.frame(minWidth: 380, idealWidth: 440, maxWidth: .infinity, alignment: .leading)
                }
                savedSelections.frame(minWidth: 300, idealWidth: 340, maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 10) {
                if editorOpen { draftEditor }
                savedSelections
            }
        }
    }

    private var savedSelections: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Ordered selections").font(.headline)
                Spacer(minLength: 8)
                Button("New Selection") { openDraft() }
                    .disabled(model.source == nil || processing.noiseSelections.count >= 24)
            }
            if processing.noiseSelections.isEmpty {
                Text("No saved selections.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(processing.noiseSelections) { item in
                    if let index = processing.noiseSelections.firstIndex(where: { $0.id == item.id }) {
                        noiseRow(index)
                    }
                }
                Text("Enabled selections run in order. Overlapping cuts stack.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Hear Filtered Track") {
                    model.audition("noise-filtered", title: "Filtered track", processing: processing, autoplay: true)
                }
                .disabled(!canRun || !processing.noiseEnabled || activeCount == 0)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioVisualStyle.panel, in: RoundedRectangle(cornerRadius: 8))
    }

    private var draftEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(editing == nil ? "New selection" : "Edit selection").font(.headline)
            HStack {
                Slider(value: $draft.depth, in: 0...30, step: 0.5) {
                    Text("Reduction")
                }
                Text("\(draft.depth, specifier: "%.1f") dB")
                    .monospacedDigit()
                    .frame(minWidth: 52, alignment: .trailing)
            }
            .frame(maxWidth: 360)
            if draft.scope == .selection {
                passageActions
            }
            VStack(alignment: .leading, spacing: 5) {
                Picker("Scope", selection: $draft.scope) {
                    Text("Time range").tag(StudioProcessing.Noise.Scope.selection)
                    Text("Whole song").tag(StudioProcessing.Noise.Scope.global)
                        .disabled(draft.method == .profile)
                }
                .pickerStyle(.segmented)
                Picker("Method", selection: $draft.method) {
                    Text("Spectral").tag(StudioProcessing.Noise.Method.spectral)
                    Text("Learn noise profile").tag(StudioProcessing.Noise.Method.profile)
                    Text("Legacy filters").tag(StudioProcessing.Noise.Method.legacy)
                }
                .onChange(of: draft.method) { if $0 == .profile { draft.scope = .selection } }
            }
            if draft.method == .profile {
                Text("Choose a 0.3–10 second sample containing only unwanted sound to find similar fuzz.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if draft.scope == .selection {
                HStack {
                    numeric("Start (s)", value: $draft.start, range: 0...36_000)
                    numeric("End (s)", value: $draft.end, range: 0...36_000)
                }
                HStack {
                    Button("Use Waveform Passage") {
                        if let range = model.passage {
                            draft.start = range.lowerBound
                            draft.end = range.upperBound
                        }
                    }
                    .disabled(model.passage == nil)
                    Button("Move Earlier") { shiftDraft(by: -0.05) }
                        .disabled(draft.start <= 0)
                    Button("Move Later") { shiftDraft(by: 0.05) }
                        .disabled(draft.end >= model.sourceDuration)
                }
            }
            HStack {
                numeric("Low (Hz)", value: $draft.low, range: 20...20_000)
                numeric("High (Hz)", value: $draft.high, range: 20...20_000)
            }
            if draft.method == .legacy {
                DisclosureGroup("Advanced filters", isExpanded: $showAdvanced) {
                    HStack {
                        numeric("Denoise strength", value: $draft.strength, range: 0...1)
                        numeric("High-pass (Hz)", value: $draft.highPass, range: 0...20_000)
                        numeric("Low-pass (Hz)", value: $draft.lowPass, range: 0...20_000)
                    }
                    Text("Denoise and high- and low-pass filters affect more than the selected band.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let presets = catalog?.noisePresets, !presets.isEmpty {
                        Picker("Noise preset", selection: $preset) {
                            Text("Manual").tag("")
                            ForEach(presets) { item in Text(item.title).tag(item.id) }
                        }
                        .onChange(of: preset) { id in
                            guard let item = presets.first(where: { $0.id == id }) else { return }
                            applyPreset(item)
                        }
                    }
                }
            }
            if let matches = model.noiseMatches, !matches.isEmpty {
                Menu("Use matched passage") {
                    ForEach(matches.filter { $0.low != nil && $0.high != nil }) { match in
                        Button("\(match.start, specifier: "%.2f")–\(match.end, specifier: "%.2f") s") {
                            useNoiseMatch(match)
                        }
                    }
                }
                .disabled(processing.noiseSelections.count >= 24)
            } else if model.noiseMatches?.isEmpty == true {
                Text("No similar passages found.").font(.caption).foregroundStyle(.secondary)
            }
            if !validDraft {
                Text("Enter ordered time and frequency bounds within the song and 20 Hz–20 kHz.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if draft.method == .profile {
                Button("Find Similar Fuzz") {
                    model.selectPassage(from: draft.start, to: draft.end)
                    model.analyze(findSimilarNoise: true)
                }
                .disabled(!canRun || !validNoiseSample)
            }
            if draft.scope == .global {
                Button("Compare Whole Song") { auditionDraft() }
                    .disabled(!canSaveDraft)
            }
            HStack {
                Button("Cancel") {
                    stopNoiseAudition()
                    closeDraft()
                }
                if model.auditionTitle == "Draft noise comparison" {
                    Button("Exit Preview") { model.endAudition() }
                }
                Button("Save Reduction") { saveDraft() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSaveDraft)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioVisualStyle.panel, in: RoundedRectangle(cornerRadius: 8))
    }

    private var passageActions: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                passageButton("Original", side: .before)
                passageButton("Solo Band", side: .preview)
                passageButton("Filtered", side: .after)
            }
            if model.auditionTitle == "Draft noise comparison", model.isPlaying {
                Button("Pause Preview") { model.togglePlayback() }
            }
            if draft.end - draft.start > 12 {
                Text("Preview plays the first 12 seconds. Saving applies reduction to the entire selection.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func passageButton(_ title: String, side: PlaybackSide) -> some View {
        Button("Play \(title)") {
            if model.auditionTitle == "Draft noise comparison", model.availablePlaybackSides.contains(side) {
                if model.isPlaying { model.togglePlayback() }
                model.select(side)
                model.seek(to: 0)
                model.togglePlayback()
            } else {
                auditionDraft(side: side)
            }
        }
        .disabled(!canSaveDraft)
        .help(side == .preview ? "Hear only the selected frequency band during this passage." :
              side == .after ? "Hear this passage with the reduction applied." : "Hear this passage before reduction.")
    }

    private var validNoiseSample: Bool {
        validDraft && (0.3...10).contains(draft.end - draft.start)
    }

    private var preparingNoiseTitle: String? {
        guard let busy = model.busy, busy.hasPrefix("Preparing ") else { return nil }
        return String(busy.dropFirst("Preparing ".count))
    }

    private func isNoiseAudition(_ title: String) -> Bool {
        ["Noise comparison", "Draft noise comparison", "Solo noise", "Filtered track"]
            .contains(where: { title.hasPrefix($0) })
    }

    private func stopNoiseAudition() {
        if model.auditionTitle.map(isNoiseAudition) == true || preparingNoiseTitle.map(isNoiseAudition) == true {
            model.endAudition()
        }
    }

    private var auditionControls: some View {
        let sides = model.availablePlaybackSides.filter { [.before, .after, .removed].contains($0) }
        return ViewThatFits(in: .horizontal) {
            HStack {
                auditionSource(sides)
                auditionTransport(sides)
            }
            VStack(alignment: .leading, spacing: 6) {
                auditionSource(sides)
                auditionTransport(sides)
            }
        }
    }

    @ViewBuilder
    private func auditionSource(_ sides: [PlaybackSide]) -> some View {
        if !sides.isEmpty {
            Picker("Noise comparison", selection: Binding(get: { model.side }, set: { model.select($0) })) {
                ForEach(sides, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
        } else if let title = model.auditionTitle {
            Text(title).font(.caption)
        }
    }

    private func auditionTransport(_ sides: [PlaybackSide]) -> some View {
        HStack {
            Button(model.isPlaying ? "Pause Audition" : "Play Audition") {
                if !model.isPlaying && !sides.contains(model.side) && model.side != .preview {
                    model.select(sides.contains(.after) ? .after : .preview)
                }
                model.togglePlayback()
            }
            Button("Exit Noise Audition") { model.endAudition() }
        }
    }

    private func numeric(_ caption: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(caption).font(.caption)
            TextField(caption, value: Binding(
                get: { value.wrappedValue },
                set: { if $0.isFinite { value.wrappedValue = min(range.upperBound, max(range.lowerBound, $0)) } }
            ), format: .number.precision(.fractionLength(0...2)))
            .labelsHidden()
        }
    }

    private func noiseRow(_ index: Int) -> some View {
        let item = processing.noiseSelections[index]
        return VStack(alignment: .leading, spacing: 4) {
            Toggle("\(index + 1). \(item.low, specifier: "%.0f")–\(item.high, specifier: "%.0f") Hz",
                   isOn: Binding(get: { item.enabled }, set: { enabled in
                    guard let current = processing.noiseSelections.firstIndex(where: { $0.id == item.id }) else { return }
                    processing.noiseSelections[current].enabled = enabled
                    if enabled { processing.noiseEnabled = true }
                }))
                .accessibilityHint("Turn off to bypass this selection.")
            Text((item.scope == .global ? "Whole song" : String(format: "%.2f–%.2f s", item.start, item.end)) +
                 String(format: " · %.1f dB cut", item.depth))
                .font(.caption)
                .foregroundStyle(.secondary)
            noiseRowActions(index, item: item)
        }
    }

    private func noiseRowActions(_ index: Int, item: StudioProcessing.Noise) -> some View {
        HStack(spacing: 5) {
            Button("Edit") {
                editing = item.id
                draft = item
                editorOpen = true
                preset = ""
                focusPassage(for: item)
            }
            .accessibilityLabel("Edit selection \(index + 1)")
            Button("Compare") {
                model.audition("noise", title: "Noise comparison", processing: processing, ids: [item.id])
            }
            .disabled(!canRun || !item.enabled)
            .accessibilityLabel("Compare selection \(index + 1)")
            .help("Prepare Before, After and Removed playback for this selection.")
            Button {
                processing.noiseSelections.swapAt(index, index - 1)
            } label: { Image(systemName: "arrow.up") }
                .disabled(index == 0)
                .accessibilityLabel("Move selection \(index + 1) earlier")
            Button {
                processing.noiseSelections.swapAt(index, index + 1)
            } label: { Image(systemName: "arrow.down") }
                .disabled(index == processing.noiseSelections.count - 1)
                .accessibilityLabel("Move selection \(index + 1) later")
            Button("Solo") {
                model.audition("noise-solo", title: "Solo noise", processing: processing, ids: [item.id], autoplay: true)
            }
            .disabled(!canRun || !item.enabled)
            .accessibilityLabel("Solo frequency band for selection \(index + 1)")
            Button("Remove", role: .destructive) {
                processing.noiseSelections.remove(at: index)
                if editing == item.id { closeDraft() }
            }
            .accessibilityLabel("Remove selection \(index + 1)")
        }
        .controlSize(.small)
    }

    private func closeDraft() {
        editorOpen = false
        editing = nil
        preset = ""
        focusedTime = nil
    }

    private func openDraft() {
        closeDraft()
        draft = StudioProcessing.Noise()
        let duration = min(36_000, model.sourceDuration)
        if let range = model.passage {
            draft.start = min(duration, range.lowerBound)
            draft.end = min(duration, range.upperBound)
        } else {
            draft.start = max(0, min(model.sourcePlayhead, duration - 1))
            draft.end = min(duration, draft.start + 1)
        }
        editorOpen = true
    }

    private func useNoiseMatch(_ match: StudioFinding) {
        guard let low = match.low, let high = match.high else { return }
        openDraft()
        draft.start = match.start
        draft.end = match.end
        draft.low = low
        draft.high = high
        draft.depth = match.amount ?? draft.depth
        draft.method = match.method ?? .spectral
        draft.label = match.kind == "quiet_fuzz" || match.kind == "narrow_tone" ? match.kind : nil
        focusPassage(for: draft)
    }

    private func focusPassage(for item: StudioProcessing.Noise) {
        guard item.scope == .selection, item.end > item.start else { return }
        focusedTime = item.start...item.end
        model.selectPassage(from: item.start, to: item.end)
        model.locateSource(at: item.start)
    }

    private func saveDraft() {
        if let editing, let index = processing.noiseSelections.firstIndex(where: { $0.id == editing }) {
            var updated = draft
            updated.enabled = processing.noiseSelections[index].enabled
            processing.noiseSelections[index] = updated
            if updated.enabled { processing.noiseEnabled = true }
        } else {
            processing.noiseSelections.append(draft)
            processing.noiseEnabled = true
        }
        closeDraft()
    }

    private func auditionDraft(side: PlaybackSide? = nil) {
        var candidate = processing
        var enabled = draft
        enabled.enabled = true
        if let index = candidate.noiseSelections.firstIndex(where: { $0.id == draft.id }) {
            candidate.noiseSelections[index] = enabled
        } else {
            candidate.noiseSelections.append(enabled)
        }
        candidate.noiseEnabled = true
        model.audition(side == nil ? "noise" : "noise-passage", title: "Draft noise comparison",
                       processing: candidate, ids: [draft.id], autoplay: side != nil, initialSide: side)
    }

    private func chooseSpectrum(_ box: NoiseBox) {
        if !editorOpen {
            guard processing.noiseSelections.count < 24 else { return }
            openDraft()
        }
        draft.scope = .selection
        draft.start = box.time.lowerBound
        draft.end = box.time.upperBound
        draft.low = box.frequency.lowerBound
        draft.high = box.frequency.upperBound
        model.selectPassage(from: draft.start, to: draft.end)
    }

    private func shiftDraft(by offset: Double) {
        guard validDraft else { return }
        let available = min(model.sourceDuration - draft.end, max(-draft.start, offset))
        draft.start += available
        draft.end += available
        model.selectPassage(from: draft.start, to: draft.end)
    }

    private func applyPreset(_ preset: StudioCatalog.NoisePreset) {
        let values = preset.noise
        if let low = values.f_low { draft.low = low }
        if let high = values.f_high { draft.high = high }
        if let depth = values.band_depth_db { draft.depth = depth }
        if let amount = values.afftdn_strength { draft.strength = amount }
        if let highPass = values.hp_hz { draft.highPass = highPass }
        if let lowPass = values.lp_hz { draft.lowPass = lowPass }
        draft.method = .legacy
    }
}
