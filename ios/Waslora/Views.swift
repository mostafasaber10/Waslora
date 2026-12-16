import SwiftUI
import UniformTypeIdentifiers
import QuickLook
import AVKit
import CoreImage.CIFilterBuiltins

struct MainTabsView: View {
    @AppStorage("language") private var language = "ar"
    @AppStorage("appearance") private var appearance = 0
    @AppStorage("accent") private var accent = 0
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var downloads: DownloadManager
    static let colors: [Color] = [.teal, .blue, .indigo, .orange, .pink, .green]

    var body: some View {
        TabView {
            DownloadView().tabItem { Label(tr("تنزيل", "Download"), systemImage: "arrow.down.circle") }
            LibraryView().tabItem { Label(tr("المكتبة", "Library"), systemImage: "square.grid.2x2") }
            NavigationStack { StudioView() }.tabItem { Label(tr("استوديو", "Studio"), systemImage: "waveform") }
            TransferView().tabItem { Label(tr("نقل", "Transfer"), systemImage: "wifi") }
            SpaceView().tabItem { Label(tr("المزيد", "More"), systemImage: "slider.horizontal.3") }
        }
        .environment(\.layoutDirection, language == "ar" ? .rightToLeft : .leftToRight)
        .environment(\.locale, Locale(identifier: language))
        .preferredColorScheme(appearance == 0 ? nil : appearance == 1 ? .light : .dark)
        .tint(Self.colors[Self.colors.indices.contains(accent) ? accent : 0])
        .onReceive(NotificationCenter.default.publisher(for: .wasloraConverted)) { _ in library.countConversion(); library.reload() }
        .onChange(of: downloads.tasks.map(\.filename)) { _ in library.reload() }
        .alert(tr("تعذّر إكمال العملية", "Operation failed"), isPresented: Binding(
            get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button(tr("حسنًا", "OK")) { library.error = nil }
        } message: { Text(library.error ?? "") }
    }
}

struct DownloadView: View {
    @EnvironmentObject private var downloads: DownloadManager
    @Environment(\.scenePhase) private var phase
    @State private var link = ""
    @State private var error: String?
    @State private var resolving = false
    @State private var copiedURL = false
    @State private var duplicate = false
    @State private var scheduled = false
    @State private var earliest = Date().addingTimeInterval(3600)
    @AppStorage("wifiOnly") private var wifiOnly = false
    @AppStorage("downloadOutput") private var output = OutputChoice.original
    @AppStorage("sendToComputer") private var send = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Image("BrandMark").resizable().frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 10))
                        Text(tr("رابط مباشر أو منشور Threads عام", "Direct link or public Threads post")).font(.headline)
                    }
                    TextField("https://www.threads.com/…", text: $link)
                        .textInputAutocapitalization(.never).keyboardType(.URL).autocorrectionDisabled()
                        .environment(\.layoutDirection, .leftToRight)
                    if copiedURL && link.isEmpty {
                        HStack {
                            Text(tr("استخدام الرابط المنسوخ؟", "Use the copied link?"))
                            Spacer()
                            PasteButton(payloadType: String.self) { strings in link = strings.first ?? "" }
                        }
                    }
                    Picker(tr("حفظ", "Save"), selection: $output) {
                        ForEach(OutputChoice.allCases, id: \.self) { Text($0.label).tag($0) }
                    }.pickerStyle(.segmented)
                    DisclosureGroup("Waslora Smart Actions") {
                        Toggle(tr("عبر Wi-Fi فقط", "Wi-Fi only"), isOn: $wifiOnly)
                        Toggle(tr("تحديد موعد", "Schedule"), isOn: $scheduled)
                        if scheduled { DatePicker(tr("بدءًا من", "Earliest start"), selection: $earliest, in: Date()...) }
                        Toggle(tr("إرسال الناتج للكمبيوتر", "Send result to computer"), isOn: $send)
                        if send { Text(tr("فعّل الاستلام التلقائي في صفحة النقل على الكمبيوتر.", "Enable auto-receive on the computer transfer page.")).font(.footnote) }
                    }
                    Button { begin(force: false) } label: {
                        Label(resolving ? tr("جارٍ التجهيز…", "Preparing…") : tr("ابدأ التنزيل", "Download"), systemImage: "arrow.down.to.line")
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).disabled(resolving || link.isEmpty)
                    if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                }.disabled(resolving)
                Section(tr("التنزيلات", "Downloads")) {
                    if downloads.tasks.isEmpty { Text(tr("لم تبدأ أي تنزيلات بعد.", "No downloads yet.")).foregroundStyle(.secondary) }
                    ForEach(downloads.tasks) { task in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(task.filename ?? URL(string: task.originalLink ?? task.url)?.lastPathComponent ?? task.url).lineLimit(2)
                            if task.pendingAudio == true { ProgressView() } else { ProgressView(value: task.progress) }
                            Text(task.state).font(.caption).foregroundStyle(.secondary)
                            HStack {
                                switch task.status {
                                case .queued, .downloading:
                                    Button(tr("إيقاف مؤقت", "Pause")) { downloads.pause(task.id) }
                                    Button(tr("إلغاء", "Cancel"), role: .destructive) { downloads.cancel(task.id) }
                                case .paused:
                                    Button(tr("استكمال", "Resume")) { downloads.resume(task.id) }
                                    Button(tr("إلغاء", "Cancel"), role: .destructive) { downloads.cancel(task.id) }
                                case .failed, .cancelled:
                                    Button(tr("إعادة المحاولة", "Retry")) {
                                        if let post = task.originalLink, let url = URL(string: post), ThreadsLink.isPost(url) {
                                            link = post
                                            output = task.choice ?? .original
                                            begin(force: true)
                                        } else { downloads.retry(task.id) }
                                    }
                                case .completed: EmptyView()
                                }
                            }.font(.subheadline).buttonStyle(.borderless)
                        }
                    }
                }
            }.navigationTitle("Waslora")
            .onAppear { checkClipboard() }
            .onChange(of: phase) { if $0 == .active { checkClipboard() } }
            .alert(tr("الرابط موجود بالفعل", "Already downloaded or queued"), isPresented: $duplicate) {
                Button(tr("تنزيل نسخة أخرى", "Download another copy")) { begin(force: true) }
                Button(tr("إلغاء", "Cancel"), role: .cancel) {}
            }
        }
    }

    private func checkClipboard() {
        UIPasteboard.general.detectPatterns(for: [.probableWebURL]) { result in
            DispatchQueue.main.async { copiedURL = (try? result.get().contains(.probableWebURL)) == true }
        }
    }

    private func begin(force: Bool) {
        guard !resolving else { return }
        error = nil
        do {
            let url = try DownloadManager.validURL(link)
            if !force && downloads.tasks.contains(where: {
                ($0.originalLink ?? $0.url) == url.absoluteString &&
                    ($0.status.isActive || $0.status == .paused || ($0.status == .completed && $0.filename.map {
                        FileManager.default.fileExists(atPath: WasloraFiles.directory.appendingPathComponent($0).path)
                    } == true))
            }) { duplicate = true; return }
            resolving = true
            Task { @MainActor in
                defer { resolving = false }
                do {
                    let target = try await ThreadsResolver().resolve(url)
                    try downloads.start(target.absoluteString, source: url.absoluteString, output: output,
                                        earliest: scheduled ? earliest : nil, wifiOnly: wifiOnly, send: send)
                    link = ""
                    copiedURL = false
                } catch { self.error = error.localizedDescription }
            }
        } catch { self.error = error.localizedDescription }
    }
}

struct LibraryView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var downloads: DownloadManager
    @State private var category: MediaCategory = .all
    @State private var previewURL: URL?
    @State private var picker = false
    @State private var search = ""
    private var filtered: [URL] {
        library.files.filter { category.matches($0) && (search.isEmpty || $0.lastPathComponent.localizedCaseInsensitiveContains(search)) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker(tr("النوع", "Type"), selection: $category) {
                        ForEach(MediaCategory.allCases) { item in Text(tr(item.rawValue, item.english)).tag(item) }
                    }.pickerStyle(.segmented)
                }
                if filtered.isEmpty { Text(tr("لا توجد ملفات هنا.", "No files here.")).foregroundStyle(.secondary) }
                ForEach(filtered, id: \.path) { url in
                    let media = MediaCategory.video.matches(url) || MediaCategory.audio.matches(url)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(url.lastPathComponent).font(.headline).lineLimit(2)
                        let source = downloads.tasks.first { $0.filename == url.lastPathComponent || $0.audioName == url.lastPathComponent }
                        Text([WasloraFiles.readableSize(WasloraFiles.size(url)), source.flatMap { URL(string: $0.originalLink ?? $0.url)?.host }].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 20) {
                            if media {
                                Button { previewURL = url } label: { Label(tr("تشغيل", "Play"), systemImage: "play.fill") }
                            } else {
                                Button { previewURL = url } label: { Image(systemName: "eye") }
                            }
                            ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                            Spacer()
                            Menu {
                                if media { NavigationLink("Waslora Studio") { StudioView(source: url) } }
                                Button(tr("إرسال للكمبيوتر", "Send to computer")) { TransferOutbox.enqueue(url) }
                                Button(tr("نقل للمجلد الخاص", "Move to private folder")) {
                                    Task { if await library.unlock() { library.hide(url); library.lock() } }
                                }
                                Button(tr("نقل للسلة", "Move to trash"), role: .destructive) { library.delete(url) }
                            } label: { Image(systemName: "ellipsis.circle") }
                        }.buttonStyle(.borderless)
                    }.padding(.vertical, 4)
                }
            }.navigationTitle(tr("المكتبة", "Library"))
            .searchable(text: $search)
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button { picker = true } label: { Image(systemName: "plus") }
                    Button { library.reload() } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            .onAppear { library.reload() }
            .fileImporter(isPresented: $picker, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                do {
                    let files = try result.get()
                    Task {
                        do {
                            try await Task.detached { for url in files { _ = try WasloraFiles.importFile(url) } }.value
                        } catch { library.error = error.localizedDescription }
                        library.reload()
                    }
                } catch { library.error = error.localizedDescription }
            }
            .sheet(isPresented: Binding(get: { previewURL != nil }, set: { if !$0 { previewURL = nil } })) {
                if let url = previewURL { PlaybackView(url: url) }
            }
        }
    }
}

extension MediaCategory {
    var english: String {
        switch self {
        case .all: return "All"
        case .audio: return "Audio"
        case .video: return "Video"
        case .image: return "Images"
        case .other: return "Files"
        }
    }
}

struct PlaybackView: View {
    let url: URL
    @State private var player: AVPlayer?
    @State private var preview: URL?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            VStack {
                if let player {
                    MoviePlayer(player: player)
                    HStack {
                        ForEach([0.5, 1.0, 1.25, 1.5, 2.0], id: \.self) { speed in
                            Button(String(format: "%g×", speed)) { player.rate = Float(speed) }
                        }
                    }.buttonStyle(.bordered)
                }
            }
            .navigationTitle(url.lastPathComponent).navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(tr("إغلاق", "Close")) { dismiss() } }
            .onAppear {
                if MediaCategory.audio.matches(url) || MediaCategory.video.matches(url) {
                    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                    try? AVAudioSession.sharedInstance().setActive(true)
                    let item = AVPlayer(url: url)
                    item.seek(to: CMTime(seconds: TransferOutbox.position(url.lastPathComponent), preferredTimescale: 600))
                    player = item
                    item.play()
                } else { preview = url }
            }
            .onDisappear {
                if let player {
                    TransferOutbox.savePosition(url.lastPathComponent, player.currentTime().seconds)
                    player.pause()
                }
            }
            .quickLookPreview($preview)
            .onChange(of: preview) { if $0 == nil { dismiss() } }
        }
    }
}

struct MoviePlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {}
}

struct SpaceView: View {
    @AppStorage("language") private var language = "ar"
    @AppStorage("appearance") private var appearance = 0
    @AppStorage("accent") private var accent = 0
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var downloads: DownloadManager
    @State private var groups: [[URL]] = []
    @State private var scanning = false
    @State private var confirm: URL?
    @State private var privatePreview: URL?
    private var ranked: [URL] { library.files.sorted { WasloraFiles.size($0) > WasloraFiles.size($1) } }

    var body: some View {
        NavigationStack {
            List {
                Section(tr("المظهر", "Appearance")) {
                    Picker("Language · اللغة", selection: $language) { Text("العربية").tag("ar"); Text("English").tag("en") }
                    Picker(tr("الوضع", "Theme"), selection: $appearance) {
                        Text(tr("النظام", "System")).tag(0)
                        Text(tr("فاتح", "Light")).tag(1)
                        Text(tr("داكن", "Dark")).tag(2)
                    }
                    HStack {
                        ForEach(MainTabsView.colors.indices, id: \.self) { index in
                            Button { accent = index } label: {
                                Circle().fill(MainTabsView.colors[index]).frame(width: 34, height: 34)
                                    .overlay { if accent == index { Image(systemName: "checkmark").foregroundStyle(.white) } }
                            }
                        }
                    }.buttonStyle(.borderless)
                }
                Section("Waslora Space") {
                    LabeledContent(tr("التنزيلات المكتملة", "Completed downloads"), value: String(downloads.tasks.filter { $0.status == .completed }.count))
                    LabeledContent(tr("التحويلات", "Conversions"), value: String(library.conversions))
                    LabeledContent(tr("حجم المكتبة", "Library size"), value: WasloraFiles.readableSize(library.files.reduce(0) { $0 + WasloraFiles.size($1) }))
                    Button(tr("فحص النسخ المكررة", "Find exact duplicates")) {
                        scanning = true
                        Task { groups = await LibraryStore.duplicates(in: library.files); scanning = false }
                    }.disabled(scanning)
                    if scanning { ProgressView() }
                    if !groups.isEmpty {
                        let bytes = groups.flatMap { $0.dropFirst() }.reduce(Int64(0)) { $0 + WasloraFiles.size($1) }
                        Text(tr("يمكن توفير ", "Potential savings ") + WasloraFiles.readableSize(bytes))
                        ForEach(groups.indices, id: \.self) { i in
                            DisclosureGroup(groups[i][0].lastPathComponent) {
                                ForEach(groups[i].dropFirst(), id: \.path) { url in
                                    Button(url.lastPathComponent, role: .destructive) { library.delete(url); groups = [] }
                                }
                            }
                        }
                    }
                }
                Section(tr("أكبر الملفات", "Largest files")) {
                    ForEach(ranked.prefix(8), id: \.path) { file in
                        VStack(alignment: .leading) {
                            Text(file.lastPathComponent).lineLimit(1)
                            Text(WasloraFiles.readableSize(WasloraFiles.size(file))).font(.caption)
                        }
                    }
                }
                Section(tr("المجلد الخاص", "Private folder")) {
                    if library.unlocked {
                        Button(tr("قفل", "Lock")) { library.lock() }
                        ForEach(library.vault, id: \.path) { file in
                            HStack {
                                Button(file.lastPathComponent) { privatePreview = file }.lineLimit(1)
                                Spacer()
                                Button(tr("إرجاع للمكتبة", "Restore")) { library.restore(file) }
                            }.buttonStyle(.borderless)
                        }
                    } else {
                        Button(tr("فتح بالبصمة أو الوجه", "Unlock with Touch ID or Face ID")) { Task { _ = await library.unlock() } }
                    }
                }
                Section(tr("سلة المحذوفات", "Trash")) {
                    ForEach(library.trash, id: \.path) { file in
                        HStack {
                            Text(file.lastPathComponent).lineLimit(1)
                            Spacer()
                            Button(tr("استعادة", "Restore")) { library.restore(file) }
                            Button(role: .destructive) { confirm = file } label: { Image(systemName: "trash") }
                        }.buttonStyle(.borderless)
                    }
                    if library.trash.isEmpty { Text(tr("السلة فارغة", "Trash is empty")) }
                }
            }
            .navigationTitle(tr("المزيد", "More"))
            .onAppear { library.reload() }
            .onDisappear { library.lock() }
            .onChange(of: library.unlocked) { if !$0 { privatePreview = nil } }
            .onChange(of: library.files) { _ in groups = [] }
            .quickLookPreview($privatePreview)
            .alert(tr("حذف نهائي؟", "Delete permanently?"), isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { file in
                Button(tr("حذف", "Delete"), role: .destructive) { library.removePermanently(file) }
                Button(tr("إلغاء", "Cancel"), role: .cancel) {}
            } message: { file in Text(file.lastPathComponent) }
        }
    }
}
