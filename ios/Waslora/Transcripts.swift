import UIKit
import AVFoundation
import Speech
import NaturalLanguage

struct Caption: Identifiable, Codable {
    let start: Double
    let end: Double
    let text: String
    var id: Double { start }
    static func time(_ seconds: Double) -> String {
        let ms = Int(max(0, seconds) * 1000)
        return String(format: "%02d:%02d:%02d,%03d", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
    }
}

enum Transcript {
    static func make(_ source: URL, language: String) async throws -> [Caption] {
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let authorization = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard authorization == .authorized, let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)), recognizer.isAvailable else {
            throw WasloraError("تحقق من إذن التعرف على الكلام وتوفر اللغة على الجهاز.", "Check Speech Recognition permission and language availability.")
        }
        let asset = AVURLAsset(url: source)
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0 else { throw invalidMedia }
        var captions: [Caption] = []
        for offset in stride(from: 0.0, to: seconds, by: 50.0) {
            try Task.checkCancellation()
            let url = WasloraFiles.temporary("m4a")
            defer { try? FileManager.default.removeItem(at: url) }
            guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { throw invalidMedia }
            exporter.outputURL = url
            exporter.outputFileType = .m4a
            exporter.timeRange = CMTimeRange(start: CMTime(seconds: offset, preferredTimescale: 600),
                                             duration: CMTime(seconds: min(50, seconds - offset), preferredTimescale: 600))
            await exporter.export()
            guard exporter.status == .completed else { throw exporter.error ?? invalidMedia }
            let request = SFSpeechURLRecognitionRequest(url: url)
            request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
            request.shouldReportPartialResults = false
            let segments: [SFTranscriptionSegment] = try await withCheckedThrowingContinuation { continuation in
                let lock = NSLock()
                var finished = false
                recognizer.recognitionTask(with: request) { result, error in
                    lock.lock()
                    defer { lock.unlock() }
                    guard !finished else { return }
                    if let result, result.isFinal {
                        finished = true
                        continuation.resume(returning: result.bestTranscription.segments)
                    } else if let error {
                        finished = true
                        if (error as NSError).code == 1110 { continuation.resume(returning: []) }
                        else { continuation.resume(throwing: error) }
                    }
                }
            }
            var words: [String] = []
            var start = 0.0
            for (index, segment) in segments.enumerated() {
                if words.isEmpty { start = segment.timestamp }
                words.append(segment.substring)
                let end = segment.timestamp + segment.duration
                if end - start > 4 || words.count >= 11 || index == segments.count - 1 {
                    captions.append(Caption(start: offset + start, end: offset + max(start + 0.1, end), text: words.joined(separator: " ")))
                    words.removeAll()
                }
            }
        }
        guard !captions.isEmpty else { throw WasloraError("لم يتم اكتشاف كلام.", "No speech detected.") }
        return captions
    }

    static func summary(_ captions: [Caption]) -> String {
        let words: [Set<String>] = captions.map { line in
            let tokens = line.text.lowercased().components(separatedBy: CharacterSet.letters.inverted)
            return Set(tokens.filter { $0.count >= 4 })
        }
        var counts = [String: Int]()
        for word in words.joined() { counts[word, default: 0] += 1 }
        let scores = words.map { group -> Double in
            var score = 0.0
            for word in group { score += log(1.0 + Double(counts[word] ?? 0)) }
            return score / sqrt(Double(max(1, group.count)))
        }
        let top = scores.indices.sorted { scores[$0] > scores[$1] }.prefix(6).sorted()
        return top.map { "• " + captions[$0].text }.joined(separator: "\n")
    }

    static func save(_ captions: [Caption], source: URL, pdf: Bool) throws -> URL {
        let ext = pdf ? "pdf" : "srt"
        let url = WasloraFiles.temporary(ext)
        defer { try? FileManager.default.removeItem(at: url) }
        if pdf {
            let bounds = CGRect(x: 0, y: 0, width: 595, height: 842)
            let renderer = UIGraphicsPDFRenderer(bounds: bounds)
            try renderer.writePDF(to: url) { context in
                let text = captions.map { $0.text }.joined(separator: "\n\n")
                let storage = NSTextStorage(string: text, attributes: [.font: UIFont.systemFont(ofSize: 15)])
                let layout = NSLayoutManager()
                storage.addLayoutManager(layout)
                var end = 0
                while end < layout.numberOfGlyphs {
                    let container = NSTextContainer(size: CGSize(width: 507, height: 750))
                    layout.addTextContainer(container)
                    let range = layout.glyphRange(for: container)
                    guard range.length > 0 else { break }
                    context.beginPage()
                    layout.drawGlyphs(forGlyphRange: range, at: CGPoint(x: 44, y: 46))
                    end = NSMaxRange(range)
                }
            }
        } else {
            let lines = captions.enumerated().map { i, c in
                "\(i + 1)\n\(Caption.time(c.start)) --> \(Caption.time(c.end))\n\(c.text)\n"
            }
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        }
        return try WasloraFiles.commitTemporaryFile(url, named: source.deletingPathExtension().lastPathComponent + "." + ext)
    }
}
