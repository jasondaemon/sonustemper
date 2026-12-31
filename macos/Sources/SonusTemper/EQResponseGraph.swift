import AppKit
import Combine
import Foundation
import SwiftUI

struct EQResponseEditor<PresetControls: View>: View {
    @Binding private var committedSettings: StudioProcessing
    let catalog: StudioCatalog?
    let playback: StudioPlaybackTelemetry
    private let repairOffset: Double
    private let presetControls: PresetControls
    private let previewDrag: (StudioProcessing?) -> Void

    init(settings: Binding<StudioProcessing>, catalog: StudioCatalog?, playback: StudioPlaybackTelemetry,
         repairOffset: Double = 0,
         @ViewBuilder presetControls: () -> PresetControls, previewDrag: @escaping (StudioProcessing?) -> Void) {
        _committedSettings = settings
        self.catalog = catalog
        self.playback = playback
        self.repairOffset = repairOffset
        self.presetControls = presetControls()
        self.previewDrag = previewDrag
    }

    private enum BandLocation: Hashable {
        case voicing(Int)
        case manual(Int)

        var color: Color {
            let index: Int
            switch self {
            case .voicing(let offset), .manual(let offset): index = offset
            }
            return StudioVisualStyle.bandColors[index % StudioVisualStyle.bandColors.count]
        }
    }

    private struct Handle: Identifiable {
        let id: BandLocation
        let title: String
        let band: StudioProcessing.Band
        let scale: Double

        var plottedGain: Double { band.hasGraphGain ? band.gain * scale : 0 }

        func center(in plot: EQPlot) -> CGPoint {
            CGPoint(x: plot.x(band.frequency), y: plot.y(plottedGain))
        }
    }

    private struct DragOrigin {
        let band: BandLocation
        let center: CGPoint
        let frequency: Double
        let gain: Double
    }

    @Namespace private var graphCoordinates
    @State private var selected: BandLocation?
    @State private var hovered: BandLocation?
    private final class DragPreview: ObservableObject {
        @Published var settings: StudioProcessing?
        var curveSettings: StudioProcessing?
        var lastCurveTime: TimeInterval = 0
        var origin: DragOrigin?
        var lastPreviewTime: TimeInterval = 0
    }

    private struct DragPlot<Content: View>: View {
        @ObservedObject var preview: DragPreview
        @ViewBuilder let content: (StudioProcessing?) -> Content

        var body: some View { content(preview.settings) }
    }

    @State private var dragPreview = DragPreview()
    @GestureState private var dragging = false
    @FocusState private var focused: BandLocation?

    private var settings: StudioProcessing {
        get { committedSettings }
        nonmutating set { committedSettings = newValue }
    }

    private let types = ["highpass", "lowshelf", "peaking", "highshelf", "lowpass", "notch", "bandpass"]

    var body: some View {
        EQEditorLayout(forceCompact: StudioLayoutExperiment.compactEQ) {
            graph
            bandList
            bandInspector
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: dragging) { active in
            if !active { cancelDrag() }
        }
        .onChange(of: committedSettings) { _ in cancelDrag() }
        .onDisappear { cancelDrag() }
    }

    private var graph: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("EQ response").font(.headline)
                Spacer()
                Toggle("Preset", isOn: Binding(get: { settings.bands == nil && settings.voicingEnabled }, set: { if $0 { chooseCustom(false) } }))
                Toggle("Custom EQ", isOn: Binding(get: { settings.bands != nil && settings.voicingEnabled }, set: { if $0 { chooseCustom(true) } }))
            }
            GeometryReader { geometry in
                let plot = EQPlot(size: geometry.size, gainLimit: 24 * max(1, voicingScale))
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in plot.drawGrid(in: context) }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    EQSpectrumCanvas(playback: playback)
                        .equatable()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    DragPlot(preview: dragPreview) { draft in
                        let processing = draft ?? settings
                        let curve = dragPreview.curveSettings ?? settings
                        ZStack(alignment: .topLeading) {
                            EQResponseCurves(playback: playback, plot: plot,
                                             bands: curve.effectiveEQ(presetBands: presetBands),
                                             repairs: curve.cleanupEnabled ? curve.repairs : [],
                                             repairOffset: repairOffset)
                                .equatable()
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                            ForEach(handles(for: processing)) { handle in
                                bandHandle(handle, plot: plot)
                            }
                        }
                    }
                }
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .coordinateSpace(name: graphCoordinates)
            }
            .frame(height: 248)
            HStack {
                Text("20 Hz")
                Spacer()
                Text("200 Hz")
                Spacer()
                Text("2 kHz")
                Spacer()
                Text("20 kHz")
            }
            .font(.caption2).foregroundStyle(.secondary)
            .padding(.horizontal, EQPlot.inset)
        }
    }

    private func chooseCustom(_ enabled: Bool) {
        var updated = settings
        updated.bands = enabled ? voicingBands : nil
        updated.voicingEnabled = true
        if enabled { updated.eqBypass = false }
        settings = updated
        selected = enabled && !voicingBands.isEmpty ? .voicing(0) : nil
    }

    private var presetBands: [StudioProcessing.Band] {
        catalog?.presets.first {
            $0.id == settings.preset || $0.id == "album-v1/\(settings.preset)"
        }?.chain?.eq?.compactMap(\.studioBand) ?? []
    }

    private var voicingBands: [StudioProcessing.Band] {
        settings.bands ?? (presetBands.isEmpty ? Self.defaultBands : presetBands)
    }

    private var voicingScale: Double { settings.toneScale }

    private var handles: [Handle] { handles(for: settings) }

    private func handles(for processing: StudioProcessing) -> [Handle] {
        let voicingBands = processing.bands ?? (presetBands.isEmpty ? Self.defaultBands : presetBands)
        let voicing = voicingBands.enumerated().map { index, band in
            Handle(id: .voicing(index), title: "Tone band \(index + 1)", band: band, scale: processing.toneScale)
        }
        let manual = processing.manualBands.enumerated().map { index, band in
            Handle(id: .manual(index), title: "Manual band \(index + 1)", band: band, scale: 1)
        }
        return voicing + manual
    }

    private func bandHandle(_ handle: Handle, plot: EQPlot) -> some View {
        let isSelected = selected == handle.id
        let center = handle.center(in: plot)
        let color = handle.id.color
        let highlighted = isSelected || hovered == handle.id || focused == handle.id
        let active = dragPreview.origin?.band == handle.id
        return Button {
            selected = handle.id
        } label: {
            ZStack {
                if highlighted {
                    Circle()
                        .strokeBorder(active || isSelected ? StudioVisualStyle.selection : color, lineWidth: 2)
                        .frame(width: 23, height: 23)
                }
                Circle()
                    .fill(handle.band.enabled ? color : Color.secondary)
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.65), lineWidth: 1.5))
                    .frame(width: highlighted ? 15 : 12, height: highlighted ? 15 : 12)
            }
            .frame(width: 30, height: 30)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focused($focused, equals: handle.id)
        .onHover { inside in
            guard dragPreview.origin == nil else { return }
            if inside { hovered = handle.id }
            else if hovered == handle.id { hovered = nil }
        }
        .highPriorityGesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .named(graphCoordinates))
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { value in drag(handle, from: center, by: value.translation, in: plot) }
                .onEnded { value in
                    guard dragPreview.origin?.band == handle.id else { return }
                    drag(handle, from: center, by: value.translation, in: plot)
                    let final = dragPreview.settings
                    dragPreview.curveSettings = nil
                    dragPreview.settings = nil
                    dragPreview.origin = nil
                    if let final {
                        if final == committedSettings {
                            previewDrag(nil)
                        } else {
                            committedSettings = final
                        }
                    }
                }
        )
        .onMoveCommand { direction in
            adjust(handle, in: direction)
        }
        .accessibilityLabel(handle.title)
        .accessibilityValue("\(handle.band.type), \(Int(handle.band.frequency.rounded())) hertz"
                            + (handle.band.hasGraphGain ? ", \(handle.plottedGain.formatted(.number.precision(.fractionLength(1)))) decibels" : "")
                            + (handle.band.enabled ? "" : ", disabled"))
        .accessibilityHint("Select to edit filter settings. Drag or use arrow keys to adjust.")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: adjust(handle, in: .right)
            case .decrement: adjust(handle, in: .left)
            @unknown default: break
            }
        }
        .position(center)
        .zIndex(isSelected ? 1 : 0)
    }

    private func drag(_ handle: Handle, from center: CGPoint, by delta: CGSize, in plot: EQPlot) {
        if dragPreview.origin?.band != handle.id {
            dragPreview.origin = DragOrigin(band: handle.id, center: center,
                                    frequency: handle.band.frequency, gain: handle.band.gain)
            selected = handle.id
        }
        guard let origin = dragPreview.origin else { return }
        let frequency = delta.width == 0 ? origin.frequency
            : plot.frequency(at: origin.center.x + delta.width).rounded()
        let gain: Double
        if handle.band.hasGraphGain, handle.scale > 0, delta.height != 0 {
            let value = plot.gain(at: origin.center.y + delta.height) / handle.scale
            gain = min(24, max(-24, (value * 10).rounded() / 10))
        } else {
            gain = origin.gain
        }
        guard frequency != origin.frequency || gain != origin.gain else {
            clearDragPreview()
            return
        }
        edit(handle.id, preview: true) { band in
            band.frequency = frequency
            band.gain = gain
        }
    }

    private func clearDragPreview() {
        guard dragPreview.settings != nil else { return }
        dragPreview.curveSettings = nil
        dragPreview.settings = nil
        previewDrag(nil)
    }

    private func cancelDrag() {
        dragPreview.origin = nil
        clearDragPreview()
    }

    private func adjust(_ handle: Handle, in direction: MoveCommandDirection) {
        selected = handle.id
        edit(handle.id) { band in
            switch direction {
            case .left:
                band.frequency = max(20, (band.frequency / pow(2, 1.0 / 12)).rounded())
            case .right:
                band.frequency = min(20_000, (band.frequency * pow(2, 1.0 / 12)).rounded())
            case .up:
                if band.hasGraphGain { band.gain = min(24, band.gain + 0.5) }
            case .down:
                if band.hasGraphGain { band.gain = max(-24, band.gain - 0.5) }
            @unknown default:
                break
            }
        }
    }

    private var bandList: some View {
        VStack(alignment: .leading, spacing: 8) {
            presetControls
            Text("Band list").font(.headline)
            if handles.isEmpty {
                Text("No EQ bands").font(.caption).foregroundStyle(.secondary)
            } else {
                let rows = handles
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(rows) { handle in bandRow(handle) }
                    }
                }
                .frame(height: min(222, CGFloat(rows.count * 26 - 2)))
                .accessibilityLabel("EQ bands")
            }
            if settings.bands != nil {
                Button("Add EQ Band", systemImage: "plus") {
                    let bands = voicingBands
                    settings.bands = bands + [.init()]
                    selected = .voicing(bands.count)
                }
                .disabled(voicingBands.count >= 20)
            }
            if settings.preset != "none" {
                presetStrength
            }
        }
    }

    private var presetStrength: some View {
        let reference = settings.usesCuratedToneStrength ? 50 : 100
        let factor = 100 / reference
        let strength = Binding(
            get: { min(100, max(0, Double(settings.strength) / Double(factor))) },
            set: { settings.strength = Int(($0 * Double(factor)).rounded()) }
        )
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Preset Strength")
                Spacer()
                Text("\(strength.wrappedValue, specifier: "%.0f")%")
                    .monospacedDigit()
            }
            .accessibilityHidden(true)
            Slider(value: strength, in: 0...100, step: 1) {
                Text("Preset Strength")
            }
            .labelsHidden()
            .accessibilityLabel("Preset Strength")
            .accessibilityValue(Text("\(strength.wrappedValue, specifier: "%.0f") percent"))
        }
        .help("\(reference)% is the preset’s reference setting.")
    }

    private func bandRow(_ handle: Handle) -> some View {
        let isSelected = selected == handle.id
        return HStack(spacing: 5) {
            Toggle("Enable \(handle.title)", isOn: binding(for: handle).enabled)
                .toggleStyle(.checkbox)
                .labelsHidden()
            Button {
                selected = handle.id
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(handle.band.enabled ? handle.id.color : Color.secondary)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(filterName(handle.band.type)).lineLimit(1)
                    Spacer(minLength: 3)
                    Text("\(handle.band.frequency, specifier: "%.0f") Hz")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .padding(.horizontal, 4)
                .frame(height: 24)
                .background(isSelected ? StudioVisualStyle.selection.opacity(0.18) : .clear,
                            in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(handle.title), \(filterName(handle.band.type))")
            .accessibilityValue("\(Int(handle.band.frequency.rounded())) hertz")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }

    private var bandInspector: some View {
        let active = handles.first { $0.id == selected }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Band controls").font(.headline)
            if let active {
                let band = binding(for: active)
                Picker("Type", selection: band.type) {
                    ForEach(types, id: \.self) { type in Text(filterName(type)).tag(type) }
                }
                Stepper("Frequency \(band.wrappedValue.frequency, specifier: "%.0f") Hz",
                        value: band.frequency, in: 20...20_000, step: 10)
                Stepper("Gain \(band.wrappedValue.gain, specifier: "%.1f") dB",
                        value: band.gain, in: -24...24, step: 0.5)
                    .disabled(!band.wrappedValue.hasGraphGain)
                Stepper("Q \(band.wrappedValue.q, specifier: "%.2f")",
                        value: band.q, in: 0.1...20, step: 0.1)
            } else {
                Text("Select a band or graph handle.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(role: .destructive) {
                    var updated = settings
                    switch selected {
                    case .voicing(let index) where voicingBands.indices.contains(index):
                        var bands = voicingBands
                        bands.remove(at: index)
                        updated.bands = bands
                    case .manual(let index) where updated.manualBands.indices.contains(index):
                        updated.manualBands.remove(at: index)
                    default:
                        return
                    }
                    settings = updated
                    selected = nil
                } label: {
                    Label("Remove Band", systemImage: "minus").labelStyle(.iconOnly)
                }
                .help("Remove Band")
                .disabled(!canRemoveSelectedBand)
                Button("Reset EQ") { settings.bands = Self.defaultBands; selected = .voicing(0) }
            }
        }
    }

    private var canRemoveSelectedBand: Bool {
        switch selected {
        case .voicing: return settings.bands != nil
        case .manual: return true
        case nil: return false
        }
    }

    private func filterName(_ type: String) -> String {
        switch type {
        case "peaking", "peak", "bell": return "Bell"
        case "highpass": return "High pass"
        case "lowpass": return "Low pass"
        case "lowshelf": return "Low shelf"
        case "highshelf": return "High shelf"
        case "bandpass": return "Band pass"
        default: return type.capitalized
        }
    }

    private func binding(for handle: Handle) -> Binding<StudioProcessing.Band> {
        Binding(get: {
            handles.first { $0.id == handle.id }?.band ?? handle.band
        }, set: { edited in
            edit(handle.id) { $0 = edited }
        })
    }

    private func edit(_ location: BandLocation, preview: Bool = false, apply: (inout StudioProcessing.Band) -> Void) {
        var updated = preview ? (dragPreview.settings ?? settings) : settings
        switch location {
        case .voicing(let index):
            var bands = updated.bands ?? voicingBands
            guard bands.indices.contains(index) else { return }
            let initial = bands[index]
            apply(&bands[index])
            guard bands[index] != initial else { return }
            updated.bands = bands
            updated.voicingEnabled = true
        case .manual(let index):
            guard updated.manualBands.indices.contains(index) else { return }
            let initial = updated.manualBands[index]
            apply(&updated.manualBands[index])
            guard updated.manualBands[index] != initial else { return }
        }
        updated.eqBypass = false
        if preview {
            let now = ProcessInfo.processInfo.systemUptime
            if dragPreview.curveSettings == nil || now - dragPreview.lastCurveTime >= 1.0 / 30 {
                dragPreview.lastCurveTime = now
                dragPreview.curveSettings = updated
            }
            dragPreview.settings = updated
            if now - dragPreview.lastPreviewTime >= 0.05 {
                dragPreview.lastPreviewTime = now
                previewDrag(updated)
            }
        } else {
            settings = updated
        }
    }

    private static var defaultBands: [StudioProcessing.Band] {
        [
            .init(type: "highpass", frequency: 30, q: 0.71, enabled: false),
            .init(type: "lowshelf", frequency: 100, q: 0.71),
            .init(frequency: 250, q: 1),
            .init(frequency: 1_000, q: 1),
            .init(frequency: 3_500, q: 1),
            .init(type: "highshelf", frequency: 10_000, q: 0.71),
            .init(type: "lowpass", frequency: 18_000, q: 0.71, enabled: false),
        ]
    }
}

private extension StudioProcessing.Band {
    var hasGraphGain: Bool {
        ["peaking", "peak", "bell", "lowshelf", "highshelf"].contains(type)
    }
}

private struct EQPlot: Equatable {
    static let inset: CGFloat = 15
    let size: CGSize
    let gainLimit: Double

    var width: CGFloat { max(1, size.width - Self.inset * 2) }
    var height: CGFloat { max(1, size.height - Self.inset * 2) }

    func x(_ frequency: Double) -> CGFloat {
        Self.inset + width * min(1, max(0, log(frequency / 20) / log(1000)))
    }

    func y(_ gain: Double) -> CGFloat {
        Self.inset + height * (0.5 - min(gainLimit, max(-gainLimit, gain)) / (gainLimit * 2))
    }

    func frequency(at x: CGFloat) -> Double {
        let fraction = Double(min(1, max(0, (x - Self.inset) / width)))
        return 20 * pow(1000, fraction)
    }

    func gain(at y: CGFloat) -> Double {
        gainLimit * (1 - 2 * Double((y - Self.inset) / height))
    }

    func drawGrid(in context: GraphicsContext) {
        let grid = Path { path in
            for frequency in [20.0, 50, 100, 200, 500, 1_000, 2_000, 5_000, 10_000, 20_000] {
                let column = x(frequency)
                path.move(to: CGPoint(x: column, y: Self.inset))
                path.addLine(to: CGPoint(x: column, y: Self.inset + height))
            }
            for index in -4...4 {
                let row = y(Double(index) * gainLimit / 4)
                path.move(to: CGPoint(x: Self.inset, y: row))
                path.addLine(to: CGPoint(x: Self.inset + width, y: row))
            }
        }
        context.stroke(grid, with: .color(.secondary.opacity(0.20)), lineWidth: 1)
    }
}

private struct EQSpectrumCanvas: View, Equatable {
    @Environment(\.colorScheme) private var colorScheme

    let playback: StudioPlaybackTelemetry

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.playback === rhs.playback }

    private var preEQColor: NSColor {
        if colorScheme == .dark { return NSColor.secondaryLabelColor.withAlphaComponent(0.65) }
        return NSColor(srgbRed: 0.24, green: 0.27, blue: 0.31, alpha: 1)
    }

    private var postEQColor: NSColor {
        if colorScheme == .dark { return NSColor.systemTeal.withAlphaComponent(0.85) }
        return NSColor(srgbRed: 0.14, green: 0.29, blue: 0.60, alpha: 1)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            PlaybackPlotLayer(telemetry: playback, plot: .spectrum(inset: EQPlot.inset, preEQ: true),
                              color: preEQColor, lineWidth: colorScheme == .light ? 1.5 : 1)
            PlaybackPlotLayer(telemetry: playback, plot: .spectrum(inset: EQPlot.inset),
                              color: postEQColor, lineWidth: colorScheme == .light ? 1.75 : 1.5)
            StudioPlaybackValue(telemetry: playback, project: { $0.monitorReading?.spectrum.isEmpty == false }) { visible in
                if visible {
                    HStack(spacing: 8) {
                        Label("Pre-EQ", systemImage: "waveform").foregroundStyle(Color(nsColor: preEQColor))
                        Label("Post-EQ", systemImage: "waveform").foregroundStyle(Color(nsColor: postEQColor))
                    }
                    .font(.caption).padding(6)
                }
            }
        }
    }
}

private struct EQResponseCurves: View, Equatable {
    private struct ResponseReading: Equatable {
        let sampleRate: Double
        let activeRepairs: [StudioProcessing.Repair]
    }

    let playback: StudioPlaybackTelemetry
    let plot: EQPlot
    let bands: [StudioProcessing.Band]
    let repairs: [StudioProcessing.Repair]
    let repairOffset: Double

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.playback === rhs.playback && lhs.plot == rhs.plot && lhs.bands == rhs.bands
            && lhs.repairs == rhs.repairs && lhs.repairOffset == rhs.repairOffset
    }

    var body: some View {
        ZStack {
            StudioPlaybackValue(telemetry: playback, project: { frame in
                let time = frame.time + repairOffset
                return ResponseReading(sampleRate: frame.monitorReading?.sampleRate ?? 48_000,
                    activeRepairs: repairs.filter { repair in
                        repair.enabled && repair.amount > 0 && time >= repair.start
                            && (repair.end.map { time < $0 } ?? true)
                    })
            }) { reading in
                EQCurveCanvas(gainLimit: plot.gainLimit, bands: bands, sampleRate: reading.sampleRate).equatable()
                if !reading.activeRepairs.isEmpty {
                    let repairBands = reading.activeRepairs.map(repairBand)
                    EQCurveCanvas(gainLimit: plot.gainLimit, bands: bands + repairBands,
                                  sampleRate: reading.sampleRate, includesRepairs: true)
                        .equatable()
                    Label("EQ with configured repairs", systemImage: "waveform.path")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
            }
        }
    }

    private func repairBand(_ repair: StudioProcessing.Repair) -> StudioProcessing.Band {
        let type: String
        switch repair.kind {
        case .rumble: type = "lowshelf"
        case .highs: type = "highshelf"
        case .presence: type = "peaking"
        }
        return .init(type: type, frequency: repair.frequency, gain: -repair.amount,
                     q: repair.kind == .presence ? 1.4 : 0.7)
    }
}

private struct EQCurveCanvas: View, Equatable {
    private static let frequencies = (0...160).map { 20 * pow(1000, Double($0) / 160) }

    let gainLimit: Double
    let bands: [StudioProcessing.Band]
    let sampleRate: Double
    var includesRepairs = false

    var body: some View {
        Canvas(rendersAsynchronously: true) { context, size in
            let response = NativeEQResponse(bands: bands, rate: sampleRate)
            let gains = Self.frequencies.map { response.decibels(at: $0) }
            let plot = EQPlot(size: size, gainLimit: gainLimit)
            let line = Path { path in
                for (index, gain) in gains.enumerated() {
                    let point = CGPoint(x: EQPlot.inset + plot.width * CGFloat(index) / 160,
                                        y: plot.y(gain))
                    if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
            }
            let color = includesRepairs ? StudioVisualStyle.selection : StudioVisualStyle.signal
            let style = StrokeStyle(lineWidth: 2, dash: includesRepairs ? [5, 3] : [])
            context.stroke(line, with: .color(color), style: style)
        }
    }
}

private struct EQEditorLayout: Layout {
    var forceCompact: Bool
    private let gap: CGFloat = 14
    private let listWidth: CGFloat = 166
    private let inspectorWidth: CGFloat = 190
    private let graphMinWidth: CGFloat = 310

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? (graphMinWidth + listWidth + inspectorWidth + 2 * gap)
        let frames = frames(width: width, subviews: subviews)
        return CGSize(width: width, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        let wide = !forceCompact && width >= graphMinWidth + listWidth + inspectorWidth + 2 * gap
        let controlsTogether = width >= listWidth + inspectorWidth + gap
        let graphWidth = wide ? width - listWidth - inspectorWidth - 2 * gap : width
        let list = wide ? listWidth : controlsTogether ? (width - gap) / 2 : width
        let inspector = wide ? inspectorWidth : controlsTogether ? width - list - gap : width
        let widths = [graphWidth, list, inspector]
        let heights = zip(subviews, widths).map { view, width in
            view.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }
        let graph = CGRect(x: 0, y: 0, width: graphWidth, height: heights[0])
        let listFrame = CGRect(x: wide ? graphWidth + gap : 0, y: wide ? 0 : graph.maxY + gap,
                               width: list, height: heights[1])
        let inspectorFrame = CGRect(x: wide || controlsTogether ? listFrame.maxX + gap : 0,
                                    y: wide || controlsTogether ? listFrame.minY : listFrame.maxY + gap,
                                    width: inspector, height: heights[2])
        return [graph, listFrame, inspectorFrame]
    }
}
