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
        #if WASLORA_STEMS
        let separator = job.tool == .karaoke || job.tool == .mix ? try StemMixer(job) : nil
        #endif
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
            #if WASLORA_STEMS
            if let separator, let file = writer {
                count += try separator.append(samples, to: file)
                continue
            }
            #endif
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
        #if WASLORA_STEMS
        if let separator, let file = writer { count += try separator.finish(to: file) }
        #endif
        writer = nil
        guard reader.status == .completed, count > 0 else { throw reader.error ?? invalidMedia }
        #if !WASLORA_STEMS
        if (job.tool == .karaoke || job.tool == .mix) && sideEnergy / Double(count) < 0.00000001 {
            throw WasloraError("هذا التسجيل أحادي. اختر تسجيل ستيريو مختلفًا.", "Choose a stereo recording with distinct channels.")
        }
        #endif
        if preview { keep = true; return temporary }
        return try WasloraFiles.commitTemporaryFile(temporary, named: source.deletingPathExtension().lastPathComponent + " - " + job.tool.label + ".wav")
    }
}

#if WASLORA_STEMS
/// Bound memory to one four-second window plus half a second of context on each side.
private final class StemMixer {
    let engine: OpaquePointer
    let voice: Float
    let backing: Float
    let core = 4 * 44100
    let margin = 22050
    var pending = [Float]()
    var prefix = 0
    init(_ job: StudioJob) throws {
        guard let vocals = Bundle.main.path(forResource: "vocals.fp16", ofType: "onnx"),
              let music = Bundle.main.path(forResource: "accompaniment.fp16", ofType: "onnx") else {
            throw WasloraError("نموذج فصل الغناء غير موجود.", "Missing vocal separation model.")
        }
        let instance: OpaquePointer? = vocals.withCString { a in
            music.withCString { b in
                "cpu".withCString { provider in
                    var config = SherpaOnnxOfflineSourceSeparationConfig()
                    config.model.spleeter.vocals = a
                    config.model.spleeter.accompaniment = b
                    config.model.num_threads = 2
                    config.model.provider = provider
                    return SherpaOnnxCreateOfflineSourceSeparation(&config)
                }
            }
        }
        guard let instance else { throw invalidMedia }
        engine = instance
        voice = job.tool == .karaoke ? 0 : job.voice
        backing = job.tool == .karaoke ? 1 : job.music
    }
    deinit { SherpaOnnxDestroyOfflineSourceSeparation(engine) }

    func append(_ block: [Float], to file: AVAudioFile) throws -> Int {
        pending.append(contentsOf: block)
        var written = 0
        while pending.count / 2 >= prefix + core + margin {
            written += try write(core, to: file)
        }
        return written
    }

    func finish(to file: AVAudioFile) throws -> Int {
        let count = pending.count / 2 - prefix
        return count > 0 ? try write(count, to: file) : 0
    }

    func write(_ frames: Int, to file: AVAudioFile) throws -> Int {
        try Task.checkCancellation()
        let available = min(pending.count / 2, prefix + frames + margin)
        let length = max(available, 44100)
        var batch = [Float](repeating: 0, count: length * 2)
        for n in 0..<available {
            batch[n] = pending[2 * n]
            batch[n + length] = pending[2 * n + 1]
        }
        let result = batch.withUnsafeBufferPointer { data in
            let inputs: [UnsafePointer<Float>?] = [data.baseAddress!, data.baseAddress! + length]
            return inputs.withUnsafeBufferPointer {
                SherpaOnnxOfflineSourceSeparationProcess(engine, $0.baseAddress, 2, Int32(length), 44100)
            }
        }
        guard let result else { throw invalidMedia }
        defer { SherpaOnnxDestroySourceSeparationOutput(result) }
        guard result.pointee.num_stems == 2, result.pointee.sample_rate == 44100,
              let stems = result.pointee.stems, stems[0].num_channels == 2, stems[1].num_channels == 2,
              Int(min(stems[0].n, stems[1].n)) >= prefix + frames,
              let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames)),
              let channels = pcm.floatChannelData else { throw invalidMedia }
        for c in 0..<2 {
            guard let a = stems[0].samples[c], let b = stems[1].samples[c] else { throw invalidMedia }
            for n in 0..<frames {
                let value = voice * a[n + prefix] + backing * b[n + prefix]
                channels[c][n] = min(1, max(-1, value))
            }
        }
        pcm.frameLength = AVAudioFrameCount(frames)
        try file.write(from: pcm)
        let consumed = prefix + frames
        prefix = min(margin, consumed)
        pending.removeFirst((consumed - prefix) * 2)
        return frames
    }
}
#endif
