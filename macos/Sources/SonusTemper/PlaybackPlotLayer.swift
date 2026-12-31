import AppKit
import Combine
import QuartzCore
import SwiftUI

// Playback changes pixels within this view's bounds without publishing SwiftUI state.
@MainActor
struct PlaybackPlotLayer: NSViewRepresentable {
    enum Plot: Equatable {
        case cursor(range: ClosedRange<Double>, offset: Double, clamp: Bool, preview: Double?)
        case spectrum(inset: CGFloat, preEQ: Bool = false)
    }

    let telemetry: StudioPlaybackTelemetry
    let plot: Plot
    let color: NSColor
    let lineWidth: CGFloat

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.configure(telemetry: telemetry, plot: plot, color: color, lineWidth: lineWidth)
    }

    final class Surface: NSView {
        private let line = CAShapeLayer()
        private weak var telemetry: StudioPlaybackTelemetry?
        private var subscription: AnyCancellable?
        private var plot = Plot.spectrum(inset: 0)
        private var color = NSColor.labelColor
        private var lineWidth: CGFloat = 1
        private var spectrum: [LiveMonitorReading.SpectrumPoint] = []
        private var lastSize: CGSize?
        private var lastCursorTime: Double?

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.addSublayer(line)
            line.fillColor = nil
        }

        required init?(coder: NSCoder) { return nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            if let frame = telemetry?.frame, lastSize != bounds.size { render(frame, force: true) }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            if let frame = telemetry?.frame { render(frame, force: true) }
        }

        func configure(telemetry: StudioPlaybackTelemetry, plot: Plot, color: NSColor, lineWidth: CGFloat) {
            let changed = self.plot != plot || self.color != color || self.lineWidth != lineWidth
            self.plot = plot
            self.color = color
            self.lineWidth = lineWidth
            if self.telemetry !== telemetry {
                self.telemetry = telemetry
                render(telemetry.frame, force: true)
                subscription = telemetry.$frame.sink { [weak self] in self?.render($0) }
            } else if changed {
                render(telemetry.frame, force: true)
            }
        }

        private func render(_ frame: StudioPlaybackTelemetry.Frame, force: Bool = false) {
            let size = bounds.size
            guard size.width > 0, size.height > 0 else { return }
            let resized = lastSize != size
            let refresh = force || resized
            switch plot {
            case let .cursor(range, offset, clamp, preview):
                let time = (preview ?? frame.time) + offset
                guard refresh || time != lastCursorTime else { return }
                lastCursorTime = time
                updateLayer(size: size, refresh: refresh) {
                    if refresh {
                        let path = CGMutablePath()
                        path.move(to: CGPoint(x: lineWidth / 2, y: 0))
                        path.addLine(to: CGPoint(x: lineWidth / 2, y: size.height))
                        line.path = path
                    }
                    line.isHidden = !clamp && !range.contains(time)
                    let span = max(0.001, range.upperBound - range.lowerBound)
                    let fraction = min(1, max(0, (time - range.lowerBound) / span))
                    line.setAffineTransform(CGAffineTransform(
                        translationX: max(0, size.width - lineWidth) * CGFloat(fraction), y: 0
                    ))
                }
            case let .spectrum(inset, preEQ):
                let points = frame.monitorReading?.spectrum ?? []
                guard refresh || spectrum != points else { return }
                spectrum = points
                updateLayer(size: size, refresh: refresh) {
                    line.setAffineTransform(.identity)
                    line.isHidden = points.isEmpty
                    let width = max(1, size.width - inset * 2)
                    let height = max(1, size.height - inset * 2)
                    let path = CGMutablePath()
                    var lastPoint: CGPoint?
                    for bin in points {
                        let fraction = min(1, max(0, log(bin.frequency / 20) / log(1000)))
                        let decibels = preEQ ? bin.preEQDecibels : bin.decibels
                        let level = min(1, max(0, (decibels + 90) / 90))
                        let point = CGPoint(x: inset + width * CGFloat(fraction),
                                            y: inset + height * CGFloat(level))
                        if let lastPoint {
                            let middle = (lastPoint.x + point.x) / 2
                            path.addCurve(to: point, control1: CGPoint(x: middle, y: lastPoint.y),
                                          control2: CGPoint(x: middle, y: point.y))
                        } else {
                            path.move(to: point)
                        }
                        lastPoint = point
                    }
                    let previous = line.presentation()?.path ?? line.path
                    line.path = path
                    if !refresh, !points.isEmpty, let previous, !previous.isEmpty,
                       !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                        let transition = CABasicAnimation(keyPath: "path")
                        transition.fromValue = previous
                        transition.duration = 0.065
                        line.add(transition, forKey: "spectrumPath")
                    } else {
                        line.removeAnimation(forKey: "spectrumPath")
                    }
                }
            }
        }

        private func updateLayer(size: CGSize, refresh: Bool, draw: () -> Void) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if refresh {
                lastSize = size
                line.setAffineTransform(.identity)
                line.frame = CGRect(origin: .zero, size: size)
                line.lineWidth = lineWidth
                effectiveAppearance.performAsCurrentDrawingAppearance {
                    self.line.strokeColor = self.color.cgColor
                }
            }
            draw()
            CATransaction.commit()
        }
    }
}
