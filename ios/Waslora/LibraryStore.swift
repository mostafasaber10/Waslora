import Foundation
import Combine
import LocalAuthentication
import CryptoKit

final class LibraryStore: ObservableObject {
    @Published private(set) var files: [URL] = []
    @Published private(set) var trash: [URL] = []
    @Published private(set) var vault: [URL] = []
    @Published var error: String?
    @Published var unlocked = false
    @Published private(set) var conversions = UserDefaults.standard.integer(forKey: "conversionCount")
    private var authentication: LAContext?
    private let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Waslora", isDirectory: true)
    private var trashFolder: URL { root.appendingPathComponent("Trash", isDirectory: true) }
    private var privateFolder: URL { root.appendingPathComponent("Private", isDirectory: true) }

    func countConversion() {
        conversions += 1
        UserDefaults.standard.set(conversions, forKey: "conversionCount")
    }

    private func contents(_ folder: URL) -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let values = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])) ?? []
        return values.filter {
            guard !$0.lastPathComponent.hasSuffix(".part"), let info = try? $0.resourceValues(forKeys: keys) else { return false }
            return info.isRegularFile == true && info.isSymbolicLink != true
        }.sorted {
            let left = (try? $0.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
            let right = (try? $1.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
            return left > right
        }
    }

    func reload() {
        files = contents(WasloraFiles.directory)
        trash = contents(trashFolder)
        vault = unlocked ? contents(privateFolder) : []
    }

    func lock() {
        authentication?.invalidate()
        authentication = nil
        unlocked = false
        vault = []
    }

    @MainActor
    func unlock() async -> Bool {
        let context = LAContext()
        authentication = context
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                localizedReason: tr("افتح المجلد الخاص", "Unlock the private folder"))
            guard authentication === context, ok else { return false }
            unlocked = true
            reload()
            return true
        } catch {
            if authentication === context { self.error = error.localizedDescription }
            return false
        }
    }

    func hide(_ url: URL) {
        guard unlocked, files.contains(url) else { return }
        do {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            _ = try WasloraFiles.commitTemporaryFile(url, named: url.lastPathComponent, in: privateFolder)
        } catch { self.error = error.localizedDescription }
        reload()
    }

    func delete(_ url: URL) {
        guard files.contains(url) else { return }
        do { _ = try WasloraFiles.commitTemporaryFile(url, named: url.lastPathComponent, in: trashFolder) }
        catch { self.error = error.localizedDescription }
        reload()
    }

    func restore(_ url: URL) {
        guard trash.contains(url) || unlocked && vault.contains(url) else { return }
        do { _ = try WasloraFiles.commitTemporaryFile(url, named: url.lastPathComponent) }
        catch { self.error = error.localizedDescription }
        reload()
    }

    func removePermanently(_ url: URL) {
        guard trash.contains(url) else { return }
        do { try FileManager.default.removeItem(at: url) }
        catch { self.error = error.localizedDescription }
        reload()
    }

    static func duplicates(in files: [URL]) async -> [[URL]] {
        await Task.detached(priority: .utility) {
            let bySize = Dictionary(grouping: files, by: WasloraFiles.size)
            var matches: [[URL]] = []
            for group in bySize.values where group.count > 1 {
                var hashes: [Data: [URL]] = [:]
                for url in group {
                    guard let hash = try? WasloraFiles.digest(url) else { continue }
                    hashes[hash, default: []].append(url)
                }
                matches += hashes.values.filter { $0.count > 1 }
            }
            return matches
        }.value
    }
}

extension WasloraFiles {
    static func digest(_ url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hasher = SHA256()
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty { hasher.update(data: data) }
        return Data(hasher.finalize())
    }
}
