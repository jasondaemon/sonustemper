import AVFoundation
import Foundation

struct AudioWaveform: Sendable {
    struct Peak: Sendable {
        var low = Float.infinity
        var high = -Float.infinity

        mutating func include(_ sample: Float) {
            if sample.isFinite {
                low = min(low, sample)
                high = max(high, sample)
            }
        }
    }

    let displayID = UUID()
    let peaks: [Peak]

    private struct Identity: Hashable {
        let url: URL
        let inode: UInt64
        let device: UInt64
        let size: UInt64
        let modified: Date
        let created: Date

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let inode = attributes[.systemFileNumber] as? NSNumber,
                  let device = attributes[.systemNumber] as? NSNumber,
                  let size = attributes[.size] as? NSNumber,
                  let modified = attributes[.modificationDate] as? Date,
                  let created = attributes[.creationDate] as? Date else { return nil }
            self.url = url
            self.inode = inode.uint64Value
            self.device = device.uint64Value
            self.size = size.uint64Value
            self.modified = modified
            self.created = created
        }
    }

    private final class CacheKey: NSObject {
        let identity: Identity

        init(_ identity: Identity) { self.identity = identity }

        override var hash: Int { identity.hashValue }
        override func isEqual(_ object: Any?) -> Bool {
            (object as? CacheKey)?.identity == identity
        }
    }

    private final class CachedWaveform {
        let waveform: AudioWaveform
        init(_ waveform: AudioWaveform) { self.waveform = waveform }
    }

    // NSCache synchronizes independent decoders and evicts scans under pressure.
    private static let cache: NSCache<CacheKey, CachedWaveform> = {
        let cache = NSCache<CacheKey, CachedWaveform>()
        cache.countLimit = 128
        return cache
    }()

    static func load(_ url: URL) async throws -> Self {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) { try read(url) }
        return try await withTaskCancellationHandler {
            let waveform = try await worker.value
            try Task.checkCancellation()
            return waveform
        } onCancel: {
            worker.cancel()
        }
    }

    static func read(_ url: URL) throws -> Self {
        try Task.checkCancellation()
        let path = url.standardizedFileURL.resolvingSymlinksInPath()
        let identity = Identity(path)
        if let identity, let cached = cache.object(forKey: CacheKey(identity)) {
            return cached.waveform
        }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let length = file.length
        guard length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384) else {
            throw StudioError("This WAV contains no readable audio.")
        }
        let binCount = min(1_000, Int(length))
        var peaks = Array(repeating: Peak(), count: binCount)
        var offset: AVAudioFramePosition = 0
        while offset < length {
            try Task.checkCancellation()
            let frames = min(AVAudioFramePosition(buffer.frameCapacity), length - offset)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(frames))
            let count = Int(buffer.frameLength)
            guard count > 0, let channels = buffer.floatChannelData else { break }
            for index in 0..<count {
                let frame = offset + AVAudioFramePosition(index)
                let bin = min(binCount - 1, Int(Double(frame) / Double(length) * Double(binCount)))
                for channel in 0..<Int(buffer.format.channelCount) {
                    peaks[bin].include(channels[channel][index])
                }
            }
            offset += AVAudioFramePosition(count)
        }
        guard offset == length else {
            throw StudioError("The WAV ended before its declared length.")
        }
        try Task.checkCancellation()
        let waveform = Self(peaks: peaks)
        if let identity, Identity(path) == identity {
            cache.setObject(CachedWaveform(waveform), forKey: CacheKey(identity))
        }
        return waveform
    }
}
