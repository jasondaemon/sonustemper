import AppKit
import Combine
import QuartzCore
import SwiftUI

@MainActor
struct PlaybackChannelMeters: View {
    let telemetry: StudioPlaybackTelemetry
    let playing: Bool
    let reset: (Bool) -> Void

    private let height: CGFloat = 104

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Channel peaks").font(.caption.bold())
            VStack(spacing: 3) {
                channelDisplay
                StudioPlaybackValue(telemetry: telemetry, project: MeterReadout.init) { reading in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: MeterScale.spacing) {
                            Color.clear.frame(width: MeterScale.axisWidth, height: 0).accessibilityHidden(true)
                            channelReadout("L", name: "Left channel", reading.left)
                            channelReadout("R", name: "Right channel", reading.right)
                        }
                        measurement("Short-term", value: reading.lufs, unit: "LUFS")
                        measurement("True peak", value: reading.truePeak, unit: "dBTP")
                        measurement("Correlation", value: reading.correlation, unit: "")
                        HStack {
                            Button("Reset Peak") { reset(true) }
                            Button("Reset Clips") { reset(false) }
                        }
                        .controlSize(.mini)
                        .disabled(!reading.monitorAvailable)
                    }
                }
            }
        }
        .font(.caption)
        .frame(width: 150)
    }

    private var channelDisplay: some View {
        HStack(alignment: .top, spacing: MeterScale.spacing) {
            GeometryReader { geometry in
                ForEach([6, 0, -6, -12, -24, -60], id: \.self) { tick in
                    Text(tick > 0 ? "+\(tick)" : String(tick))
                        .font(.caption2.monospacedDigit())
                        .position(x: geometry.size.width / 2,
                                  y: 4 + (geometry.size.height - 8) * (1 - MeterScale.position(Double(tick))))
                }
            }
            .frame(width: MeterScale.axisWidth, height: height)
            .accessibilityHidden(true)

            PlaybackMeterSurface(telemetry: telemetry, playing: playing)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .accessibilityHidden(true)
        }
    }

    private func channelReadout(_ channel: String, name: String, _ reading: MeterReadout.Channel) -> some View {
        let level = reading.level.map { String(format: "%.1f", $0) }
        return VStack(spacing: 3) {
            Text(channel).bold()
            Text(reading.clipped ? "CLIP" : level ?? "—")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(reading.clipped ? Color.red : Color.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue((level.map { "\($0) dBFS" } ?? "Unavailable") + (reading.clipped ? ", clipped" : ""))
    }

    private func measurement(_ title: String, value: Double?, unit: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            if let value {
                Text("\(value, specifier: "%.2f")\(unit.isEmpty ? "" : " " + unit)").monospacedDigit()
            } else {
                Text("—")
            }
        }
        .lineLimit(1)
    }
}

private enum MeterScale {
    static let axisWidth: CGFloat = 25
    static let spacing: CGFloat = 8
    static let width: CGFloat = 22
    static let ticks = [-60.0, -24, -12, -6, 0, 6]

    static func position(_ db: Double) -> CGFloat {
        guard db.isFinite else { return 0 }
        let level = min(6, max(-60, db))
        let upper = ticks.firstIndex(where: { $0 >= level }) ?? ticks.count - 1
        guard upper > 0 else { return 0 }
        let between = (level - ticks[upper - 1]) / (ticks[upper] - ticks[upper - 1])
        return CGFloat((Double(upper - 1) + between) / Double(ticks.count - 1))
    }
}

private struct MeterReadout: Equatable {
    struct Channel {
        let level: Double?
        let clipped: Bool

        init(_ frame: StudioPlaybackTelemetry.Frame, at index: Int) {
            let levels = frame.channelPeaks
            level = levels.indices.contains(index) && levels[index].isFinite ? levels[index] : nil
            clipped = frame.monitorReading?.clipped.indices.contains(index) == true
                && frame.monitorReading?.clipped[index] == true
        }
    }

    let sample: Double
    let left: Channel
    let right: Channel
    let monitorAvailable: Bool
    let lufs: Double?
    let truePeak: Double?
    let correlation: Double?

    init(_ frame: StudioPlaybackTelemetry.Frame) {
        sample = (CACurrentMediaTime() * 2).rounded(.down)
        left = Channel(frame, at: 0)
        right = Channel(frame, at: 1)
        monitorAvailable = frame.monitorReading != nil
        lufs = Self.finite(frame.monitorReading?.lufs)
        truePeak = Self.finite(frame.monitorReading?.truePeak)
        correlation = Self.finite(frame.monitorReading?.correlation)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        // A clip, reset, or availability change is visible immediately. Running
        // numeric measurements follow a wall-clock interval, even while looping.
        lhs.sample == rhs.sample && lhs.left.clipped == rhs.left.clipped && lhs.right.clipped == rhs.right.clipped
            && lhs.monitorAvailable == rhs.monitorAvailable
            && (lhs.left.level == nil) == (rhs.left.level == nil)
            && (lhs.right.level == nil) == (rhs.right.level == nil)
            && (lhs.lufs == nil) == (rhs.lufs == nil)
            && (lhs.truePeak == nil) == (rhs.truePeak == nil)
            && (lhs.correlation == nil) == (rhs.correlation == nil)
    }

    private static func finite(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }
}

@MainActor
private struct PlaybackMeterSurface: NSViewRepresentable {
    let telemetry: StudioPlaybackTelemetry
    let playing: Bool

    func makeNSView(context: Context) -> PlaybackMeterLayerView {
        let view = PlaybackMeterLayerView(frame: .zero)
        view.bind(telemetry, playing: playing)
        return view
    }

    func updateNSView(_ view: PlaybackMeterLayerView, context: Context) {
        view.bind(telemetry, playing: playing)
    }

    static func dismantleNSView(_ view: PlaybackMeterLayerView, coordinator: ()) {
        view.unbind()
    }
}

private final class PlaybackMeterLayerView: NSView {
    @MainActor
    private final class ChannelLayers {
        let housing = CALayer()
        private let fill = CAGradientLayer()
        private let mask = CALayer()
        private let marker = CALayer()
        private var drawing = Drawing()

        struct Drawing: Equatable {
            var fill: CGFloat = 0
            var hold: CGFloat = 0
            var clipped = false
        }

        init() {
            housing.cornerRadius = 3
            housing.masksToBounds = true
            fill.startPoint = CGPoint(x: 0.5, y: 1)
            fill.endPoint = CGPoint(x: 0.5, y: 0)
            fill.locations = [0, 0.10, 0.20, 0.40, 1]
            mask.backgroundColor = NSColor.black.cgColor
            fill.mask = mask
            housing.addSublayer(fill)
            housing.addSublayer(marker)
        }

        func updateColors() {
            let colors: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemTeal, .systemGreen]
            fill.colors = colors.map(\.cgColor)
            housing.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        }

        func layout(in frame: CGRect) {
            housing.frame = frame
            fill.frame = housing.bounds
            layoutDrawing()
        }

        func update(_ next: Drawing) -> Bool {
            guard drawing != next else { return false }
            let clipChanged = drawing.clipped != next.clipped
            drawing = next
            layoutDrawing()
            return clipChanged
        }

        private func layoutDrawing() {
            let bounds = housing.bounds
            mask.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height * drawing.fill)
            marker.frame = CGRect(x: 0, y: max(0, bounds.height - 2) * drawing.hold,
                                  width: bounds.width, height: 2)
            marker.isHidden = drawing.hold <= 0
        }

        func updateMarkerColor() {
            marker.backgroundColor = (drawing.clipped ? NSColor.systemRed : NSColor.labelColor).cgColor
        }
    }

    private let channels = [ChannelLayers(), ChannelLayers()]
    private weak var telemetry: StudioPlaybackTelemetry?
    private var subscription: AnyCancellable?
    private var playing = false
    private var colorsNeedUpdate = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        installLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installLayers()
    }

    private func installLayers() {
        wantsLayer = true
        for channel in channels { layer?.addSublayer(channel.housing) }
    }

    func bind(_ telemetry: StudioPlaybackTelemetry, playing: Bool) {
        let playbackChanged = self.playing != playing
        self.playing = playing
        if self.telemetry !== telemetry {
            self.telemetry = telemetry
            subscription = telemetry.$frame.sink { [weak self] frame in self?.draw(frame) }
        } else if playbackChanged {
            draw(telemetry.frame)
        }
    }

    func unbind() {
        subscription?.cancel()
        subscription = nil
        telemetry = nil
    }

    override func layout() {
        super.layout()
        withoutAnimation {
            let slot = max(0, (bounds.width - MeterScale.spacing) / 2)
            let width = min(slot, MeterScale.width)
            for (index, channel) in channels.enumerated() {
                let x = CGFloat(index) * (slot + MeterScale.spacing) + (slot - width) / 2
                channel.layout(in: CGRect(x: x, y: 0, width: width, height: bounds.height))
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        colorsNeedUpdate = true
        if let telemetry { draw(telemetry.frame) }
    }

    private func draw(_ frame: StudioPlaybackTelemetry.Frame) {
        withoutAnimation {
            for (index, channel) in channels.enumerated() {
                let reading = MeterReadout.Channel(frame, at: index)
                let held = frame.heldPeaks.indices.contains(index) ? frame.heldPeaks[index] : -60
                let clipChanged = channel.update(.init(fill: playing ? MeterScale.position(reading.level ?? -60) : 0,
                                                       hold: MeterScale.position(held), clipped: reading.clipped))
                if colorsNeedUpdate || clipChanged {
                    effectiveAppearance.performAsCurrentDrawingAppearance {
                        if colorsNeedUpdate { channel.updateColors() }
                        channel.updateMarkerColor()
                    }
                }
            }
            colorsNeedUpdate = false
        }
    }

    private func withoutAnimation(_ updates: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updates()
        CATransaction.commit()
    }
}
