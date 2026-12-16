import Foundation
import AVFoundation
import Vision
import CoreImage

enum StudioTool: String, CaseIterable, Identifiable {
    case extract, silent, replace, trim, merge, compress, enhance, backdrop
    case denoise, cutSilence, karaoke, mix, ringtone, captions
    var id: String { rawValue }
    var label: String {
        switch self {
        case .extract: return tr("استخراج الصوت بالجملة", "Batch audio extraction")
        case .silent: return tr("فيديو بدون صوت", "Mute video")
        case .replace: return tr("تغيير صوت الفيديو", "Replace soundtrack")
        case .trim: return tr("قص الفيديو أو الصوت", "Trim video or audio")
        case .merge: return tr("دمج الفيديوهات", "Merge videos")
        case .compress: return tr("ضغط الفيديو", "Compress video")
        case .enhance: return tr("تحسين الصورة", "Enhance video")
        case .backdrop: return tr("تغيير الخلفية", "Replace background")
        case .denoise: return tr("تقليل الضوضاء", "Reduce noise")
        case .cutSilence: return tr("حذف فترات الصمت", "Cut silence")
        case .karaoke: return tr("كاريوكي · إزالة الغناء", "Karaoke · remove vocals")
        case .mix: return tr("مزج الغناء والموسيقى", "Mix vocals and music")
        case .ringtone: return tr("نغمة رنين", "Ringtone")
        case .captions: return tr("تفريغ الكلام وترجمته كتابةً", "Transcribe and caption")
        }
    }
    var requiresVideo: Bool { [.silent, .replace, .merge, .compress, .enhance, .backdrop].contains(self) }
    var multiple: Bool { self == .merge || self == .extract }
    var hasRange: Bool { self == .trim || self == .ringtone }
    var audioEffect: Bool { [.denoise, .cutSilence, .karaoke, .mix].contains(self) }
}

struct StudioJob {
    var tool = StudioTool.extract
    var files: [URL] = []
    var extra: URL?
    var start = 0.0
    var end = 0.0
    var megabytes = 25.0
    var voice: Float = 1
    var music: Float = 1
    var language = "ar-EG"
    var background: URL?

    func render(preview: Bool) async throws -> URL {
        guard let source = files.first else { throw WasloraError("اختر ملفًا أولًا.", "Choose a file first.") }
        let scoped = (files + [extra, background].compactMap { $0 }).filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        if tool.audioEffect {
            return try await AudioEffects.process(self, source: source, preview: preview)
        }
        let composition = AVMutableComposition()
        let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var canvas = CGSize.zero
        var cursor = CMTime.zero
        var hasAudio = false
        var hasVideo = false
        let audioOnly = tool == .extract || tool == .ringtone
        for url in files {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            let from = tool.hasRange ? start : 0
            let to = tool.hasRange && end > 0 ? min(end, duration.seconds) : duration.seconds
            var length = to - from
            if tool == .ringtone { length = min(length, 30) }
            if preview { length = min(length, 10 - cursor.seconds) }
            guard duration.seconds.isFinite, from >= 0, length.isFinite, length > 0 else {
                throw WasloraError("راجع وقت البداية والنهاية.", "Check the start and end times.")
            }
            let range = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 60000),
                                    duration: CMTime(seconds: length, preferredTimescale: 60000))
            if !audioOnly, let original = try await asset.loadTracks(withMediaType: .video).first, let video {
                let transform = try await original.load(.preferredTransform)
                let size = try await original.load(.naturalSize)
                try video.insertTimeRange(range, of: original, at: cursor)
                hasVideo = true
                if tool == .merge {
                    let rectangle = CGRect(origin: .zero, size: size).applying(transform).standardized
                    guard rectangle.width > 0, rectangle.height > 0 else { throw invalidMedia }
                    if canvas == .zero { canvas = rectangle.size }
                    let scale = min(canvas.width / rectangle.width, canvas.height / rectangle.height)
                    let offset = CGAffineTransform(translationX: -rectangle.minX, y: -rectangle.minY)
                    let fit = CGAffineTransform(scaleX: scale, y: scale)
                    let center = CGAffineTransform(translationX: (canvas.width - rectangle.width * scale) / 2,
                                                   y: (canvas.height - rectangle.height * scale) / 2)
                    let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: video)
                    layer.setTransform(transform.concatenating(offset).concatenating(fit).concatenating(center), at: cursor)
                    let instruction = AVMutableVideoCompositionInstruction()
                    instruction.timeRange = CMTimeRange(start: cursor, duration: range.duration)
                    instruction.layerInstructions = [layer]
                    instructions.append(instruction)
                } else {
                    video.preferredTransform = transform
                }
            } else if tool.requiresVideo { throw invalidMedia }
            if tool != .silent, tool != .replace, let audio,
               let original = try await asset.loadTracks(withMediaType: .audio).first {
                let audioRange = CMTimeRangeGetIntersection(range, otherRange: try await original.load(.timeRange))
                if audioRange.duration.seconds > 0 {
                    try audio.insertTimeRange(audioRange, of: original, at: cursor + (audioRange.start - range.start))
                    hasAudio = true
                }
            }
            cursor = cursor + range.duration
            if preview && cursor.seconds >= 9.999 { break }
        }
        if tool == .replace {
            guard let extra, let audio else { throw WasloraError("اختر ملف الصوت البديل.", "Choose a replacement audio file.") }
            let soundtrack = AVURLAsset(url: extra)
            guard let track = try await soundtrack.loadTracks(withMediaType: .audio).first else { throw invalidMedia }
            let available = try await track.load(.timeRange)
            guard available.duration.seconds > 0 else { throw invalidMedia }
            let length = CMTimeMinimum(available.duration, cursor)
            try audio.insertTimeRange(CMTimeRange(start: available.start, duration: length), of: track, at: .zero)
            hasAudio = true
        }
        if !hasAudio, let audio { composition.removeTrack(audio) }
        if !hasVideo, let video { composition.removeTrack(video) }
        guard hasVideo || hasAudio else { throw invalidMedia }
        let type: AVFileType = hasVideo ? .mp4 : .m4a
        let ext = hasVideo ? "mp4" : "m4a"
        let output = WasloraFiles.temporary(ext)
        var saved = false
        defer { if !saved { try? FileManager.default.removeItem(at: output) } }
        let presets: [String]
        if tool == .compress {
            presets = [AVAssetExportPresetHighestQuality, AVAssetExportPreset1920x1080,
                       AVAssetExportPreset1280x720, AVAssetExportPreset960x540, AVAssetExportPreset640x480, AVAssetExportPresetLowQuality]
        } else if !hasVideo { presets = [AVAssetExportPresetAppleM4A] }
        else if [.silent, .trim, .replace].contains(tool) { presets = [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] }
        else { presets = [AVAssetExportPresetHighestQuality] }
        let limit = Int64(megabytes * 1_000_000)
        for preset in presets {
            try Task.checkCancellation()
            guard let export = AVAssetExportSession(asset: composition, presetName: preset),
                  export.supportedFileTypes.contains(type) else { continue }
            if tool == .merge {
                let layout = AVMutableVideoComposition()
                layout.renderSize = canvas
                layout.frameDuration = CMTime(value: 1, timescale: 30)
                layout.instructions = instructions
                export.videoComposition = layout
            }
            if tool == .backdrop || tool == .enhance {
                export.videoComposition = try filteredVideo(composition)
            }
            if tool == .compress { export.fileLengthLimit = limit }
            export.outputURL = output
            export.outputFileType = type
            export.shouldOptimizeForNetworkUse = true
            await export.export()
            let size = WasloraFiles.size(output)
            if export.status == .completed, size > 0, tool != .compress || size <= limit {
                let check = AVURLAsset(url: output)
                let actual = try await check.load(.duration)
                let expected = hasVideo ? cursor : composition.duration
                guard actual.seconds.isFinite, actual.seconds > 0, actual.seconds >= expected.seconds - 0.3,
                      !(try await check.loadTracks(withMediaType: hasVideo ? .video : .audio)).isEmpty else {
                    throw invalidMedia
                }
                if tool == .silent, !(try await check.loadTracks(withMediaType: .audio)).isEmpty { throw invalidMedia }
                if preview { saved = true; return output }
                let name = source.deletingPathExtension().lastPathComponent + " - " + tool.label + "." + ext
                return try WasloraFiles.commitTemporaryFile(output, named: name)
            }
            try? FileManager.default.removeItem(at: output)
            if preset == presets.last, tool != .compress, let error = export.error { throw error }
        }
        throw WasloraError("تعذّر التصدير. تحقق من الصيغة والحجم المطلوب.", "Export failed. Check the format and requested size.")
    }

    private func filteredVideo(_ asset: AVAsset) throws -> AVVideoComposition {
        let backdrop = background.flatMap { CIImage(contentsOf: $0, options: [.applyOrientationProperty: true]) }
        if tool == .backdrop && backdrop == nil {
            throw WasloraError("اختر صورة للخلفية.", "Choose a background image.")
        }
        return AVVideoComposition(asset: asset, applyingCIFiltersWithHandler: { frame in
            let input = frame.sourceImage
            let bounds = input.extent
            do {
                let output: CIImage
                if let backdrop {
                    let request = VNGeneratePersonSegmentationRequest()
                    request.qualityLevel = .balanced
                    request.outputPixelFormat = kCVPixelFormatType_OneComponent8
                    try VNImageRequestHandler(ciImage: input, options: [:]).perform([request])
                    guard let mask = request.results?.first else { throw invalidMedia }
                    let matte = CIImage(cvPixelBuffer: mask.pixelBuffer)
                    let scaled = matte.transformed(by: CGAffineTransform(scaleX: bounds.width / matte.extent.width,
                                                                         y: bounds.height / matte.extent.height))
                    let factor = max(bounds.width / backdrop.extent.width, bounds.height / backdrop.extent.height)
                    let cover = backdrop.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
                    let image = cover.transformed(by: CGAffineTransform(translationX: bounds.midX - cover.extent.midX,
                                                                         y: bounds.midY - cover.extent.midY))
                    output = input.applyingFilter("CIBlendWithMask", parameters: [
                        kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: scaled
                    ])
                } else {
                    output = input.clampedToExtent().applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": 0.035])
                        .applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: 0.4])
                }
                frame.finish(with: output.cropped(to: bounds), context: nil)
            } catch { frame.finish(with: error) }
        })
    }
}

let invalidMedia = WasloraError("تعذّرت قراءة المسار المطلوب. جرّب ملفًا آخر.", "Cannot read the required media track. Try another file.")
