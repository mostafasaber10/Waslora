import SwiftUI
import CoreImage.CIFilterBuiltins
import UniformTypeIdentifiers
import CryptoKit

struct TransferView: View {
    @EnvironmentObject private var transfer: LocalTransferServer
    @EnvironmentObject private var library: LibraryStore
    @State private var message = ""
    @State private var importing = false
    @State private var picking = false
    @State private var folder = false
    @State private var status = ""
    @AppStorage("backupBookmark") private var bookmark = Data()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        if transfer.isRunning { transfer.stop() } else { transfer.start() }
                    } label: {
                        Label(transfer.isRunning ? tr("إيقاف النقل", "Stop transfer") : tr("بدء النقل", "Start transfer"),
                              systemImage: transfer.isRunning ? "stop.circle" : "wifi").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent)
                    if let address = transfer.address {
                        if let qr = Self.code(address) {
                            Image(uiImage: qr).interpolation(.none).resizable().scaledToFit().frame(height: 186)
                                .padding(10).background(.white).frame(maxWidth: .infinity)
                        }
                        Text(tr("امسح الرمز بكاميرا الهاتف الآخر أو انسخ الرابط كاملًا للكمبيوتر. الرابط يحتوي مفتاح الجلسة.", "Scan with another phone or copy the full link to your computer. It contains the session key.")).font(.footnote)
                        Text(address).font(.caption.monospaced()).textSelection(.enabled).environment(\.layoutDirection, .leftToRight)
                        Button(tr("نسخ الرابط", "Copy link")) { UIPasteboard.general.string = address }
                    } else { Text(transfer.message).font(.footnote) }
                    Text(tr("استخدم شبكة خاصة أو نقطة اتصال موثوقة. الملفات والرسائل مشفّرة، وصفحة المتصفح تُحمّل عبر HTTP. اترك التطبيق مفتوحًا أثناء النقل.", "Use trusted Wi-Fi or a hotspot. Files and messages are encrypted. The browser page loads over HTTP. Keep Waslora open during transfer.")).font(.footnote).foregroundStyle(.secondary)
                }
                Section("Waslora Drop") {
                    Button(tr("اختيار ملفات", "Select files")) { folder = false; picking = true }
                    Button(tr("إرسال مجلد", "Send folder")) { folder = true; picking = true }
                    if importing { ProgressView() }
                    if !status.isEmpty { Text(status).font(.footnote) }
                }.disabled(importing)
                Section(tr("نسخ احتياطي", "Backup")) {
                    if bookmark.isEmpty {
                        Button(tr("اختيار مجلد للنسخ عند الاتصال", "Choose folder to back up on connection")) { backupPicker = true }
                    } else {
                        Button(tr("إيقاف النسخ التلقائي", "Disable backup"), role: .destructive) {
                            bookmark = Data()
                            transfer.stop()
                            TransferOutbox.forgetBackups()
                        }
                        Button(tr("إعادة نسخ الكل عند الاتصال التالي", "Back up everything next session")) {
                            TransferOutbox.forgetBackups()
                        }
                    }
                    Text(tr("تتاح الملفات الجديدة أو المتغيرة لحامل الرابط عند بدء النقل. فعّل الاستلام في المتصفح وأكّد الحفظ. عند تغيير الكمبيوتر اختر إعادة نسخ الكل.", "New or changed files are shared with the link holder at session start. Enable auto-receive and confirm saved files. Reset backup history when switching computers.")).font(.footnote)
                }.disabled(importing)
                if transfer.isRunning {
                    Section(tr("الرسائل والروابط", "Messages and links")) {
                        ForEach(transfer.messages.indices, id: \.self) { i in Text(transfer.messages[i]).textSelection(.enabled) }
                        HStack {
                            TextField(tr("رسالة", "Message"), text: $message)
                            Button(tr("إرسال", "Send")) { transfer.send(message); message = "" }.disabled(message.isEmpty)
                        }
                    }
                }
            }
            .navigationTitle(tr("النقل", "Transfer"))
            .fileImporter(isPresented: $picking, allowedContentTypes: folder ? [.folder] : [.item], allowsMultipleSelection: !folder) { result in
                do { prepare(try result.get(), backup: false) } catch { status = error.localizedDescription }
            }
            .fileImporter(isPresented: $backupPicker, allowedContentTypes: [.folder]) { result in
                do {
                    let url = try result.get()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
                    if transfer.isRunning { prepare([url], backup: true) }
                } catch { status = error.localizedDescription }
            }
            .onChange(of: transfer.isRunning) { active in
                if !active { status = ""; return }
                if !bookmark.isEmpty {
                    do {
                        var stale = false
                        let url = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
                        if stale { throw WasloraError("أعد اختيار مجلد النسخ.", "Select the backup folder again.") }
                        prepare([url], backup: true)
                    } catch { status = error.localizedDescription }
                }
            }
        }
    }

    @State private var backupPicker = false
    private func prepare(_ urls: [URL], backup: Bool) {
        importing = true
        status = ""
        let generation = TransferOutbox.generation
        Task {
            defer { importing = false; library.reload() }
            do {
                let count = try await Task.detached(priority: .utility) {
                    try TransferOutbox.importSelection(urls, backup: backup, generation: generation)
                }.value
                status = tr("ملفات جاهزة", "Files ready") + " · \(count)"
            } catch { status = error.localizedDescription }
        }
    }

    static func code(_ value: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

extension TransferOutbox {
    static func importSelection(_ urls: [URL], backup: Bool, generation: UUID) throws -> Int {
        var count = 0
        let staging = staging(generation)
        defer { if generation != self.generation { try? FileManager.default.removeItem(at: staging) } }
        for url in urls {
            guard generation == self.generation else { break }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true {
                enqueue(try WasloraFiles.importFile(url), automatic: false, generation: generation)
                count += 1
                continue
            }
            guard let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                                                             options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { throw CocoaError(.fileReadNoPermission) }
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            for case let item as URL in files {
                guard generation == self.generation else { break }
                let values = try item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isSymbolicLink != true, values.isRegularFile == true else { continue }
                let relative = item.pathComponents.dropFirst(url.pathComponents.count - 1).joined(separator: "/")
                let digest = try WasloraFiles.digest(item).map { String(format: "%02x", $0) }.joined()
                let id = SHA256.hash(data: Data((digest + ":" + relative).utf8)).map { String(format: "%02x", $0) }.joined()
                if backup && isBackedUp(id) { continue }
                let cached = staging.appendingPathComponent(digest)
                if !FileManager.default.fileExists(atPath: cached.path) { try FileManager.default.copyItem(at: item, to: cached) }
                enqueue(cached, path: relative, automatic: backup, generation: generation, backup: backup ? id : nil)
                count += 1
            }
        }
        return count
    }
}
