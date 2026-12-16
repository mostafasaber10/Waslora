import AVFoundation
import Foundation

enum AudioEffects {
    static func process(_ job: StudioJob, source: URL, preview: Bool) async throws -> URL {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw invalidMedia }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        guard reader.canAdd(output) else { throw invalidMedia }
        reader.add(output)
        if preview { reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 10, preferredTimescale: 44100)) }
        guard reader.startReading() else { throw reader.error ?? invalidMedia }
        defer { reader.cancelReading() }
        let temporary = WasloraFiles.temporary("wav")
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: temporary) } }
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        var wav = settings
        wav[AVLinearPCMIsFloatKey] = false
        wav[AVLinearPCMBitDepthKey] = 16
        var writer: AVAudioFile? = try AVAudioFile(forWriting: temporary, settings: wav,
                                                  commonFormat: .pcmFormatFloat32, interleaved: false)
        var last = [Float](repeating: 0, count: 2)
        var filtered = last
        var amplitude: Float = 0
        var silent = 0
        var count = 0
        var sideEnergy: Double = 0
        while let block = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let data = CMSampleBufferGetDataBuffer(block) else { throw invalidMedia }
            let bytes = CMBlockBufferGetDataLength(data)
            guard bytes > 0 && bytes % 8 == 0 else { throw invalidMedia }
            let frames = bytes / 8
            var samples = [Float](repeating: 0, count: frames * 2)
            let status = samples.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes, destination: $0.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                  let channels = buffer.floatChannelData else { throw invalidMedia }
            var used = 0
            for i in 0..<frames {
                let left = samples[2 * i], right = samples[2 * i + 1]
                let peak = max(abs(left), abs(right))
                amplitude = max(peak, amplitude * 0.999)
                switch job.tool {
                case .cutSilence:
                    silent = amplitude < 0.008 ? silent + 1 : 0
                    if silent > 11025 { continue }
                    channels[0][used] = left
                    channels[1][used] = right
                case .denoise:
                    let gain = min(1, max(0.06, (amplitude - 0.004) * 55))
                    for channel in 0..<2 {
                        let input = samples[2 * i + channel]
                        filtered[channel] = 0.984 * (filtered[channel] + input - last[channel])
                        last[channel] = input
                        channels[channel][used] = max(-1, min(1, filtered[channel] * gain))
                    }
                default:
                    // Stereo centre cancellation attenuates centred vocals as well as other centred sounds.
                    let centre = (left + right) * 0.5
                    let side = (left - right) * 0.5
                    sideEnergy += Double(side * side)
                    let vocal = job.tool == .karaoke ? 0 : centre * job.voice
                    let backing = job.tool == .karaoke ? side : side * job.music
                    channels[0][used] = min(1, max(-1, vocal + backing))
                    // Avoid a silent mono downmix when only the side signal is selected.
                    channels[1][used] = job.tool == .karaoke || job.voice == 0
                        ? channels[0][used] : min(1, max(-1, vocal - backing))
                }
                used += 1
            }
            if used > 0 {
                buffer.frameLength = AVAudioFrameCount(used)
                try writer?.write(from: buffer)
                count += used
            }
        }
        writer = nil
        guard reader.status == .completed, count > 0 else { throw reader.error ?? invalidMedia }
        if (job.tool == .karaoke || job.tool == .mix) && sideEnergy / Double(count) < 0.00000001 {
            throw WasloraError("هذا التسجيل أحادي. اختر تسجيل ستيريو مختلفًا.", "Choose a stereo recording with distinct channels.")
        }
        if preview { keep = true; return temporary }
        return try WasloraFiles.commitTemporaryFile(temporary, named: source.deletingPathExtension().lastPathComponent + " - " + job.tool.label + ".wav")
    }
}
