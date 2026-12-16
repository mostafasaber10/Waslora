import Foundation
import CryptoKit
import Combine

enum TransferOutbox {
    private static let lock = NSLock()
    private static var items = [String: URL]()
    private static var automatic = Set<String>()
    static func enqueue(_ url: URL, path: String? = nil, automatic send: Bool = true) {
        lock.lock()
        defer { lock.unlock() }
        let name = path ?? url.lastPathComponent
        items[name] = url
        if send { automatic.insert(name) }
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
    static func acknowledge(_ name: String) {
        lock.lock()
        defer { lock.unlock() }
        automatic.remove(name)
    }
    static func clear() {
        lock.lock()
        defer { lock.unlock() }
        items.removeAll()
        automatic.removeAll()
    }
    static func position(_ name: String) -> Double { UserDefaults.standard.double(forKey: "played." + name) }
    static func savePosition(_ name: String, _ seconds: Double) {
        if seconds.isFinite && seconds >= 0 { UserDefaults.standard.set(seconds, forKey: "played." + name) }
    }
}

final class TransferSession {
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
                 "time": TransferOutbox.position(path)]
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
                  body.count <= chunkSize, !name.isEmpty, name.utf8.count <= 2048 else { throw invalid }
            let id = hash + ":" + name
            if finished.contains(id) { return try JSONSerialization.data(withJSONObject: ["offset": size, "done": true]) }
            let names = name.components(separatedBy: "/")
            guard names.count <= 32, names.allSatisfy({ !$0.hasPrefix(".") && !$0.isEmpty && !$0.contains("\\") && $0 == WasloraFiles.safeFilename($0) }),
                  let leaf = names.last else { throw invalid }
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
            var total = WasloraFiles.size(file)
            if action == "write" {
                guard total == offset, total + Int64(body.count) <= size else { throw invalid }
                let free = try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
                guard free > body.count + 64 * 1024 * 1024 else { throw WasloraError("المساحة غير كافية.", "Not enough space.") }
                let writer = try FileHandle(forWritingTo: file)
                defer { try? writer.close() }
                try writer.seekToEnd()
                try writer.write(contentsOf: body)
                total += Int64(body.count)
            }
            if total == size {
                guard try WasloraFiles.digest(file).map({ String(format: "%02x", $0) }).joined() == hash else {
                    try? manager.removeItem(at: file)
                    parts.removeValue(forKey: id)
                    throw invalid
                }
                var parent = WasloraFiles.directory.resolvingSymlinksInPath()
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
        case "ack": TransferOutbox.acknowledge(name)
        case "position":
            if let value = request["seconds"] as? Double { TransferOutbox.savePosition(name, value) }
        default: throw invalid
        }
        return Data("{}".utf8)
    }
}
