import Foundation

struct LiveMonitorParameters: Equatable, Sendable {
    var bands: [StudioProcessing.Band] = []
    var width = 1.0
    var mono = false
    var protection = true
    var volume = 1.0
}

struct LiveMonitorReading: Sendable {
    struct SpectrumPoint: Equatable, Sendable {
        let frequency: Double
        let decibels: Double
        let preEQDecibels: Double
    }

    var peaks = [-90.0, -90.0]
    var lufs: Double?
    var truePeak: Double?
    var correlation: Double?
    var clipped = [false, false]
    var clips: [ClosedRange<Double>] = []
    var spectrum: [SpectrumPoint] = []
    var scopeSamples: [Float] = []
    var sampleRate = 48_000.0
    var failure: String?
}

struct MonitorFrame {
    let left: Float
    let right: Float
    let stereoLeft: Float
    let stereoRight: Float
    let preEQ: Float
    let postEQ: Float
}

struct NativeEQResponse {
    private let filters: [MonitorBiquad]
    private let rate: Double

    init(bands: [StudioProcessing.Band], rate: Double) {
        self.rate = rate
        filters = bands.compactMap { MonitorBiquad.band($0, rate: rate) }
    }

    func decibels(at frequency: Double) -> Double {
        let theta = 2 * .pi * min(frequency, rate / 2) / rate
        let c = cos(theta), s = sin(theta), c2 = cos(2 * theta), s2 = sin(2 * theta)
        return filters.reduce(0) { result, filter in
            let br = filter.b0 + filter.b1 * c + filter.b2 * c2
            let bi = filter.b1 * s + filter.b2 * s2
            let ar = 1 + filter.a1 * c + filter.a2 * c2
            let ai = filter.a1 * s + filter.a2 * s2
            return result + 10 * log10(max(1e-12, br * br + bi * bi) / max(1e-12, ar * ar + ai * ai))
        }
    }
}

private struct MonitorBiquad {
    let b0, b1, b2, a1, a2: Double
    var left1 = 0.0, left2 = 0.0, right1 = 0.0, right2 = 0.0

    init(_ b0: Double, _ b1: Double, _ b2: Double, _ a0: Double, _ a1: Double, _ a2: Double) {
        self.b0 = b0 / a0; self.b1 = b1 / a0; self.b2 = b2 / a0
        self.a1 = a1 / a0; self.a2 = a2 / a0
    }

    mutating func filter(_ left: Double, _ right: Double) -> (Double, Double) {
        let l = b0 * left + left1, r = b0 * right + right1
        left1 = b1 * left - a1 * l + left2; right1 = b1 * right - a1 * r + right2
        left2 = b2 * left - a2 * l; right2 = b2 * right - a2 * r
        return (l, r)
    }

    static func band(_ band: StudioProcessing.Band, rate: Double) -> MonitorBiquad? {
        guard band.enabled, band.frequency > 0, band.frequency < rate / 2, band.q > 0 else { return nil }
        let angle = 2 * Double.pi * band.frequency / rate
        let c = cos(angle), s = sin(angle), alpha = s / (2 * band.q)
        let gain = pow(10, band.gain / 40)
        switch band.type {
        case "lowshelf", "highshelf":
            let center = gain + 1, slope = (band.type == "lowshelf" ? 1 : -1) * (gain - 1)
            let damping = sqrt(2 * gain) * s / (2 * band.q)
            return Self(gain * (center - slope * c + damping), 2 * gain * (slope - center * c),
                        gain * (center - slope * c - damping), center + slope * c + damping,
                        -2 * (slope + center * c), center + slope * c - damping)
        case "lowpass":
            return Self((1 - c) / 2, 1 - c, (1 - c) / 2, 1 + alpha, -2 * c, 1 - alpha)
        case "highpass":
            return Self((1 + c) / 2, -(1 + c), (1 + c) / 2, 1 + alpha, -2 * c, 1 - alpha)
        case "notch", "bandreject":
            return Self(1, -2 * c, 1, 1 + alpha, -2 * c, 1 - alpha)
        case "bandpass":
            return Self(alpha, 0, -alpha, 1 + alpha, -2 * c, 1 - alpha)
        case "peaking", "peak", "bell":
            return Self(1 + alpha * gain, -2 * c, 1 - alpha * gain,
                        1 + alpha / gain, -2 * c, 1 - alpha / gain)
        default:
            return nil
        }
    }
}

struct MonitorProcessor {
    let rate: Double
    var parameters = LiveMonitorParameters()
    private var filters: [MonitorBiquad] = []
    private var previous: [MonitorBiquad] = []
    var transition = 0
    var width = 1.0, mono = 0.0, volume = 1.0
    private var limiter: MonitorLimiter
    private var meter: MonitorMeter

    init(rate: Double) {
        self.rate = rate
        limiter = MonitorLimiter(rate: rate)
        meter = MonitorMeter(rate: rate)
    }

    var reading: LiveMonitorReading { meter.reading }

    mutating func resetMeasurements(peakOnly: Bool) {
        meter.reset(peakOnly: peakOnly)
    }

    mutating func restoreLatches(_ reading: LiveMonitorReading) {
        meter.restoreLatches(reading)
    }

    mutating func update(_ value: LiveMonitorParameters, immediately: Bool = false) {
        if parameters.bands != value.bands {
            previous = filters
            filters = value.bands.compactMap { MonitorBiquad.band($0, rate: rate) }
            transition = immediately ? 0 : Int(rate * 0.018)
        }
        if parameters.protection != value.protection {
            limiter = MonitorLimiter(rate: rate)
        }
        if immediately {
            width = value.width
            mono = value.mono ? 1 : 0
            volume = value.volume
        }
        parameters = value
    }

    mutating func process(_ inputLeft: Double, _ inputRight: Double, time: Double) -> (Double, Double) {
        let frame = processFrame(inputLeft, inputRight)
        meter.measure(frame, time: time)
        return (Double(frame.left), Double(frame.right))
    }

    mutating func processFrame(_ inputLeft: Double, _ inputRight: Double) -> MonitorFrame {
        var l = inputLeft, r = inputRight
        for index in filters.indices { (l, r) = filters[index].filter(l, r) }
        if transition > 0 {
            var oldLeft = inputLeft, oldRight = inputRight
            for index in previous.indices { (oldLeft, oldRight) = previous[index].filter(oldLeft, oldRight) }
            let mix = Double(transition) / max(1, floor(rate * 0.018))
            l += (oldLeft - l) * mix; r += (oldRight - r) * mix
            transition -= 1
        }
        let smooth = 1 / max(1, rate * 0.008)
        width += (parameters.width - width) * smooth
        mono += ((parameters.mono ? 1 : 0) - mono) * smooth
        volume += (parameters.volume - volume) * smooth
        let postEQ = (l + r) * 0.5
        let mid = postEQ, side = (l - r) * 0.5 * width
        let stereoLeft = mid + side, stereoRight = mid - side
        l = (mid + side * (1 - mono)) * volume
        r = (mid - side * (1 - mono)) * volume
        if parameters.protection { (l, r) = limiter.process(l, r) }
        return MonitorFrame(left: Float(l), right: Float(r), stereoLeft: Float(stereoLeft), stereoRight: Float(stereoRight),
                            preEQ: Float((inputLeft + inputRight) * 0.5), postEQ: Float(postEQ))
    }
}

private struct MonitorLimiter {
    private static let ceiling = pow(10.0, -1.5 / 20)
    var left: [Double], right: [Double], peaks: [Double], times: [Int]
    var frame = 0, head = 0, tail = 0
    var gain = 1.0
    let delay: Int, size: Int, attack: Double, release: Double

    init(rate: Double) {
        delay = max(1, Int((rate * 0.004).rounded()))
        size = delay + 2
        left = Array(repeating: 0, count: delay); right = left
        peaks = Array(repeating: 0, count: size); times = Array(repeating: 0, count: size)
        attack = exp(-1 / (rate * 0.0006)); release = exp(-1 / (rate * 0.08))
    }

    mutating func process(_ l: Double, _ r: Double) -> (Double, Double) {
        let position = frame % delay
        let l0 = left[position], r0 = right[position]
        left[position] = l; right[position] = r
        let peak = max(abs(l), abs(r))
        if head != tail, times[head] < frame - delay { head = (head + 1) % size }
        while head != tail, peaks[(tail + size - 1) % size] <= peak { tail = (tail + size - 1) % size }
        peaks[tail] = peak; times[tail] = frame; tail = (tail + 1) % size
        let target = min(1, Self.ceiling / max(Double.leastNormalMagnitude, peaks[head]))
        gain = target + (gain - target) * (target < gain ? attack : release)
        let safe = min(gain, Self.ceiling / max(Double.leastNormalMagnitude, abs(l0), abs(r0)))
        frame += 1
        return (l0 * safe, r0 * safe)
    }
}

struct MonitorMeter {
    private static let phase0: [Double] = [14, 90, -161, 272, -487, 1125, 7964, -838, 390, -218, 122, -68]
    private static let phase1: [Double] = [-239, 240, -424, 730, -1364, 3810, 6388, -1641, 832, -477, 271, -155]
    private static let phases = [phase0, phase1, Array(phase1.reversed()), Array(phase0.reversed())]
    let rate: Double
    let reportFrames: Int
    private var shelf, highPass: MonitorBiquad
    private var power = Array(repeating: 0.0, count: 30)
    private var left = Array(repeating: 0.0, count: 5), right = Array(repeating: 0.0, count: 5)
    private var cross = Array(repeating: 0.0, count: 5)
    private var peakLeft = Array(repeating: 0.0, count: 24), peakRight = Array(repeating: 0.0, count: 24)
    private var cursor = 0, frame = 0, blocks = 0
    private var sum = 0.0, total = 0.0, a = 0.0, b = 0.0, ab = 0.0
    private var peak = 0.0, channelLeft = 0.0, channelRight = 0.0
    private var spectrum = MonitorSpectrum()
    private var spectrumEnabled = true
    private var spectrumFrames = 0
    var reading = LiveMonitorReading()

    init(rate: Double) {
        self.rate = rate
        reportFrames = max(1, Int((rate / 10).rounded()))
        let s = tan(.pi * 1681.974450955533 / rate), q = 0.7071752369554196
        let high = pow(10.0, 3.999843853973347 / 20), mid = pow(high, 0.4996667741545416)
        let d = 1 + s / q + s * s
        shelf = MonitorBiquad(high + mid * s / q + s * s, 2 * (s * s - high),
                              high - mid * s / q + s * s, d, 2 * (s * s - 1), 1 - s / q + s * s)
        let bass = tan(.pi * 38.13547087602444 / rate), r = 0.5003270373238773
        let p = 1 + bass / r + bass * bass
        highPass = MonitorBiquad(1, -2, 1, 1, 2 * (bass * bass - 1) / p, (1 - bass / r + bass * bass) / p)
        reading.sampleRate = rate
    }

    mutating func reset(peakOnly: Bool) {
        if !peakOnly {
            self = MonitorMeter(rate: rate)
        } else {
            reading.truePeak = nil
            peak = 0
            peakLeft = Array(repeating: 0, count: 24)
            peakRight = peakLeft
            cursor = 0
        }
    }

    mutating func restoreLatches(_ previous: LiveMonitorReading) {
        reading.truePeak = previous.truePeak
        peak = previous.truePeak.map { pow(10, $0 / 20) } ?? 0
        reading.clipped = previous.clipped
        reading.clips = previous.clips
    }

    mutating func resetClips() {
        reading.clipped = [false, false]
        reading.clips = []
        reading.peaks = [-90, -90]
        channelLeft = 0
        channelRight = 0
    }

    mutating func setSpectrumEnabled(_ enabled: Bool) {
        guard spectrumEnabled != enabled else { return }
        spectrumEnabled = enabled
        reading.spectrum = []
        reading.scopeSamples = []
        spectrumFrames = 0
        if enabled { spectrum = MonitorSpectrum() }
    }

    mutating func measure(_ sample: MonitorFrame, time: Double) {
        let l = Double(sample.left), r = Double(sample.right)
        let stereoLeft = Double(sample.stereoLeft), stereoRight = Double(sample.stereoRight)
        let (boostedL, boostedR) = shelf.filter(l, r)
        let (weightedL, weightedR) = highPass.filter(boostedL, boostedR)
        sum += weightedL * weightedL + weightedR * weightedR
        a += stereoLeft * stereoLeft; b += stereoRight * stereoRight; ab += stereoLeft * stereoRight
        peakLeft[cursor] = l; peakLeft[cursor + 12] = l
        peakRight[cursor] = r; peakRight[cursor + 12] = r
        cursor = (cursor + 1) % 12
        channelLeft = max(channelLeft, abs(l)); channelRight = max(channelRight, abs(r))
        if spectrumEnabled {
            spectrum.append(before: Double(sample.preEQ), after: Double(sample.postEQ))
            spectrumFrames += 1
            if spectrumFrames >= max(1, Int(rate / 20)) {
                reading.spectrum = spectrum.points(rate: rate)
                reading.scopeSamples = spectrum.scopeSamples()
                spectrumFrames = 0
            }
        }
        peak = max(peak, abs(l), abs(r))
        for phase in Self.phases {
            var interpolatedL = 0.0, interpolatedR = 0.0
            for index in 0..<12 {
                interpolatedL += phase[index] * peakLeft[cursor + index]
                interpolatedR += phase[index] * peakRight[cursor + index]
            }
            peak = max(peak, abs(interpolatedL) / 8192, abs(interpolatedR) / 8192)
        }
        if abs(l) >= 1 || abs(r) >= 1 {
            reading.clipped[0] = reading.clipped[0] || abs(l) >= 1
            reading.clipped[1] = reading.clipped[1] || abs(r) >= 1
            if let last = reading.clips.last, time >= last.lowerBound, time - last.upperBound <= 0.025 {
                reading.clips[reading.clips.count - 1] = last.lowerBound...max(time, last.upperBound)
            } else if reading.clips.count < 500 {
                reading.clips.append(time...time)
            }
        }
        frame += 1
        guard frame >= reportFrames else { return }
        let i = blocks % power.count, j = blocks % left.count
        total += sum - power[i]; power[i] = sum
        left[j] = a; right[j] = b; cross[j] = ab
        blocks += 1
        frame = 0; sum = 0; a = 0; b = 0; ab = 0
        let mean = max(0, total) / Double(power.count * reportFrames)
        let leftTotal = left.reduce(0, +), rightTotal = right.reduce(0, +)
        reading.peaks = [20 * log10(max(0.0000316, channelLeft)), 20 * log10(max(0.0000316, channelRight))]
        reading.lufs = blocks >= power.count && mean > 1e-12 ? -0.691 + 10 * log10(mean) : nil
        reading.truePeak = peak > 0 ? 20 * log10(peak) : nil
        reading.correlation = min(leftTotal, rightTotal) > Double(reportFrames * left.count) * 1e-10
            ? min(1, max(-1, cross.reduce(0, +) / sqrt(leftTotal * rightTotal))) : nil
        channelLeft = 0; channelRight = 0
    }
}

private struct MonitorSpectrum {
    private static let count = 2_048
    private static let window = (0..<count).map { index in
        let angle = 2 * Double.pi * Double(index) / Double(count - 1)
        return 0.5 - 0.5 * cos(angle)
    }
    private static let frequencies = (0..<64).map { 20 * pow(1000.0, Double($0) / 63) }
    private var before = Array(repeating: 0.0, count: MonitorSpectrum.count)
    private var after = Array(repeating: 0.0, count: MonitorSpectrum.count)
    private var position = 0

    mutating func append(before preEQ: Double, after postEQ: Double) {
        before[position] = preEQ
        after[position] = postEQ
        position = (position + 1) % Self.count
    }

    func scopeSamples() -> [Float] {
        (Self.count - 512 ..< Self.count).map { Float(after[(position + $0) % Self.count]) }
    }

    func points(rate: Double) -> [LiveMonitorReading.SpectrumPoint] {
        let count = Self.count
        let pre = Self.window.indices.map { before[(position + $0) % count] * Self.window[$0] }
        let post = Self.window.indices.map { after[(position + $0) % count] * Self.window[$0] }
        return Self.frequencies.filter { $0 < rate / 2 }.map { frequency in
            let coefficient = 2 * cos(2 * .pi * frequency / rate)
            func decibels(_ window: [Double]) -> Double {
                var last = 0.0, earlier = 0.0
                for sample in window {
                    let next = sample + coefficient * last - earlier
                    earlier = last
                    last = next
                }
                let power = max(1e-18, earlier * earlier + last * last - coefficient * last * earlier)
                return 10 * log10(power) + 20 * log10(4 / Double(count))
            }
            return .init(frequency: frequency, decibels: decibels(post), preEQDecibels: decibels(pre))
        }
    }
}
