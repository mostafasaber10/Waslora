import Foundation
import CryptoKit
import Combine

enum TransferOutbox {
    private static let lock = NSLock()
    private static var items = [String: URL]()
    private static var epoch = UUID()
    private static var backupIDs = [String: String]()
    private static let savedKey = "drop.confirmedBackups"
    private static var saved = Set(UserDefaults.standard.stringArray(forKey: savedKey) ?? [])
    static var generation: UUID {
        lock.lock()
        defer { lock.unlock() }
        return epoch
    }
    static func staging(_ id: UUID) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("WasloraDrop-" + id.uuidString, isDirectory: true)
    }
    static func forgetBackups() {
        lock.lock()
        defer { lock.unlock() }
        saved.removeAll()
        UserDefaults.standard.removeObject(forKey: savedKey)
    }
    static func isBackedUp(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return saved.contains(id)
    }
    static func backupID(_ name: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return backupIDs[name]
    }
    private static var automatic = Set<String>()
    static func enqueue(_ url: URL, path: String? = nil, automatic send: Bool = true,
                        generation: UUID? = nil, backup: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let generation, generation != epoch { return }
        let name = path ?? url.lastPathComponent
        items[name] = url
        backupIDs[name] = backup
        if send { automatic.insert(name) } else { automatic.remove(name) }
    }
    static func revoke(_ url: URL) {
        lock.lock()
        defer { lock.unlock() }
        let names = items.filter { $0.value.standardizedFileURL == url.standardizedFileURL }.keys
        for name in names {
            items.removeValue(forKey: name)
            backupIDs.removeValue(forKey: name)
            automatic.remove(name)
        }
    }
    static func snapshot() -> [String: URL] {
        lock.lock()
        defer { lock.unlock() }
        return items.filter { _, url in
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
            return values.isRegularFile == true && values.isSymbolicLink != true
        }
    }
    static func auto(_ name: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return automatic.contains(name)
    }
    static func acknowledge(_ name: String, confirmed: String?) {
        lock.lock()
        defer { lock.unlock() }
        automatic.remove(name)
        if let confirmed, backupIDs[name] == confirmed, saved.insert(confirmed).inserted {
            UserDefaults.standard.set(Array(saved), forKey: savedKey)
        }
    }
    static func clear() {
        lock.lock()
        let old = epoch
        epoch = UUID()
        items.removeAll()
        automatic.removeAll()
        backupIDs.removeAll()
        lock.unlock()
        try? FileManager.default.removeItem(at: staging(old))
    }
    static func position(_ name: String) -> Double { UserDefaults.standard.double(forKey: "played." + name) }
    static func savePosition(_ name: String, _ seconds: Double) {
        if seconds.isFinite && seconds >= 0 { UserDefaults.standard.set(seconds, forKey: "played." + name) }
    }
}

final class TransferSession {
    private let inbox: URL
    init(inbox: URL = WasloraFiles.directory) { self.inbox = inbox }
    let key = SymmetricKey(size: .bits256)
    var secret: String { key.withUnsafeBytes { Data($0).base64EncodedString() } }
    var messages: [String] = []
    var changed: (([String]) -> Void)?
    var received: (() -> Void)?
    private var seen = Set<Data>()
    private var finished = Set<String>()
    private var parts = [String: URL]()
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("transfer-" + UUID().uuidString)
    private let chunkSize = 1024 * 1024
    private let invalid = WasloraError("تعذر التحقق من البيانات.", "Cannot verify data.")

    deinit { try? FileManager.default.removeItem(at: folder) }

    func message(_ text: String) {
        guard !text.isEmpty else { return }
        messages.append(String(text.prefix(2000)))
        if messages.count > 60 { messages.removeFirst() }
        changed?(messages)
    }

    func handle(_ data: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(combined: data)
        let plain = try AES.GCM.open(box, using: key, authenticating: Data("request".utf8))
        let nonce = Data(data.prefix(12))
        guard seen.insert(nonce).inserted else { throw invalid }
        guard let split = plain.firstIndex(of: 10), split < 8192,
              let request = try JSONSerialization.jsonObject(with: plain.prefix(split)) as? [String: Any] else { throw invalid }
        let result: Data
        do {
            result = try execute(request, body: plain.suffix(from: split + 1))
        } catch {
            result = try JSONSerialization.data(withJSONObject: ["error": error.localizedDescription])
        }
        guard let sealed = try AES.GCM.seal(result, using: key, authenticating: nonce).combined else { throw invalid }
        return sealed
    }

    private func execute(_ request: [String: Any], body: Data) throws -> Data {
        let name = request["name"] as? String ?? ""
        let offset = request["offset"] as? Int64 ?? 0
        let action = request["action"] as? String
        if action == "state" {
            let files: [[String: Any]] = TransferOutbox.snapshot().map { path, url in
                ["name": path, "size": WasloraFiles.size(url), "auto": TransferOutbox.auto(path),
                 "time": TransferOutbox.position(path), "backup": TransferOutbox.backupID(path) ?? ""]
            }
            return try JSONSerialization.data(withJSONObject: ["files": files, "messages": messages])
        }
        if action == "message", let text = request["text"] as? String {
            message("↙ " + text)
            return Data("{}".utf8)
        }
        if action == "begin" || action == "write" {
            guard let hash = request["sha"] as? String, hash.count == 64, hash.allSatisfy(\.isHexDigit),
                  let size = request["size"] as? Int64, size >= 0, size <= 100 * 1024 * 1024 * 1024,
                  body.count <= chunkSize, !name.isEmpty, name.utf8.count <= 2048 else {
                throw WasloraError("بيانات الملف غير صالحة.", "Invalid file metadata.")
            }
            let id = hash + ":" + name
            if finished.contains(id) { return try JSONSerialization.data(withJSONObject: ["offset": size, "done": true]) }
            let names = name.components(separatedBy: "/")
            guard names.count <= 32, names.allSatisfy({ !$0.hasPrefix(".") && !$0.isEmpty && !$0.contains("\\") && $0 == WasloraFiles.safeFilename($0) }),
                  let leaf = names.last else { throw WasloraError("مسار المجلد غير مدعوم.", "Invalid folder path.") }
            let manager = FileManager.default
            let file: URL
            if let existing = parts[id] { file = existing }
            else {
                guard action == "begin", parts.count < 64 else { throw invalid }
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                file = folder.appendingPathComponent(UUID().uuidString)
                try Data().write(to: file, options: .withoutOverwriting)
                parts[id] = file
            }
            // URL resource values may be cached after earlier writes. The open file
            // descriptor gives the actual committed byte offset even after a lost ACK.
            let writer = try FileHandle(forWritingTo: file)
            defer { try? writer.close() }
            var total = Int64(try writer.seekToEnd())
            if action == "write" {
                guard total == offset, total + Int64(body.count) <= size else {
                    throw WasloraError("موضع الاستكمال غير متطابق.", "Offset mismatch \(offset) vs \(total).")
                }
                let free = try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
                guard free > body.count + 64 * 1024 * 1024 else { throw WasloraError("المساحة غير كافية.", "Not enough space.") }
                try writer.write(contentsOf: body)
                total += Int64(body.count)
            }
            if total == size {
                guard try WasloraFiles.digest(file).map({ String(format: "%02x", $0) }).joined() == hash else {
                    try? manager.removeItem(at: file)
                    parts.removeValue(forKey: id)
                    throw WasloraError("بصمة الملف غير متطابقة.", "File digest mismatch.")
                }
                var parent = inbox.resolvingSymlinksInPath()
                for component in names.dropLast() {
                    parent = parent.appendingPathComponent(component, isDirectory: true)
                    if !manager.fileExists(atPath: parent.path) {
                        try manager.createDirectory(at: parent, withIntermediateDirectories: false)
                    }
                    guard try parent.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw invalid }
                }
                _ = try WasloraFiles.commitTemporaryFile(file, named: leaf, in: parent)
                parts.removeValue(forKey: id)
                finished.insert(id)
                received?()
            }
            return try JSONSerialization.data(withJSONObject: ["offset": total, "done": total == size])
        }
        guard let file = TransferOutbox.snapshot()[name] else { throw invalid }
        switch action {
        case "read":
            guard offset >= 0, offset < WasloraFiles.size(file) else { throw invalid }
            let reader = try FileHandle(forReadingFrom: file)
            defer { try? reader.close() }
            try reader.seek(toOffset: UInt64(offset))
            guard let data = try reader.read(upToCount: chunkSize), !data.isEmpty else { throw invalid }
            return data
        case "hash":
            let hash = try WasloraFiles.digest(file).map { String(format: "%02x", $0) }.joined()
            return try JSONSerialization.data(withJSONObject: ["sha": hash])
        case "ack": TransferOutbox.acknowledge(name, confirmed: request["confirmed"] as? String)
        case "position":
            if let value = request["seconds"] as? Double { TransferOutbox.savePosition(name, value) }
        default: throw invalid
        }
        return Data("{}".utf8)
    }
}
