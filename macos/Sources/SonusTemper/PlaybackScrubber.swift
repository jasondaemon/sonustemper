import AppKit
import Combine
import SwiftUI

@MainActor
struct PlaybackScrubber: NSViewRepresentable {
    let telemetry: StudioPlaybackTelemetry
    let duration: Double
    let offset: Double
    let label: String
    var readout: ((Double) -> String)? = nil
    let seek: (Double) -> Void

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.configure(telemetry: telemetry, duration: duration, offset: offset,
                       label: label, readout: readout, seek: seek)
    }

    final class Surface: NSView {
        private final class SeekSlider: NSSlider {
            private(set) var tracking = false
            var finish: (() -> Void)?

            override func mouseDown(with event: NSEvent) {
                tracking = true
                super.mouseDown(with: event)
                tracking = false
                finish?()
            }
        }

        private let slider = SeekSlider(frame: .zero)
        private let clock = NSTextField(labelWithString: "")
        private weak var telemetry: StudioPlaybackTelemetry?
        private var subscription: AnyCancellable?
        private var sourceOffset = 0.0
        private var clockWidth: CGFloat = 0
        private var readout: ((Double) -> String)?
        private var seek: ((Double) -> Void)?
        private var pendingSeek: Double?

        init() {
            super.init(frame: .zero)
            slider.minValue = 0
            slider.isContinuous = true
            slider.target = self
            slider.action = #selector(sliderMoved)
            slider.finish = { [weak self] in self?.finishTracking() }
            clock.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            clock.textColor = .secondaryLabelColor
            clock.alignment = .right
            addSubview(slider)
            addSubview(clock)
        }

        required init?(coder: NSCoder) { return nil }

        override func layout() {
            super.layout()
            let clockSpace = clockWidth > 0 ? clockWidth + 8 : 0
            slider.frame = CGRect(x: 0, y: 0, width: max(0, bounds.width - clockSpace), height: bounds.height)
            clock.frame = CGRect(x: bounds.width - clockWidth, y: 0,
                                 width: clockWidth, height: bounds.height)
        }

        func configure(
            telemetry: StudioPlaybackTelemetry, duration: Double, offset: Double, label: String,
            readout: ((Double) -> String)?, seek: @escaping (Double) -> Void
        ) {
            self.seek = seek
            slider.setAccessibilityLabel(label)
            let limit = max(0.001, duration)
            if slider.maxValue != limit || (self.readout == nil) != (readout == nil) {
                slider.maxValue = limit
                clock.stringValue = readout?(duration) ?? ""
                clock.sizeToFit()
                clockWidth = readout == nil ? 0 : ceil(clock.frame.width) + 2
                needsLayout = true
            }
            clock.isHidden = readout == nil
            self.readout = readout
            sourceOffset = offset
            show(time: telemetry.frame.readoutTime)
            if self.telemetry !== telemetry {
                self.telemetry = telemetry
                subscription = telemetry.$frame.map(\.readoutTime).removeDuplicates().sink { [weak self] in
                    self?.show(time: $0)
                }
            }
        }

        private func show(time: Double) {
            guard !slider.tracking else { return }
            let position = min(slider.maxValue, max(0, time + sourceOffset))
            if slider.doubleValue != position { slider.doubleValue = position }
            updateClock(at: position)
        }

        private func updateClock(at position: Double) {
            guard let value = readout?(position), clock.stringValue != value else { return }
            clock.stringValue = value
        }

        @objc private func sliderMoved() {
            let position = slider.doubleValue
            updateClock(at: position)
            if slider.tracking { pendingSeek = position }
            else { seek?(position) }
        }

        private func finishTracking() {
            guard let position = pendingSeek else { return }
            pendingSeek = nil
            seek?(position)
        }
    }
}
