import AppKit
import CryptoKit
import SwiftUI

@MainActor
struct CleanupControls: View {
    private enum QueueScope: String, CaseIterable {
        case all = "All"
        case review = "To review"
        case applied = "Applied"
    }

    private enum FindingStatus: String {
        case pending = "To review"
        case skipped = "Skipped"
        case warning = "Warning"
        case applied = "Applied"
        case bypassed = "Bypassed"
    }

    private enum QueueID: Hashable {
        case finding(String), repair(String), noise(String)
    }

    private struct QueueItem: Identifiable {
        let id: QueueID
        let kind: String
        let start: Double
        let end: Double?
        var findings: [StudioFinding] = []
        var repair: StudioProcessing.Repair?
        var noise: StudioProcessing.Noise?
    }

    @Binding var processing: StudioProcessing
    @ObservedObject var model: StudioModel
    let manual: Bool
    @State private var kind = StudioProcessing.Repair.Kind.rumble
    @State private var skipped: Set<String> = []
    @State private var suggestedCut = 2.0
    @State private var lastApplied: Set<String> = []
    @State private var enableModernCleanup = false
    @State private var customRepairExpanded = false
    @State private var manualToolsExpanded = false
    @State private var queueScope = QueueScope.all
    @State private var queueKind: String?
    @State private var selectedRow: QueueID?
    @FocusState private var focusedRow: QueueID?

    private var canRun: Bool { model.source != nil && model.busy == nil }

    private var skipStorageKey: String? {
        guard let source = model.source else { return nil }
        let value = "\(model.sessionAlbum?.url.path ?? "")\u{0}\(model.sessionAlbum?.stage.rawValue ?? "")\u{0}\(source.standardizedFileURL.path)"
        let id = SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        return "studioSkippedFindings.\(id)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if manual {
                Toggle("Apply low-end cleanup", isOn: Binding(get: { processing.cleanup }, set: { enabled in
                    processing.cleanup = enabled
                    if enabled { processing.cleanupEnabled = true }
                }))
                    .help("Applies a gentle low shelf before tone on raw input.")
            }
            if processing.cleanupVersion == 1 {
                HStack {
                    Text("Legacy cleanup order").font(.caption).foregroundStyle(.secondary)
                    Button("Use Repair Before EQ…") { enableModernCleanup = true }
                }
            }
            if !manual, !StudioLayoutExperiment.includes("noise") {
                Button("Analyze full song") { model.analyze() }
                    .disabled(!canRun)
            }
            if !manual {
                if let findings = model.findings {
                    if findings.isEmpty {
                        Text("No findings at these thresholds.").foregroundStyle(.secondary)
                    } else {
                        batchControls(findings)
                    }
                }
                let items = queueItems(model.findings ?? [])
                if !items.isEmpty {
                    findingQueue(items)
                }
            }
            if manual {
                manualSectionButton("Add a custom repair", expanded: $customRepairExpanded)
                if customRepairExpanded {
                    VStack(alignment: .leading, spacing: 8) {
                        passageControls
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                customRepairPicker
                                customRepairActions
                            }
                            VStack(alignment: .leading) {
                                customRepairPicker
                                customRepairActions
                            }
                        }
                    }
                }
                manualSectionButton("Manual Cleanup Tools", expanded: $manualToolsExpanded)
                if manualToolsExpanded {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 20) {
                            tonalCleanup.frame(minWidth: 280, maxWidth: 360, alignment: .leading)
                            voiceCleanup.fixedSize(horizontal: true, vertical: false)
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            tonalCleanup.frame(maxWidth: 360, alignment: .leading)
                            voiceCleanup
                        }
                    }
                    StereoTailControls(correction: tailBinding)
                }
            }
        }
        .task(id: skipStorageKey) {
            skipped = Set(skipStorageKey.flatMap { UserDefaults.standard.stringArray(forKey: $0) } ?? [])
            lastApplied = []
            queueScope = .all
            queueKind = nil
            selectedRow = nil
            focusedRow = nil
        }
        .confirmationDialog("Change cleanup order?", isPresented: $enableModernCleanup, titleVisibility: .visible) {
            Button("Use Repair Before EQ") {
                processing.cleanupVersion = 2
                processing.cleanupEnabled = true
                model.endAudition()
            }
        } message: {
            Text("Noise and enabled cleanup controls move before tone and stereo.")
        }
    }

    private func manualSectionButton(_ title: String, expanded: Binding<Bool>) -> some View {
        Button {
            expanded.wrappedValue.toggle()
        } label: {
            Label(title, systemImage: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded.wrappedValue ? "Expanded" : "Collapsed")
    }

    private var customRepairPicker: some View {
        Picker("Custom repair", selection: $kind) {
            ForEach(StudioProcessing.Repair.Kind.allCases, id: \.self) { type in
                Text(type.rawValue.capitalized).tag(type)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var customRepairActions: some View {
        HStack {
            Button("Add to passage") {
                if let passage = model.passage { addRepair(kind, start: passage.lowerBound, end: passage.upperBound) }
            }
            .disabled(model.passage == nil || !canRun)
            Button("Add to whole song") { addRepair(kind, start: 0, end: nil) }
                .disabled(!canRun)
        }
        .fixedSize()
    }

    private var tonalCleanup: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Tonal adjustments").font(.subheadline.bold())
            correction("Deglass", "ai_deglass")
            correction("Vocal smoothing", "ai_vocal_smooth")
            correction("Bass tightening", "ai_bass_tight")
            correction("Transient softening", "ai_transient_soften")
        }
    }

    private var voiceCleanup: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Voice filters").font(.subheadline.bold())
            VoiceEffectControls(controls: Binding(get: { processing.voiceControls }, set: { controls in
                processing.voiceControls = controls
                processing.cleanupEnabled = true
            }))
        }
    }

    private func queueItems(_ findings: [StudioFinding]) -> [QueueItem] {
        var items = processing.repairs.map { repair in
            QueueItem(id: .repair(repair.id), kind: repair.kind.rawValue, start: repair.start,
                      end: repair.end, repair: repair)
        }
        items += processing.noiseSelections.compactMap { noise -> QueueItem? in
            guard let label = noise.label else { return nil }
            return QueueItem(id: .noise(noise.id), kind: label, start: noise.scope == .global ? 0 : noise.start,
                             end: noise.scope == .global ? nil : noise.end, noise: noise)
        }
        let appliedCount = items.count
        for finding in findings {
            let applied = items.prefix(appliedCount)
            let match = applied.firstIndex { $0.repair?.id == suggestionID(for: finding) }
                ?? applied.firstIndex { item in
                    guard item.kind == finding.kind, item.start <= finding.start,
                          (item.end ?? .infinity) >= finding.end else { return false }
                    guard let noise = item.noise else { return true }
                    guard let low = finding.low, let high = finding.high else { return false }
                    return noise.low <= low && noise.high >= high
                }
            if let match {
                items[match].findings.append(finding)
            } else {
                items.append(QueueItem(id: .finding(finding.id), kind: finding.kind,
                                       start: finding.start, end: finding.end, findings: [finding]))
            }
        }
        return items.sorted { ($0.start, $0.kind) < ($1.start, $1.kind) }
    }

    private func queueStatus(_ item: QueueItem) -> FindingStatus {
        if let repair = item.repair {
            return processing.cleanupEnabled && repair.enabled && repair.amount > 0 ? .applied : .bypassed
        }
        if let noise = item.noise {
            return processing.noiseEnabled && noise.enabled && noise.depth > 0 ? .applied : .bypassed
        }
        if let finding = item.findings.first, skipped.contains(finding.id) { return .skipped }
        return item.kind == "peak" ? .warning : .pending
    }

    private func findingQueue(_ items: [QueueItem]) -> some View {
        let kinds = Set(items.map(\.kind)).sorted()
        let pending = items.filter { [.pending, .warning].contains(queueStatus($0)) }
        let applied = items.filter { [.applied, .bypassed].contains(queueStatus($0)) }
        let scoped = queueScope == .review ? pending : queueScope == .applied ? applied : items
        let visible = scoped.filter { queueKind == nil || $0.kind == queueKind }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("Finding status", selection: $queueScope) {
                    Text("All (\(items.count))").tag(QueueScope.all)
                    Text("To review (\(pending.count))").tag(QueueScope.review)
                    Text("Applied (\(applied.count))").tag(QueueScope.applied)
                }
                .pickerStyle(.segmented)
                Picker("Type", selection: $queueKind) {
                    Text("All types").tag(Optional<String>.none)
                    ForEach(kinds, id: \.self) { kind in
                        Text(findingTitle(kind)).tag(Optional(kind))
                    }
                }
                .fixedSize()
            }
            if visible.isEmpty {
                Text("No cleanup items in this view.").foregroundStyle(.secondary)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(visible) { item in
                                queueRow(item) { direction in
                                    guard direction == .up || direction == .down,
                                          let index = visible.firstIndex(where: { $0.id == item.id }) else { return }
                                    let next = index + (direction == .up ? -1 : 1)
                                    guard visible.indices.contains(next) else { return }
                                    let nextID = visible[next].id
                                    selectedRow = nextID
                                    scroll.scrollTo(nextID)
                                    focusedRow = nextID
                                }
                                .id(item.id)
                            }
                        }
                    }
                }
                .frame(height: min(215, CGFloat(visible.count) * 28))
                .accessibilityLabel("Cleanup review list")
                if let selected = visible.first(where: { $0.id == selectedRow }) {
                    queueEditor(selected)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private func findingTitle(_ kind: String) -> String {
        switch kind {
        case "rumble": return "Low end"
        case "quiet_fuzz": return "Quiet-gap fuzz"
        case "narrow_tone": return "Narrow tone"
        default: return kind.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    private func batchControls(_ findings: [StudioFinding]) -> some View {
        let pending = proposals(from: findings)
        let applied = processing.repairs.filter { $0.enabled && $0.id.hasPrefix("finding-") }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Stepper(value: $suggestedCut, in: 0.5...6, step: 0.5) {
                    Text("Suggested cut: \(suggestedCut, specifier: "%.1f") dB")
                }
                Button("Apply all EQ (\(pending.count))") { apply(pending) }
                    .disabled(!canRun || pending.isEmpty || processing.cleanupVersion == 1)
                if !lastApplied.isEmpty {
                    Button("Undo Last Apply") {
                        processing.repairs.removeAll { lastApplied.contains($0.id) }
                        lastApplied = []
                        model.endAudition()
                    }
                }
            }
            DisclosureGroup("Batch audition") {
                HStack {
                    Button("Preview Pending (\(pending.count))") {
                        var candidate = processing
                        candidate.repairs += pending
                        candidate.cleanupEnabled = true
                        model.audition("repair-batch", title: "Proposed repairs", processing: candidate, ids: pending.map(\.id))
                    }
                    .disabled(pending.isEmpty)
                    Button("Compare Applied (\(applied.count))") {
                        model.audition("repair-batch", title: "Applied suggestions", processing: processing, ids: applied.map(\.id))
                    }
                    .disabled(applied.isEmpty || !processing.cleanupEnabled)
                }
                .disabled(!canRun || processing.cleanupVersion == 1)
            }
        }
    }

    private var passageControls: some View {
        HStack {
            let limit = model.sourceDuration
            TextField("Range start (s)", value: Binding(
                get: { model.passage?.lowerBound ?? 0 },
                set: { value in
                    let end = model.passage?.upperBound ?? min(5, limit)
                    if value.isFinite, end >= 0.05 {
                        model.selectPassage(from: min(max(0, value), end - 0.05), to: end)
                    }
                }
            ), format: .number.precision(.fractionLength(2)))
            .frame(maxWidth: 95)
            TextField("Range end (s)", value: Binding(
                get: { model.passage?.upperBound ?? min(5, limit) },
                set: { value in
                    let start = model.passage?.lowerBound ?? 0
                    if value.isFinite, limit - start >= 0.05 {
                        model.selectPassage(from: start, to: min(limit, max(start + 0.05, value)))
                    }
                }
            ), format: .number.precision(.fractionLength(2)))
            .frame(maxWidth: 95)
            Toggle("Loop range", isOn: $model.loopsPassage).disabled(model.passage == nil)
            Button("Clear range") { model.clearPassage() }.disabled(model.passage == nil)
        }
        .disabled(!canRun)
    }

    private func queueRow(_ item: QueueItem, move: @escaping (MoveCommandDirection) -> Void) -> some View {
        let status = queueStatus(item)
        let isSelected = item.id == selectedRow
        return HStack(spacing: 8) {
            Button {
                selectedRow = isSelected ? nil : item.id
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isSelected ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .accessibilityHidden(true)
                    if let end = item.end {
                        Text("\(item.start, specifier: "%.2f")–\(end, specifier: "%.2f") s")
                            .monospacedDigit()
                    } else {
                        Text("Whole song")
                    }
                    Text(findingTitle(item.kind)).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(status.rawValue)
                        .foregroundStyle(status == .warning ? Color.orange : Color.secondary)
                }
                .font(.caption)
                .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focusedRow, equals: item.id)
            .onMoveCommand(perform: move)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityHint(isSelected ? "Collapse cleanup details" : "Open cleanup details")
            if item.repair != nil || item.noise != nil {
                Button("Remove", role: .destructive) { remove(item) }
                    .accessibilityLabel("Remove \(findingTitle(item.kind)) repair")
                    .disabled(!canRun)
            } else if status == .pending, let finding = item.findings.first {
                let tonal = StudioProcessing.Repair.Kind(rawValue: finding.kind) != nil
                if tonal || (finding.low != nil && finding.high != nil) {
                    Button("Apply") { applyFinding(finding) }
                        .accessibilityLabel("Apply \(findingTitle(finding.kind)) finding")
                        .disabled(!canRun || (tonal
                            ? proposals(from: [finding]).isEmpty || processing.cleanupVersion == 1
                            : processing.noiseSelections.count >= 24))
                }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 5)
        .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
    }

    private func queueEditor(_ item: QueueItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let finding = item.findings.first {
                    if let evidence = finding.evidence {
                        Text("Evidence \(evidence, specifier: "%.1f") dB").font(.caption)
                    }
                    if let frequency = finding.frequency {
                        Text("\(frequency, specifier: "%.0f") Hz").font(.caption)
                    }
                    if item.findings.count > 1 {
                        Text("\(item.findings.count) linked findings").font(.caption)
                    }
                }
                Spacer()
                Button("Locate") {
                    if let end = item.end { model.selectPassage(from: item.start, to: end) }
                    model.locateSource(at: item.start)
                }
                if item.repair == nil, item.noise == nil, let finding = item.findings.first {
                    Button(skipped.contains(finding.id) ? "Restore" : "Skip") {
                        if skipped.contains(finding.id) { skipped.remove(finding.id) } else { skipped.insert(finding.id) }
                        if let skipStorageKey { UserDefaults.standard.set(skipped.sorted(), forKey: skipStorageKey) }
                    }
                }
            }
            if let repair = item.repair {
                repairEditor(repair)
            }
        }
        .disabled(!canRun)
    }

    private func applyFinding(_ finding: StudioFinding) {
        if StudioProcessing.Repair.Kind(rawValue: finding.kind) != nil {
            let pending = proposals(from: [finding])
            guard processing.cleanupVersion != 1, let repair = pending.first else { return }
            apply(pending)
            selectedRow = .repair(repair.id)
        } else {
            guard processing.noiseSelections.count < 24, let low = finding.low, let high = finding.high else { return }
            var noise = StudioProcessing.Noise()
            noise.low = low
            noise.high = high
            noise.start = finding.start
            noise.end = finding.end
            noise.depth = finding.amount ?? 8
            noise.method = finding.method ?? .spectral
            noise.label = finding.kind == "quiet_fuzz" || finding.kind == "narrow_tone" ? finding.kind : nil
            processing.noiseSelections.append(noise)
            processing.noiseEnabled = true
            if noise.label != nil {
                selectedRow = .noise(noise.id)
            }
        }
        if queueScope == .review { queueScope = .all }
    }

    private func remove(_ item: QueueItem) {
        switch item.id {
        case .repair(let id):
            processing.repairs.removeAll { $0.id == id }
            lastApplied.remove(id)
        case .noise(let id):
            processing.noiseSelections.removeAll { $0.id == id }
        case .finding:
            return
        }
        model.endAudition()
        if selectedRow == item.id {
            selectedRow = item.findings.first.map { .finding($0.id) }
            if selectedRow != nil, queueScope == .applied { queueScope = .all }
        }
    }

    private func repairEditor(_ repair: StudioProcessing.Repair) -> some View {
        let binding = Binding(
            get: { processing.repairs.first { $0.id == repair.id } ?? repair },
            set: { value in
                guard let index = processing.repairs.firstIndex(where: { $0.id == repair.id }) else { return }
                processing.repairs[index] = value
            }
        )
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("Enable this repair", isOn: binding.enabled)
                Spacer()
                Button("Use passage") {
                    guard let passage = model.passage,
                          !overlaps(repair.kind, start: passage.lowerBound, end: passage.upperBound, excluding: repair.id)
                    else { return }
                    var updated = binding.wrappedValue
                    updated.start = passage.lowerBound
                    updated.end = passage.upperBound
                    binding.wrappedValue = updated
                }
                .disabled(model.passage == nil)
                Button("Compare") {
                    model.audition("repair", title: repair.kind.rawValue.capitalized, processing: processing, ids: [repair.id])
                }
                .disabled(!canRun || !repair.enabled)
            }
            HStack {
                Stepper(value: binding.frequency, in: 20...18_000, step: 10) {
                    Text("\(repair.frequency, specifier: "%.0f") Hz")
                }
                Stepper(value: binding.amount, in: 0...12, step: 0.5) {
                    Text("\(repair.amount, specifier: "%.1f") dB")
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func correction(_ label: String, _ key: String) -> some View {
        let binding = Binding(
            get: { processing.corrections[key] ?? .init(value: -2) },
            set: { value in
                processing.corrections[key] = value
                if value.enabled { processing.cleanupEnabled = true }
            }
        )
        return HStack {
            Toggle(label, isOn: binding.enabled)
            Slider(value: binding.value, in: -6...4, step: 0.1).accessibilityLabel(label + " amount")
                .disabled(!binding.wrappedValue.enabled)
            Text("\(binding.wrappedValue.value, specifier: "%.1f") dB").monospacedDigit()
        }
    }

    private var tailBinding: Binding<StudioProcessing.Correction> {
        Binding(
            get: { processing.corrections["ai_reverb_reduce"] ?? StereoTailControls.defaults },
            set: { value in
                processing.corrections["ai_reverb_reduce"] = value
                if value.enabled { processing.cleanupEnabled = true }
            }
        )
    }

    private func proposals(from findings: [StudioFinding]) -> [StudioProcessing.Repair] {
        var result: [StudioProcessing.Repair] = []
        for finding in findings where !skipped.contains(finding.id) {
            guard let kind = StudioProcessing.Repair.Kind(rawValue: finding.kind),
                  finding.start >= 0, finding.end <= 36_000, finding.end - finding.start >= 0.05,
                  processing.repairs.count + result.count < 128,
                  !overlaps(kind, start: finding.start, end: finding.end),
                  !result.contains(where: {
                      $0.kind == kind && $0.start < finding.end && finding.start < ($0.end ?? .infinity)
                  }) else { continue }
            var repair = StudioProcessing.Repair()
            repair.id = suggestionID(for: finding)
            repair.kind = kind
            repair.start = finding.start
            repair.end = finding.end
            repair.amount = suggestedCut
            repair.frequency = finding.frequency ?? frequency(for: kind)
            result.append(repair)
        }
        return result.sorted { ($0.kind.rawValue, $0.start) < ($1.kind.rawValue, $1.start) }
    }

    private func suggestionID(for finding: StudioFinding) -> String {
        "finding-\(finding.kind)-\(Int((finding.start * 1_000).rounded()))-\(Int((finding.end * 1_000).rounded()))"
    }

    private func apply(_ pending: [StudioProcessing.Repair]) {
        guard processing.cleanupVersion != 1, !pending.isEmpty else { return }
        processing.repairs += pending
        processing.cleanupEnabled = true
        lastApplied = Set(pending.map(\.id))
        model.endAudition()
    }

    private func frequency(for kind: StudioProcessing.Repair.Kind) -> Double {
        switch kind {
        case .rumble: return 55
        case .presence: return 3_500
        case .highs: return 9_500
        }
    }

    private func addRepair(_ kind: StudioProcessing.Repair.Kind, start: Double, end: Double?) {
        guard processing.cleanupVersion != 1, processing.repairs.count < 128,
              !overlaps(kind, start: start, end: end) else { return }
        var repair = StudioProcessing.Repair()
        repair.kind = kind
        repair.frequency = frequency(for: kind)
        repair.start = start
        repair.end = end
        processing.repairs.append(repair)
        processing.cleanupEnabled = true
        selectedRow = .repair(repair.id)
        if queueScope == .review { queueScope = .all }
        if queueKind != nil, queueKind != kind.rawValue { queueKind = nil }
    }

    private func overlaps(_ kind: StudioProcessing.Repair.Kind, start: Double, end: Double?, excluding: String? = nil) -> Bool {
        processing.repairs.contains {
            $0.kind == kind && $0.id != excluding && $0.start < (end ?? .infinity) && start < ($0.end ?? .infinity)
        }
    }
}

struct VoiceEffectControls: View {
    @Binding var controls: StudioProcessing.VoiceControls

    var body: some View {
        VStack(alignment: .leading) {
            Toggle("Bypass voice controls", isOn: $controls.bypass)
            voice("De-ess", effect: $controls.deesser, frequencyRange: 3_000...10_000, amountRange: -12...0)
            voice("Vocal smooth", effect: $controls.vocalSmooth, frequencyRange: nil, amountRange: -6...0)
            voice("De-harsh", effect: $controls.deharsh, frequencyRange: 1_500...6_000, amountRange: -6...0)
        }
    }

    private func voice(
        _ label: String, effect: Binding<StudioProcessing.VoiceEffect>,
        frequencyRange: ClosedRange<Double>?, amountRange: ClosedRange<Double>
    ) -> some View {
        HStack {
            Toggle(label, isOn: effect.enabled)
            if let frequencyRange {
                Stepper(value: Binding(
                    get: { effect.wrappedValue.frequency ?? frequencyRange.lowerBound },
                    set: { effect.wrappedValue.frequency = $0 }
                ), in: frequencyRange, step: 100) {
                    Text("\(effect.wrappedValue.frequency ?? frequencyRange.lowerBound, specifier: "%.0f") Hz")
                }
            }
            Stepper(value: Binding(
                get: { effect.wrappedValue.amount ?? -2 },
                set: { effect.wrappedValue.amount = $0 }
            ), in: amountRange, step: 0.5) {
                Text("\(effect.wrappedValue.amount ?? -2, specifier: "%.1f") dB")
            }
        }
        .disabled(controls.bypass)
    }
}

private struct StereoTailControls: View {
    @Binding var correction: StudioProcessing.Correction

    static let defaults = StudioProcessing.Correction(options: [
        "enable_side_reduction": 1, "side_reduction_pct": 25,
        "enable_mid_suppress": 1, "mid_suppress_db": -2,
        "enable_tail_gate": 0, "gate_threshold_db": -38, "gate_ratio": 2.5,
        "enable_low_cut": 0, "low_cut_hz": 120,
        "enable_high_cut": 0, "high_cut_hz": 9_500,
    ])

    var body: some View {
        DisclosureGroup("Stereo & tail shaping") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Enable tail shaping", isOn: $correction.enabled)
                VStack(alignment: .leading, spacing: 6) {
                    option("Side reduction", flag: "enable_side_reduction", key: "side_reduction_pct",
                           range: 0...40, step: 1, unit: "%")
                    option("Mid suppression", flag: "enable_mid_suppress", key: "mid_suppress_db",
                           range: -6...0, step: 0.1, unit: "dB")
                    option("Tail gate threshold", flag: "enable_tail_gate", key: "gate_threshold_db",
                           range: -55 ... -25, step: 1, unit: "dB")
                    Stepper(value: number("gate_ratio"), in: 1.5...4, step: 0.1) {
                        Text("Gate ratio: \(number("gate_ratio").wrappedValue, specifier: "%.1f")")
                    }
                    .disabled(!enabled("enable_tail_gate").wrappedValue)
                    option("Low cut", flag: "enable_low_cut", key: "low_cut_hz", range: 60...220, step: 1, unit: "Hz")
                    option("High cut", flag: "enable_high_cut", key: "high_cut_hz",
                           range: 6_000...14_000, step: 100, unit: "Hz")
                }
                .disabled(!correction.enabled)
            }
            .padding(.top, 6)
        }
    }

    private func option(
        _ title: String, flag: String, key: String, range: ClosedRange<Double>, step: Double, unit: String
    ) -> some View {
        HStack {
            Toggle(title, isOn: enabled(flag))
            Slider(value: number(key), in: range, step: step)
                .accessibilityLabel(title)
                .disabled(!enabled(flag).wrappedValue)
            Text("\(number(key).wrappedValue, specifier: step < 1 ? "%.1f" : "%.0f") \(unit)")
                .monospacedDigit()
        }
    }

    private func enabled(_ flag: String) -> Binding<Bool> {
        Binding(
            get: { (correction.options[flag] ?? Self.defaults.options[flag] ?? 0) != 0 },
            set: { value in
                if correction.options.isEmpty { correction.options = Self.defaults.options }
                correction.options[flag] = value ? 1 : 0
            }
        )
    }

    private func number(_ key: String) -> Binding<Double> {
        Binding(
            get: { correction.options[key] ?? Self.defaults.options[key] ?? 0 },
            set: { value in
                if correction.options.isEmpty { correction.options = Self.defaults.options }
                correction.options[key] = value
            }
        )
    }
}
