import AppKit
import Combine
import SwiftUI

struct NoiseBox: Equatable {
    let time: ClosedRange<Double>
    let frequency: ClosedRange<Double>

    static func from(_ noise: StudioProcessing.Noise, duration: Double) -> Self? {
        let time = noise.scope == .global ? 0...max(duration, 0) :
            min(noise.start, noise.end)...max(noise.start, noise.end)
        guard time.upperBound - time.lowerBound >= 0.01, noise.high > noise.low else { return nil }
        return Self(time: time, frequency: noise.low...noise.high)
    }
}

private struct SpectrumRequest: Hashable {
    let source: URL
    let logarithmic: Bool
    let width: Int
    let dynamicRange: Int
    var time: ClosedRange<Double>?
    var frequency: ClosedRange<Int>?
}

@MainActor
struct NoiseSpectrum: View {
    let source: URL
    let duration: Double
    let playback: StudioPlaybackTelemetry
    let sourceOffset: Double
    let findings: [StudioFinding]
    let allowsSelection: Bool
    let selections: [StudioProcessing.Noise]
    let selectionsEnabled: Bool
    let editing: String?
    let draft: NoiseBox?
    let focusedTime: ClosedRange<Double>?
    let passage: ClosedRange<Double>?
    let chooseBox: (NoiseBox) -> Void
    let scrub: (Double) -> Void

    @State private var logarithmic = false
    @State private var zoom = 1.0
    @State private var center = 0.0
    @State private var dynamicRange = 120
    @State private var overview: NSImage?
    @State private var cursor = PassthroughSubject<String?, Never>()
    @State private var failure: String?
    @State private var detail: NoiseBox?
    @State private var detailImage: NSImage?
    @State private var detailError: String?

    private let axisWidth: CGFloat = 50
    private let axisSpacing: CGFloat = 6

    private var span: Double { duration / zoom }
    private var start: Double { max(0, min(duration - span, center - span / 2)) }
    private var visible: ClosedRange<Double> { start...(start + max(0, span)) }
    private var fullFrequency: ClosedRange<Double> { logarithmic ? 20...20_000 : 0...24_000 }

    private var overviewRequest: SpectrumRequest {
        .init(source: source, logarithmic: logarithmic, width: 1_200, dynamicRange: dynamicRange)
    }

    private var detailRequest: SpectrumRequest? {
        guard let detail else { return nil }
        let low = Int(detail.frequency.lowerBound.rounded(.down))
        let high = Int(detail.frequency.upperBound.rounded(.up))
        return .init(
            source: source, logarithmic: false, width: 1_200, dynamicRange: dynamicRange,
            time: detail.time, frequency: low...high
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top) {
                toolbar
                Spacer(minLength: 4)
                if allowsSelection {
                    Button(detail == nil ? "Detail" : "Close Detail") {
                        if detail == nil { openDetail() } else { detail = nil }
                    }
                    .disabled(detail == nil && (draft == nil && passage == nil))
                }
            }
            VStack(spacing: 4) {
                HStack(spacing: axisSpacing) {
                    frequencyAxis.frame(width: axisWidth)
                    if let image = overview {
                        SpectrumPlot(
                            image: image, displayTime: visible, frequencies: fullFrequency, logarithmic: logarithmic,
                            imageZoom: zoom, imageShift: duration > 0 ? start / duration : 0,
                            findings: findings, selections: selections, selectionsEnabled: selectionsEnabled,
                            editing: editing, draft: draft, allowsSelection: allowsSelection,
                            chooseBox: chooseBox, updateCursor: { cursor.send($0) }
                        )
                        .overlay { playbackCursor(in: visible) }
                    } else {
                        spectrumPlaceholder("Drawing spectrogram…", error: failure)
                    }
                }
                .frame(height: 190)
                HStack {
                    Text("\(visible.lowerBound, specifier: "%.2f") s")
                    Spacer()
                    Text("\((visible.lowerBound + visible.upperBound) / 2, specifier: "%.2f") s")
                    Spacer()
                    Text("\(visible.upperBound, specifier: "%.2f") s")
                }
                .padding(.leading, axisWidth + axisSpacing)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            if !allowsSelection {
                Label("Analysis findings · top markers show time-only findings", systemImage: "square.dashed")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .opacity(findings.isEmpty ? 0 : 1)
                    .accessibilityHidden(findings.isEmpty)
            }
            overviewView(overview)
                .padding(.leading, axisWidth + axisSpacing)
            if let detail {
                detailView(detail)
            }
        }
        .task(id: overviewRequest) {
            overview = nil
            failure = nil
            let request = overviewRequest
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
                let loaded = try await Self.load(request)
                if !Task.isCancelled { overview = loaded }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .onChange(of: focusedTime) { range in
            guard let range else { return }
            center = (range.lowerBound + range.upperBound) / 2
        }
        .task(id: detailRequest) {
            detailImage = nil
            detailError = nil
            guard let request = detailRequest else { return }
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
                let loaded = try await Self.load(request)
                if !Task.isCancelled { detailImage = loaded }
            } catch {
                if !Task.isCancelled { detailError = error.localizedDescription }
            }
        }
    }

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                scaleControls
                timeControls
                rangeControls
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack { scaleControls; timeControls }
                rangeControls
            }
        }
    }

    private var scaleControls: some View {
            Picker(selection: $logarithmic) {
                Text("Log").tag(true)
                Text("Linear").tag(false)
            } label: { Text("Scale") }
            .pickerStyle(.segmented)
            .frame(width: 145)
    }

    private var timeControls: some View {
        HStack {
            Stepper(value: $zoom, in: 1...48, step: 1) {
                Text("Time zoom: \(zoom, specifier: "%.0f")×")
            }
            Button("Fit Song") { zoom = 1 }
                .disabled(zoom == 1)
        }
        .fixedSize()
    }

    private var rangeControls: some View {
        HStack {
            Stepper("Range: \(dynamicRange) dB", value: $dynamicRange, in: 40...160, step: 5)
            SpectrumCursorReadout(updates: cursor)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var frequencyAxis: some View {
        let ticks: [Double] = logarithmic ? [20, 100, 500, 2_000, 10_000, 20_000] : [0, 6_000, 12_000, 18_000, 24_000]
        return GeometryReader { geometry in
            ForEach(ticks, id: \.self) { tick in
                let fraction = logarithmic ? log(tick / 20) / log(1_000) : tick / 24_000
                Text(tick >= 1_000 ? "\(Int(tick / 1_000)) kHz" : "\(Int(tick)) Hz")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .position(x: geometry.size.width / 2,
                              y: min(geometry.size.height - 6, max(6, geometry.size.height * (1 - CGFloat(fraction)))))
            }
        }
    }

    private func spectrumPlaceholder(_ message: String, error: String?) -> some View {
        Rectangle().fill(.quaternary)
            .overlay {
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                        .textSelection(.enabled).padding(8)
                } else {
                    ProgressView(message).controlSize(.small)
                }
            }
    }

    private func overviewView(_ image: NSImage?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    if let image {
                        Image(nsImage: image).resizable()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                    } else {
                        Rectangle().fill(.quaternary)
                    }
                    if duration > 0 {
                        let width = geometry.size.width
                        Rectangle()
                            .fill(Color.accentColor.opacity(0.18))
                            .overlay(Rectangle().strokeBorder(Color.accentColor))
                            .frame(width: width * CGFloat(span / duration), height: geometry.size.height)
                            .offset(x: width * CGFloat(start / duration))
                    }
                }
                .overlay { playbackCursor(in: 0...duration, clampToRange: true) }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { drag in center = songTime(drag.location.x, width: geometry.size.width) }
                    .onEnded { drag in scrub(songTime(drag.location.x, width: geometry.size.width)) })
                .accessibilityLabel("Full-song spectrogram and overview window")
            }
            .frame(height: 32)
            PlaybackScrubber(telemetry: playback, duration: duration,
                             offset: sourceOffset, label: "Scrub full song") { time in
                center = time
                scrub(time)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 21)
            HStack {
                Text("\(visible.lowerBound, specifier: "%.2f")–\(visible.upperBound, specifier: "%.2f") s in view")
                Spacer()
                Text("The overview or scrubber moves the close-up")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func playbackCursor(in range: ClosedRange<Double>, clampToRange: Bool = false) -> some View {
        PlaybackPlotLayer(telemetry: playback, plot: .cursor(range: range, offset: sourceOffset,
                                                             clamp: clampToRange, preview: nil),
                          color: .white, lineWidth: 1.5)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func songTime(_ x: CGFloat, width: CGFloat) -> Double {
        min(1, max(0, Double(x / max(1, width)))) * duration
    }

    private func openDetail() {
        guard let time = draft?.time ?? passage, duration > 0 else { return }
        let pad = min(0.35, max(0.08, (time.upperBound - time.lowerBound) * 0.2))
        let start = max(0, time.lowerBound - pad)
        let end = min(duration, 36_000, time.upperBound + pad)
        guard end - start >= 0.01 else { return }
        let band = draft?.frequency ?? 20...20_000
        let middle = (band.lowerBound + band.upperBound) / 2
        let margin = max(160, (band.upperBound - band.lowerBound) * 3, middle * 0.14)
        let low = max(0, floor((band.lowerBound - margin) / 50) * 50)
        let high = min(24_000, ceil((band.upperBound + margin) / 50) * 50)
        detail = NoiseBox(time: start...end, frequency: low...high)
    }

    private func detailView(_ window: NoiseBox) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Passage spectrogram").font(.headline)
                Spacer()
                Text("Linear frequency · drag to refine the box")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Recenter Detail") { openDetail() }
            }
            if let detailImage {
                HStack {
                    VStack(alignment: .trailing) {
                        Text(Self.frequencyLabel(window.frequency.upperBound))
                        Spacer()
                        Text(Self.frequencyLabel(window.frequency.lowerBound))
                    }
                    .font(.caption.monospacedDigit())
                    SpectrumPlot(
                        image: detailImage, displayTime: window.time, frequencies: window.frequency,
                        logarithmic: false, imageZoom: 1, imageShift: 0,
                        findings: findings, selections: [], selectionsEnabled: true, editing: editing, draft: draft,
                        allowsSelection: allowsSelection, chooseBox: chooseBox, updateCursor: { cursor.send($0) }
                    )
                    .overlay { playbackCursor(in: window.time) }
                }
                .frame(height: 152)
            } else {
                spectrumPlaceholder("Drawing passage detail…", error: detailError)
                    .frame(height: 152)
            }
            HStack {
                Text("\(window.time.lowerBound, specifier: "%.2f") s")
                Spacer()
                Text("\(window.time.upperBound, specifier: "%.2f") s")
            }
            .font(.caption.monospacedDigit())
        }
    }

    static func frequencyLabel(_ hertz: Double) -> String {
        hertz >= 1_000 ? String(format: "%.2f kHz", hertz / 1_000) : String(format: "%.0f Hz", hertz)
    }

    private static func load(_ request: SpectrumRequest) async throws -> NSImage {
        try Task.checkCancellation()
        let imageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SonusTemper-spectrum-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: imageURL) }
        _ = try await RenderBridge.spectrogram(
            source: request.source, output: imageURL, logarithmic: request.logarithmic,
            range: request.time, frequencies: request.frequency ?? 0...24_000,
            width: request.width, dynamicRange: request.dynamicRange
        )
        try Task.checkCancellation()
        guard let image = NSImage(data: try Data(contentsOf: imageURL)) else {
            throw StudioError("The engine did not return a readable spectrogram.")
        }
        return image
    }
}

private struct SpectrumCursorReadout: View {
    let updates: PassthroughSubject<String?, Never>
    @State private var position: String?

    var body: some View {
        Text(position ?? "Time · Frequency")
            .font(.caption.monospacedDigit())
            .lineLimit(1)
            .frame(width: 145, alignment: .leading)
            .onReceive(updates.removeDuplicates()) { position = $0 }
    }
}

@MainActor
private struct SpectrumPlot: View {
    let image: NSImage
    let displayTime: ClosedRange<Double>
    let frequencies: ClosedRange<Double>
    let logarithmic: Bool
    let imageZoom: Double
    let imageShift: Double
    let findings: [StudioFinding]
    let selections: [StudioProcessing.Noise]
    let selectionsEnabled: Bool
    let editing: String?
    let draft: NoiseBox?
    let allowsSelection: Bool
    let chooseBox: (NoiseBox) -> Void
    let updateCursor: (String?) -> Void
    @State private var marquee: NoiseBox?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack(alignment: .topLeading) {
                Image(nsImage: image)
                    .resizable()
                    .frame(width: size.width * CGFloat(imageZoom), height: size.height)
                    .offset(x: -size.width * CGFloat(imageShift * imageZoom))
                Canvas { context, size in
                    paint(context, size: size)
                }
                .frame(width: size.width, height: size.height)
                .allowsHitTesting(false)
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 3)
                .onChanged { drag in marquee = box(from: drag.startLocation, to: drag.location, in: size) }
                .onEnded { drag in
                    if let selection = box(from: drag.startLocation, to: drag.location, in: size) { chooseBox(selection) }
                    marquee = nil
                }, including: allowsSelection ? .all : .none)
            .onContinuousHover { state in
                switch state {
                case .active(let point):
                    let (time, frequency) = coordinates(point, size: size)
                    updateCursor(String(format: "%.2f s · %@", time, NoiseSpectrum.frequencyLabel(frequency)))
                case .ended:
                    updateCursor(nil)
                }
            }
            .accessibilityLabel("Source spectrogram")
            .accessibilityHint(allowsSelection ? "Drag to select a time and frequency region" : "")
        }
    }

    private func paint(_ context: GraphicsContext, size: CGSize) {
        let marks: [Double] = logarithmic ? [100, 1_000, 10_000] :
            (1...4).map { frequencies.lowerBound + Double($0) * (frequencies.upperBound - frequencies.lowerBound) / 5 }
        for frequency in marks {
            let position = y(frequency, size: size)
            let line = Path { path in
                path.move(to: CGPoint(x: 0, y: position))
                path.addLine(to: CGPoint(x: size.width, y: position))
            }
            context.stroke(line, with: .color(.white.opacity(0.28)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        }
        for finding in findings {
            let left = x(finding.start, size: size)
            let right = x(finding.end, size: size)
            guard right > left else { continue }
            if let low = finding.low, let high = finding.high, low < high {
                let region = NoiseBox(time: finding.start...finding.end, frequency: low...high)
                guard let rect = rectangle(region, size: size) else { continue }
                context.fill(Path(rect), with: .color(.orange.opacity(0.24)))
                context.stroke(Path(rect), with: .color(.orange), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            } else {
                let marker = CGRect(x: left, y: 0, width: right - left, height: 5)
                context.fill(Path(marker), with: .color(.orange))
            }
        }
        for (index, item) in selections.enumerated() {
            let interval = item.scope == .global ? displayTime : min(item.start, item.end)...max(item.start, item.end)
            guard item.high > item.low else { continue }
            let region = NoiseBox(time: interval, frequency: item.low...item.high)
            if let rect = rectangle(region, size: size) {
                let color: Color = !selectionsEnabled || !item.enabled ? .gray :
                    item.id == editing ? StudioVisualStyle.selection : StudioVisualStyle.signal
                context.fill(Path(rect), with: .color(color.opacity(0.18)))
                context.stroke(Path(rect), with: .color(color), lineWidth: 1)
                context.draw(Text(String(index + 1)).font(.caption.bold()).foregroundColor(color),
                             at: CGPoint(x: rect.minX + 7, y: rect.minY + 7))
            }
        }
        if let visible = marquee ?? draft, let rect = rectangle(visible, size: size) {
            context.fill(Path(rect), with: .color(StudioVisualStyle.selection.opacity(0.22)))
            context.stroke(Path(rect), with: .color(StudioVisualStyle.selection), lineWidth: 2)
        }
    }

    private func rectangle(_ box: NoiseBox, size: CGSize) -> CGRect? {
        let left = x(box.time.lowerBound, size: size)
        let right = x(box.time.upperBound, size: size)
        let top = y(box.frequency.upperBound, size: size)
        let bottom = y(box.frequency.lowerBound, size: size)
        return left < right && top < bottom ? CGRect(x: left, y: top, width: right - left, height: bottom - top) : nil
    }

    private func x(_ value: Double, size: CGSize) -> CGFloat {
        let duration = max(0.001, displayTime.upperBound - displayTime.lowerBound)
        return size.width * CGFloat(min(1, max(0, (value - displayTime.lowerBound) / duration)))
    }

    private func y(_ value: Double, size: CGSize) -> CGFloat {
        let low = frequencies.lowerBound, high = frequencies.upperBound
        let clamped = min(high, max(low, value))
        let ratio = logarithmic ? log(clamped / low) / log(high / low) : (clamped - low) / (high - low)
        return size.height * CGFloat(1 - ratio)
    }

    private func coordinates(_ point: CGPoint, size: CGSize) -> (Double, Double) {
        let timePosition = min(1, max(0, Double(point.x / max(1, size.width))))
        let frequencyPosition = 1 - min(1, max(0, Double(point.y / max(1, size.height))))
        let low = frequencies.lowerBound, high = frequencies.upperBound
        let time = displayTime.lowerBound + timePosition * (displayTime.upperBound - displayTime.lowerBound)
        let frequency = logarithmic ? low * pow(high / low, frequencyPosition) : low + (high - low) * frequencyPosition
        return (time, frequency)
    }

    private func box(from start: CGPoint, to end: CGPoint, in size: CGSize) -> NoiseBox? {
        guard abs(start.x - end.x) >= 4, abs(start.y - end.y) >= 2 else { return nil }
        let first = coordinates(start, size: size), last = coordinates(end, size: size)
        let timeStart = min(first.0, last.0), timeEnd = max(first.0, last.0)
        let low = max(20, min(first.1, last.1)), high = min(20_000, max(first.1, last.1))
        guard timeEnd - timeStart >= 0.01, high > low else { return nil }
        return NoiseBox(time: timeStart...timeEnd, frequency: low...high)
    }
}
