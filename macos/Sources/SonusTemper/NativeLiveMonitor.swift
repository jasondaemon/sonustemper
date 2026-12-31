import AVFoundation
import Foundation
import os.signpost

@MainActor
final class NativeLiveMonitor {
    private let engine = AVAudioEngine()
    private let player: AVAudioPlayerNode
    private let stream: MonitorStream
    private var start = 0.0
    private var transport: UUID
    let duration: Double

    init(url: URL) throws {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard (1...2).contains(file.processingFormat.channelCount),
              let format = AVAudioFormat(standardFormatWithSampleRate: file.processingFormat.sampleRate, channels: 2)
        else { throw StudioError("Live Monitor requires mono or stereo PCM.") }
        let player = AVAudioPlayerNode()
        let request = UUID()
        self.player = player
        transport = request
        stream = MonitorStream(file: file, format: format, player: player, request: request)
        duration = Double(file.length) / format.sampleRate
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }

    var time: Double {
        guard player.isPlaying, let render = player.lastRenderTime,
              let time = player.playerTime(forNodeTime: render) else { return start }
        return min(duration, start + max(0, Double(time.sampleTime) / time.sampleRate))
    }

    func reading(at time: Double) -> LiveMonitorReading { stream.reading(at: time) }

    func setSpectrumEnabled(_ enabled: Bool) { stream.setSpectrumEnabled(enabled) }

    func update(_ parameters: LiveMonitorParameters) { stream.update(parameters) }

    func play(from seconds: Double) async throws {
        try Task.checkCancellation()
        stop()
        let token = transport
        start = min(duration, max(0, seconds))
        guard start < duration else { return }
        do {
            try await stream.start(at: start, request: token)
            try Task.checkCancellation()
            guard token == transport else { throw CancellationError() }
            engine.prepare()
            try engine.start()
            player.play()
        } catch {
            if token == transport { stop() }
            throw error
        }
    }

    func stop() {
        transport = UUID()
        start = time
        player.stop()
        engine.stop()
        stream.stop(at: start, request: transport)
    }

    func resetMeasurements(peakOnly: Bool, at time: Double) async -> LiveMonitorReading? {
        await stream.reset(peakOnly: peakOnly, at: time, request: transport)
    }
}

// The file, DSP and scheduler are confined to queue. The audio render thread
// consumes prepared buffers and sends only a refill notification back to it.
private final class MonitorStream: @unchecked Sendable {
    private struct ScheduledSamples {
        let start: Int
        let frames: [MonitorFrame]
    }

    private let queue = DispatchQueue(label: "SonusTemper.LiveMonitor", qos: .userInitiated)
    private let file: AVAudioFile
    private let format: AVAudioFormat
    private let player: AVAudioPlayerNode
    private var generation = 0
    private var processor: MonitorProcessor
    private var meter: MonitorMeter
    private var scheduledSamples: [ScheduledSamples] = []
    private var measuredFrame = 0
    private var failure: String?

    // Guard only published snapshots and requested work, never the DSP.
    private let stateLock = NSLock()
    private var snapshot = LiveMonitorReading()
    private var sampleQueued = false
    private var spectrumEnabled = true
    private var requestedParameters = LiveMonitorParameters()
    private var transportRequest: UUID

    init(file: AVAudioFile, format: AVAudioFormat, player: AVAudioPlayerNode, request: UUID) {
        self.file = file
        self.format = format
        self.player = player
        transportRequest = request
        processor = MonitorProcessor(rate: format.sampleRate)
        meter = MonitorMeter(rate: format.sampleRate)
        snapshot = meter.reading
    }

    func update(_ value: LiveMonitorParameters) {
        stateLock.withLock { requestedParameters = value }
    }

    func setSpectrumEnabled(_ enabled: Bool) {
        stateLock.withLock { spectrumEnabled = enabled }
    }

    func stop(at time: Double, request: UUID) {
        stateLock.withLock { transportRequest = request }
        queue.async { [self] in
            generation += 1
            // A refill could have finished after the main thread stopped the node.
            // Flush it here before a later start schedules its first buffer.
            player.stop()
            measure(through: frame(at: time))
            _ = publishReading()
        }
    }

    func start(at time: Double, request: UUID) async throws {
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    try checkTransport(request)
                    generation += 1
                    file.framePosition = AVAudioFramePosition(frame(at: time))
                    let latches = meter.reading
                    processor = MonitorProcessor(rate: format.sampleRate)
                    meter = MonitorMeter(rate: format.sampleRate)
                    meter.restoreLatches(latches)
                    scheduledSamples.removeAll(keepingCapacity: true)
                    measuredFrame = Int(file.framePosition)
                    failure = nil
                    processor.update(stateLock.withLock { requestedParameters }, immediately: true)
                    for _ in 0..<3 {
                        try checkTransport(request)
                        try enqueue(generation)
                    }
                    _ = publishReading()
                    completion.resume()
                } catch {
                    completion.resume(throwing: error)
                }
            }
        }
    }

    private func checkTransport(_ request: UUID) throws {
        guard stateLock.withLock({ transportRequest == request }) else { throw CancellationError() }
    }

    func reading(at time: Double) -> LiveMonitorReading {
        let (reading, shouldSchedule) = stateLock.withLock {
            let shouldSchedule = !sampleQueued
            if shouldSchedule { sampleQueued = true }
            return (snapshot, shouldSchedule)
        }
        if shouldSchedule {
            queue.async { [self] in
                measure(through: frame(at: time))
                _ = publishReading()
                stateLock.withLock { sampleQueued = false }
            }
        }
        return reading
    }

    func reset(peakOnly: Bool, at time: Double, request: UUID) async -> LiveMonitorReading? {
        await withCheckedContinuation { completion in
            queue.async { [self] in
                guard stateLock.withLock({ transportRequest == request }) else {
                    completion.resume(returning: nil)
                    return
                }
                measure(through: frame(at: time))
                if peakOnly { meter.reset(peakOnly: true) } else { meter.resetClips() }
                completion.resume(returning: publishReading())
            }
        }
    }

    private func frame(at time: Double) -> Int { Int(time * format.sampleRate) }

    private func publishReading() -> LiveMonitorReading {
        var reading = meter.reading
        reading.failure = failure
        stateLock.withLock { snapshot = reading }
        return reading
    }

    // Rendering ahead keeps output continuous. Measure only samples already
    // reached by the playback clock, including when a reset lands mid-buffer.
    private func measure(through end: Int) {
        let trace = OSSignpostID(log: studioPlaybackTrace)
        os_signpost(.begin, log: studioPlaybackTrace, name: "Monitor measure", signpostID: trace)
        defer { os_signpost(.end, log: studioPlaybackTrace, name: "Monitor measure", signpostID: trace) }
        meter.setSpectrumEnabled(stateLock.withLock { spectrumEnabled })
        while let block = scheduledSamples.first {
            let start = max(block.start, measuredFrame)
            let blockEnd = block.start + block.frames.count
            let stop = min(end, blockEnd)
            guard stop > start else { return }
            for index in start..<stop {
                meter.measure(block.frames[index - block.start], time: Double(index) / format.sampleRate)
            }
            measuredFrame = stop
            if stop == blockEnd { scheduledSamples.removeFirst() }
        }
    }

    private func enqueue(_ active: Int) throws {
        guard active == generation, file.framePosition < file.length else { return }
        let trace = OSSignpostID(log: studioPlaybackTrace)
        os_signpost(.begin, log: studioPlaybackTrace, name: "Monitor refill", signpostID: trace)
        defer { os_signpost(.end, log: studioPlaybackTrace, name: "Monitor refill", signpostID: trace) }
        let latest = stateLock.withLock { requestedParameters }
        if processor.parameters != latest { processor.update(latest) }
        let position = file.framePosition
        let count = AVAudioFrameCount(min(2_048, file.length - position))
        guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let channels = output.floatChannelData else {
            throw StudioError("Live Monitor could not allocate an audio buffer.")
        }
        try file.read(into: input, frameCount: count)
        guard let samples = input.floatChannelData, input.frameLength > 0 else { return }
        let inputRight = samples[input.format.channelCount == 1 ? 0 : 1]
        output.frameLength = input.frameLength
        var readings: [MonitorFrame] = []
        readings.reserveCapacity(Int(input.frameLength))
        for frame in 0..<Int(input.frameLength) {
            let l = Double(samples[0][frame]), r = Double(inputRight[frame])
            let sample = processor.processFrame(l.isFinite ? l : 0, r.isFinite ? r : 0)
            channels[0][frame] = sample.left
            channels[1][frame] = sample.right
            readings.append(sample)
        }
        scheduledSamples.append(ScheduledSamples(start: Int(position), frames: readings))
        if scheduledSamples.count > 64, let oldest = scheduledSamples.first {
            measure(through: oldest.start + oldest.frames.count)
        }
        player.scheduleBuffer(output, at: nil, options: [], completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let queue = self?.queue else { return }
            let queuedAt = DispatchTime.now().uptimeNanoseconds
            queue.async { [weak self] in
                guard let self else { return }
                let microseconds = (DispatchTime.now().uptimeNanoseconds - queuedAt) / 1_000
                os_signpost(.event, log: studioPlaybackTrace, name: "Monitor refill queue wait",
                            "%{public}llu microseconds", microseconds)
                do {
                    try self.enqueue(active)
                } catch {
                    self.failure = error.localizedDescription
                    self.generation += 1
                    _ = self.publishReading()
                }
            }
        }
    }
}
