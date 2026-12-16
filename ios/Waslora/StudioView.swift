import SwiftUI
import QuickLook
import AVKit
import UniformTypeIdentifiers

private final class TranscriptPlayback: AVPlayer {
    private var scope: URL?
    init(source: URL) {
        scope = source.startAccessingSecurityScopedResource() ? source : nil
        super.init(playerItem: AVPlayerItem(url: source))
    }
    deinit { scope?.stopAccessingSecurityScopedResource() }
}

struct StudioView: View {
    @EnvironmentObject private var library: LibraryStore
    @State private var job = StudioJob()
    @State private var picker = false
    @State private var extraPicker = false
    @State private var busy = false
    @State private var status = ""
    @State private var error = ""
    @State private var preview: URL?
    @State private var temporaryPreview: URL?
    @State private var results: [URL] = []
    @State private var captions: [Caption] = []
    @State private var query = ""
    @State private var player: AVPlayer?
    @State private var showSummary = false
    @State private var work: Task<Void, Never>?
    @State private var libraryPicker = false

    init(source: URL? = nil) {
        var setup = StudioJob()
        if let source { setup.files = [source] }
        _job = State(initialValue: setup)
    }

    var body: some View {
        List {
            Section {
                Picker(tr("الأداة", "Tool"), selection: $job.tool) {
                    ForEach(StudioTool.allCases) { tool in Text(tool.label).tag(tool) }
                }
                HStack {
                    Button { picker = true } label: { Label(tr("الملفات", "Files"), systemImage: "folder") }
                    Spacer()
                    Button { libraryPicker = true } label: { Label(tr("المكتبة", "Library"), systemImage: "square.grid.2x2") }
                }.buttonStyle(.borderless)
                ForEach(job.files.indices, id: \.self) { i in
                    HStack {
                        Text(job.files[i].lastPathComponent).lineLimit(1)
                        Spacer()
                        if i > 0 {
                            Button { job.files.swapAt(i, i - 1) } label: { Image(systemName: "arrow.up") }
                        }
                        Button { job.files.remove(at: i); reset() } label: { Image(systemName: "xmark.circle") }
                    }.buttonStyle(.borderless)
                }
                settings
            }.disabled(busy)
            Section {
                if busy {
                    ProgressView(status)
                    Button(tr("إيقاف بعد الملف الحالي", "Stop after this file"), role: .cancel) { work?.cancel() }
                } else {
                    if job.tool != .captions {
                        Button { run(previewOnly: true) } label: {
                            Label(tr("معاينة ١٠ ثوانٍ", "Preview 10 seconds"), systemImage: "play.circle")
                        }.disabled(!ready)
                    }
                    Button { run(previewOnly: false) } label: {
                        Text(job.tool == .captions ? tr("بدء التفريغ", "Transcribe") : tr("حفظ في المكتبة", "Save to library"))
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).disabled(!ready)
                }
                if !error.isEmpty { Text(error).foregroundStyle(.red) }
                if !busy && !status.isEmpty { Text(status).font(.footnote) }
                ForEach(results, id: \.path) { url in
                    HStack {
                        Button(url.lastPathComponent) { preview = url }.lineLimit(2)
                        Spacer()
                        ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                    }.buttonStyle(.borderless)
                }
            }
            if !captions.isEmpty { transcript }
        }
        .navigationTitle("Waslora Studio")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: job.tool) { _ in
            reset()
            if !job.tool.multiple { job.files = Array(job.files.prefix(1)) }
            if job.tool.requiresVideo { job.files.removeAll { !MediaCategory.video.matches($0) } }
            job.extra = nil
            job.background = nil
        }
        .fileImporter(isPresented: $picker, allowedContentTypes: allowed, allowsMultipleSelection: job.tool.multiple) { result in
            do {
                let selection = try result.get()
                reset()
                if job.tool.multiple { job.files.append(contentsOf: selection) } else { job.files = selection }
            } catch { self.error = error.localizedDescription }
        }
        .fileImporter(isPresented: $extraPicker, allowedContentTypes: job.tool == .replace ? [.audio] : [.image]) { result in
            do {
                let url = try result.get()
                if job.tool == .replace { job.extra = url } else { job.background = url }
            } catch { self.error = error.localizedDescription }
        }
        .sheet(isPresented: $libraryPicker) {
            NavigationStack {
                List(library.files.filter { MediaCategory.video.matches($0) || (!job.tool.requiresVideo && MediaCategory.audio.matches($0)) }, id: \.path) { file in
                    Button(file.lastPathComponent) {
                        reset()
                        if job.tool.multiple { job.files.append(file) } else { job.files = [file] }
                        libraryPicker = false
                    }
                }.navigationTitle(tr("اختر ملفًا", "Choose a file"))
            }
        }
        .quickLookPreview($preview)
        .onChange(of: preview) { if $0 == nil { discardPreview() } }
        .onDisappear { player?.pause() }
    }

    private var allowed: [UTType] { job.tool.requiresVideo ? [.movie, .video] : [.movie, .video, .audio] }
    private var ready: Bool {
        !job.files.isEmpty && (job.tool != .merge || job.files.count >= 2)
            && (job.tool != .replace || job.extra != nil) && (job.tool != .backdrop || job.background != nil)
    }

    @ViewBuilder private var settings: some View {
        if job.tool == .replace || job.tool == .backdrop {
            Button(job.tool == .replace ? tr("اختر أغنية أو تسجيلًا", "Choose a song or recording") : tr("اختر خلفية", "Select a background")) {
                extraPicker = true
            }
            if let url = job.extra ?? job.background { Text(url.lastPathComponent).font(.footnote) }
        }
        if job.tool.hasRange {
            LabeledContent(tr("البداية بالثواني", "Start in seconds")) {
                TextField("0", value: $job.start, format: .number).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
            }
            LabeledContent(tr("النهاية، ٠ لآخر الملف", "End, 0 for full length")) {
                TextField("0", value: $job.end, format: .number).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
            }
            if job.tool == .ringtone {
                Text(tr("احفظ حتى ٣٠ ثانية ثم صدّر المقطع كنغمة من GarageBand.", "Save up to 30 seconds, then export as a ringtone in GarageBand.")).font(.footnote)
            }
        }
        if job.tool == .compress {
            Stepper("\(Int(job.megabytes)) MB", value: $job.megabytes, in: 1...4096)
            Text(tr("الحد الأقصى للحجم. قد يستغرق الوصول له عدة محاولات.", "Maximum file size. Several encoding passes may be needed.")).font(.footnote)
        }
        if job.tool == .mix || job.tool == .karaoke {
            #if WASLORA_STEMS
            Text(tr("يفصل Spleeter الغناء والموسيقى على الجهاز. جرّب المعاينة لأن النتيجة تعتمد على التسجيل.", "Spleeter separates vocals and music on this device. Preview first as quality varies by recording.")).font(.footnote)
            #else
            Text(tr("يعتمد على فصل الوسط والجوانب في تسجيل ستيريو. قد تتأثر بعض الآلات ويظل جزء من الغناء.", "Uses stereo centre cancellation. Some instruments may be affected and some vocals can remain.")).font(.footnote)
            #endif
            if job.tool == .mix {
                Text(tr("الغناء", "Vocals"))
                Slider(value: $job.voice, in: 0...1.5)
                Text(tr("الموسيقى", "Music"))
                Slider(value: $job.music, in: 0...1.5)
            }
        }
        if job.tool == .captions {
            Picker(tr("لغة الكلام", "Spoken language"), selection: $job.language) {
                Text("العربية المصرية").tag("ar-EG")
                Text("العربية").tag("ar-SA")
                Text("English").tag("en-US")
            }
            Text(tr("قد تُرسل المقاطع إلى Apple للتعرف على الكلام عند غياب الدعم المحلي.", "Apple may process audio when on-device recognition is unavailable.")).font(.footnote)
        }
    }

    @ViewBuilder private var transcript: some View {
        Section {
            if let player { VideoPlayer(player: player).frame(height: 190) }
            TextField(tr("ابحث في الكلام", "Search spoken words"), text: $query)
            Toggle(tr("ملخص بأبرز المقاطع", "Key excerpts"), isOn: $showSummary)
            if showSummary { Text(Transcript.summary(captions)).textSelection(.enabled) }
            HStack {
                Button(tr("حفظ الترجمة SRT", "Save SRT")) { saveText(pdf: false) }
                Spacer()
                Button(tr("حفظ النص PDF", "Save PDF")) { saveText(pdf: true) }
            }.buttonStyle(.borderless)
            ForEach(captions.filter { query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) }) { line in
                Button {
                    player?.seek(to: CMTime(seconds: line.start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                    player?.play()
                } label: {
                    VStack(alignment: .leading) {
                        Text(Caption.time(line.start)).font(.caption.monospacedDigit())
                        Text(line.text).foregroundStyle(.primary)
                    }
                }
            }
        }
    }

    private func saveText(pdf: Bool) {
        guard let url = job.files.first else { return }
        do {
            results.append(try Transcript.save(captions, source: url, pdf: pdf))
            library.reload()
        } catch { self.error = error.localizedDescription }
    }

    private func discardPreview() {
        if let temporaryPreview { try? FileManager.default.removeItem(at: temporaryPreview) }
        temporaryPreview = nil
    }

    private func reset() {
        player?.pause()
        player = nil
        captions = []
        query = ""
        status = ""
        results = []
        error = ""
    }

    private func run(previewOnly: Bool) {
        guard ready, !busy, let source = job.files.first else { return }
        reset()
        busy = true
        status = tr("جارٍ التجهيز…", "Preparing…")
        let request = job
        work = Task { @MainActor in
            defer { busy = false; work = nil; library.reload() }
            if request.tool == .captions {
                do {
                    captions = try await Transcript.make(source, language: request.language)
                    try Task.checkCancellation()
                    player = TranscriptPlayback(source: source)
                    status = ""
                } catch { self.error = error.localizedDescription; status = "" }
                return
            }
            let batches = request.tool == .extract ? request.files.map { [$0] } : [request.files]
            var failures: [String] = []
            for (i, files) in batches.enumerated() {
                if Task.isCancelled { break }
                var item = request
                item.files = files
                status = "\(i + 1) / \(batches.count)"
                do {
                    let url = try await item.render(preview: previewOnly)
                    if previewOnly { temporaryPreview = url; preview = url; break }
                    results.append(url)
                    library.countConversion()
                } catch { failures.append(files[0].lastPathComponent + " · " + error.localizedDescription) }
            }
            error = failures.joined(separator: "\n")
            status = previewOnly || results.isEmpty ? "" : tr("ملفات محفوظة", "Files saved") + " · \(results.count)"
        }
    }
}
