import Foundation

@main
struct CheckNativeMonitor {
    static func main() {
        let passBand = StudioProcessing.Band(type: "highpass", frequency: 30)
        let presenceBand = StudioProcessing.Band(frequency: 3200, gain: 1.6)
        var tone = StudioProcessing()
        tone.preset = "builtin/broadcast-safe"
        tone.strength = 0
        require(tone.effectiveEQ(presetBands: [passBand]) == [passBand],
                "Legacy strength zero must keep pass filters")
        tone.preset = "album-v1/clarity"
        require(tone.effectiveEQ(presetBands: [passBand, presenceBand]).isEmpty,
                "Curated strength zero must bypass preset bands")
        tone.strength = 150
        let active = tone.effectiveEQ(presetBands: [presenceBand])
        require(near(active.first?.gain, 2.4, tolerance: 0.0001), "Curated strength must scale EQ gains")
        tone.eqBypass = true
        require(tone.effectiveEQ(presetBands: [presenceBand]).isEmpty, "EQ bypass must clear active bands")

        for rate in [44_100.0, 48_000, 96_000] {
            var monitor = MonitorProcessor(rate: rate)
            monitor.update(LiveMonitorParameters(protection: false), immediately: true)
            _ = sine(&monitor, rate: rate, seconds: 2, frequency: 1_000, amplitude: pow(10, -23.0 / 20))
            require(monitor.reading.lufs == nil, "Short-term LUFS reported before three seconds")
            _ = sine(&monitor, rate: rate, seconds: 1, frequency: 1_000, amplitude: pow(10, -23.0 / 20))
            require(near(monitor.reading.lufs, -23, tolerance: 0.1), "Calibrated stereo loudness at \(rate)")
            require(near(monitor.reading.correlation, 1, tolerance: 0.0001), "In-phase correlation")
            let dominant = monitor.reading.spectrum.max { $0.decibels < $1.decibels }
            require(near(dominant?.frequency, 1_000, tolerance: 100), "Live spectrum at \(rate)")
        }

        let rate = 48_000.0
        var monitor = MonitorProcessor(rate: rate)
        monitor.update(LiveMonitorParameters(protection: false), immediately: true)
        let samplePeak = sine(&monitor, rate: rate, seconds: 3, frequency: rate / 4, amplitude: 1.41, phase: .pi / 4)
        require(samplePeak < 0, "Intersample fixture must have samples below full scale")
        require(near(monitor.reading.truePeak, 2.9, tolerance: 0.3), "Intersample peak was missed")
        let prior = monitor.reading.lufs
        monitor.resetMeasurements(peakOnly: true)
        require(monitor.reading.truePeak == nil && monitor.reading.lufs == prior, "Peak hold reset changed loudness")

        var independentMeter = MonitorMeter(rate: rate)
        let transientFrame = MonitorFrame(left: 1.1, right: 0, stereoLeft: 1.1, stereoRight: 0, preEQ: 0.55, postEQ: 0.55)
        for frame in 0..<Int(rate / 10) {
            independentMeter.measure(transientFrame, time: Double(frame) / rate)
        }
        let heldPeak = independentMeter.reading.truePeak
        independentMeter.resetClips()
        require(independentMeter.reading.clips.isEmpty && independentMeter.reading.truePeak == heldPeak,
                "Reset Clips affected the independent true-peak hold")
        independentMeter.measure(transientFrame, time: 0.1)
        require(independentMeter.reading.clipped == [true, false] && independentMeter.reading.clips == [0.1...0.1],
                "The first sample after reset did not record a clip")

        var visibleMeter = MonitorMeter(rate: rate)
        var hiddenMeter = MonitorMeter(rate: rate)
        hiddenMeter.setSpectrumEnabled(false)
        for frame in 0..<Int(rate * 3) {
            let time = Double(frame) / rate
            let sample = Float(0.2 * sin(2 * .pi * 1_000 * time))
            let input = MonitorFrame(left: sample, right: -sample,
                                     stereoLeft: sample, stereoRight: -sample, preEQ: 0, postEQ: 0)
            visibleMeter.measure(input, time: time)
            hiddenMeter.measure(input, time: time)
        }
        let expected = visibleMeter.reading
        let observed = hiddenMeter.reading
        require(!expected.spectrum.isEmpty && observed.spectrum.isEmpty &&
                observed.peaks == expected.peaks && observed.truePeak == expected.truePeak &&
                observed.lufs == expected.lufs && observed.correlation == expected.correlation,
                "Hiding the spectrum changed monitor measurements")
        hiddenMeter.setSpectrumEnabled(true)
        for frame in 0..<Int(rate / 10) {
            let time = Double(frame) / rate
            let sample = Float(0.2 * sin(2 * .pi * 1_000 * time))
            hiddenMeter.measure(.init(left: sample, right: sample, stereoLeft: sample, stereoRight: sample, preEQ: sample, postEQ: sample),
                                time: 3 + time)
        }
        let reopenedSpectrum = hiddenMeter.reading.spectrum.max { $0.decibels < $1.decibels }
        require(near(reopenedSpectrum?.frequency, 1_000, tolerance: 100),
                "Reopened EQ did not produce spectrum data from new audio")

        var mono = MonitorProcessor(rate: rate)
        mono.update(LiveMonitorParameters(mono: true, protection: false), immediately: true)
        _ = sine(&mono, rate: rate, seconds: 3, frequency: 440, amplitude: 0.12, invert: true)
        require(near(mono.reading.correlation, -1, tolerance: 0.0001), "Mono changed the stereo correlation source")
        require(mono.reading.lufs == nil && mono.reading.truePeak == nil, "Antiphase did not cancel in mono")

        var width = MonitorProcessor(rate: rate)
        width.update(LiveMonitorParameters(width: 1.5, protection: false), immediately: true)
        let widened = width.process(0.4, 0, time: 0)
        require(abs(widened.0 - 0.5) < 0.0001 && abs(widened.1 + 0.1) < 0.0001, "Stereo width matrix")

        let filter = StudioProcessing.Band(type: "peaking", frequency: 1_000, gain: -6, q: 1)
        let curve = NativeEQResponse(bands: [filter], rate: rate)
        require(near(curve.decibels(at: 1_000), -6, tolerance: 0.001), "EQ curve at center frequency")
        require(abs(curve.decibels(at: 30)) < 0.1, "EQ curve away from center frequency")

        var spectrumMonitor = MonitorProcessor(rate: rate)
        spectrumMonitor.update(LiveMonitorParameters(bands: [filter], protection: false), immediately: true)
        _ = sine(&spectrumMonitor, rate: rate, seconds: 1, frequency: 1_000, amplitude: 0.2)
        let response = spectrumMonitor.reading.spectrum.max { $0.preEQDecibels < $1.preEQDecibels }
        require(response.map { near($0.decibels - $0.preEQDecibels, -6, tolerance: 0.35) } == true,
                "Measured pre/post spectra must show the actual EQ cut")

        var limiter = MonitorProcessor(rate: rate)
        let ceiling = pow(10.0, -1.5 / 20), transient = 384, delay = 192
        var before = 0.0
        for frame in 0..<24_000 {
            let pair = frame == transient ? (1.6, -0.8) : (0.25, -0.125)
            let (l, r) = limiter.process(pair.0, pair.1, time: Double(frame) / rate)
            require(max(abs(l), abs(r)) <= ceiling + 0.000001, "Monitor limiter exceeded its ceiling")
            if frame == transient + delay - 64 { before = l }
            if frame == transient + delay { require(l > 0.8 && l == -2 * r, "Stereo-linked limiter") }
            if frame == 23_999 { require(l > 0.249, "Monitor limiter did not recover") }
        }
        require(before < 0.25, "Limiter failed to use the lookahead window")
        print("Native monitor math passed loudness, intersample peak, correlation, mono, width, and linked protection.")
    }

    private static func sine(_ monitor: inout MonitorProcessor, rate: Double, seconds: Int,
                             frequency: Double, amplitude: Double, phase: Double = 0,
                             invert: Bool = false) -> Double {
        var peak = 0.0
        for frame in 0..<Int(rate * Double(seconds)) {
            let time = Double(frame) / rate
            let sample = min(1, time / 0.01) * amplitude * sin(2 * .pi * frequency * time + phase)
            peak = max(peak, abs(sample))
            _ = monitor.process(sample, invert ? -sample : sample, time: time)
        }
        return 20 * log10(peak)
    }

    private static func near(_ value: Double?, _ expected: Double, tolerance: Double) -> Bool {
        value.map { abs($0 - expected) < tolerance } ?? false
    }

    private static func require(_ test: Bool, _ label: String) {
        if !test {
            FileHandle.standardError.write(Data("FAILED: \(label)\n".utf8))
            exit(1)
        }
    }
}
