import Foundation
import Observation
import os
import Security

/// Keeps a copy of the downloaded speech and vocal models in a folder the user picks outside the app (for example
/// On My iPhone › Downloads). Deleting the app wipes everything inside it, so without a copy every reinstall means
/// downloading the models again; with one, they're copied back in seconds.
@MainActor
@Observable
final class ModelKeeper {
    static let shared = ModelKeeper()

    enum Activity: Equatable {
        case idle
        case saving
        case restoring
        case done(String)
        case failed(String)
    }

    var activity: Activity = .idle
    /// A saved copy exists (the keychain says so) but its folder couldn't be reached on its own, so the app waits
    /// for the user to point at it instead of downloading the models again. Shown as a prompt at launch.
    var waitingForRestore = false
    /// The Settings toggle. Remembered in the keychain, which (unlike the app's own files) survives deleting the app,
    /// so a reinstalled app knows a saved copy exists.
    private(set) var keepEnabled: Bool

    nonisolated static let copyFolderName = "MuseJRM Models"
    /// The app's own model folders (both in Application Support) that are saved and restored.
    nonisolated static let modelFolderNames = ["WhisperModels", "VocalModels"]

    nonisolated private static let logger = Logger(subsystem: "com.personal.musicplayer.offline", category: "ModelKeeper")
    private static let keepKey = "modelCopyKept"
    private static let bookmarkKey = "modelCopyFolderBookmark"
    private static let locationKey = "modelCopyLocation"

    /// Where the saved copy is, the way the Files app shows it, e.g. "On My iPhone › Downloads › MuseJRM Models".
    /// Remembered in the keychain too, so a reinstalled app can tell the user exactly where to look.
    var savedLocation: String? {
        KeychainStore.data(Self.locationKey).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// The Files app path of `folder` plus the saved-copy folder inside it.
    nonisolated static func filesAppPath(for folder: URL) -> String {
        let path = folder.standardizedFileURL.path
        let place: String
        if path.contains("/Mobile Documents/") {
            place = "iCloud Drive"
        } else if path.contains("File Provider Storage") || path.contains("/LocalStorage/") {
            place = "On My iPhone"
        } else {
            place = "Files"
        }
        var parts = [place]
        let name = folder.lastPathComponent
        if !name.isEmpty, name != "File Provider Storage", name != "com~apple~CloudDocs", name != "Documents" {
            parts.append(name)
        }
        parts.append(copyFolderName)
        return parts.joined(separator: " › ")
    }

    private init() {
        keepEnabled = KeychainStore.data(Self.keepKey) != nil
    }

    nonisolated private static var appSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// Turns the toggle on: copies the models into "MuseJRM Models" inside `parent`, a folder the user picked.
    func keep(in parent: URL) async {
        activity = .saving
        let didAccess = parent.startAccessingSecurityScopedResource()
        defer { if didAccess { parent.stopAccessingSecurityScopedResource() } }
        let target = parent.appendingPathComponent(Self.copyFolderName, isDirectory: true)
        let copied = await Task.detached(priority: .userInitiated) {
            Self.mergeCopy(folders: Self.modelFolderNames, from: Self.appSupport, to: target)
        }.value
        guard copied != nil else {
            activity = .failed("Couldn't save to that folder. Try another one, like On My iPhone › Downloads.")
            return
        }
        if let bookmark = try? parent.bookmarkData() {
            KeychainStore.set(bookmark, for: Self.bookmarkKey)
        }
        let location = Self.filesAppPath(for: parent)
        KeychainStore.set(Data(location.utf8), for: Self.locationKey)
        KeychainStore.set(Data([1]), for: Self.keepKey)
        keepEnabled = true
        activity = .done("Saved. In the Files app: \(location)")
        Self.log("MJRM modelCopy saved files=\(copied ?? 0) folder=\(parent.lastPathComponent)")
    }

    /// Turns the toggle off and deletes the saved copy, so nothing is left behind when the app is deleted.
    func stopKeeping() {
        if let parent = savedParentFolder() {
            let didAccess = parent.startAccessingSecurityScopedResource()
            try? FileManager.default.removeItem(at: parent.appendingPathComponent(Self.copyFolderName, isDirectory: true))
            if didAccess { parent.stopAccessingSecurityScopedResource() }
            activity = .done("Saved copy deleted")
        } else {
            activity = .done("Turned off. If a \(Self.copyFolderName) folder is left in Files, you can delete it there.")
        }
        KeychainStore.remove(Self.keepKey)
        KeychainStore.remove(Self.bookmarkKey)
        KeychainStore.remove(Self.locationKey)
        keepEnabled = false
        Self.log("MJRM modelCopy off")
    }

    /// Copies a saved copy back into the app. `picked` may be the "MuseJRM Models" folder or the folder holding it.
    func restore(from picked: URL) async -> Bool {
        activity = .restoring
        let didAccess = picked.startAccessingSecurityScopedResource()
        defer { if didAccess { picked.stopAccessingSecurityScopedResource() } }
        guard let source = Self.copyFolder(in: picked) else {
            activity = .failed("No saved models there. In the picker, open \(savedLocation ?? "On My iPhone › Downloads › \(Self.copyFolderName)") and tap Open.")
            return false
        }
        let copied = await Task.detached(priority: .userInitiated) {
            Self.mergeCopy(folders: Self.modelFolderNames, from: source, to: Self.appSupport)
        }.value
        guard let copied else {
            activity = .failed("Couldn't copy the saved models.")
            return false
        }
        // Remember where the copy is, so it's kept up to date and can be restored without asking next time.
        if source.lastPathComponent == Self.copyFolderName, let bookmark = try? source.deletingLastPathComponent().bookmarkData() {
            KeychainStore.set(bookmark, for: Self.bookmarkKey)
            KeychainStore.set(Data(Self.filesAppPath(for: source.deletingLastPathComponent()).utf8), for: Self.locationKey)
        }
        KeychainStore.set(Data([1]), for: Self.keepKey)
        keepEnabled = true
        waitingForRestore = false
        activity = .done("Restored saved models")
        Self.log("MJRM modelCopy restored files=\(copied)")
        return true
    }

    /// At launch, with the speech model not on the phone: if a saved copy exists, copy it back in (no tap needed when
    /// its folder can still be reached). Returns true when downloading should wait: a saved copy exists but the user
    /// has to point at its folder first.
    func prepareAtLaunch(modelOnPhone: Bool) async -> Bool {
        guard keepEnabled, !modelOnPhone else { return false }
        if await restoreAutomaticallyIfPossible() { return false }
        waitingForRestore = true
        Self.log("MJRM modelCopy found a saved copy; waiting to restore instead of downloading")
        return true
    }

    /// The user chose to download instead of restoring.
    func skipRestore() {
        waitingForRestore = false
    }

    /// When a saved copy exists and its folder can still be reached, copy in whatever the app is missing, with no
    /// tap needed. Returns whether the models are now in place.
    func restoreAutomaticallyIfPossible() async -> Bool {
        guard keepEnabled, let parent = savedParentFolder() else { return false }
        let didAccess = parent.startAccessingSecurityScopedResource()
        defer { if didAccess { parent.stopAccessingSecurityScopedResource() } }
        let source = parent.appendingPathComponent(Self.copyFolderName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: source.path) else { return false }
        let copied = await Task.detached(priority: .userInitiated) {
            Self.mergeCopy(folders: Self.modelFolderNames, from: source, to: Self.appSupport)
        }.value ?? 0
        if copied > 0 { Self.log("MJRM modelCopy restored automatically files=\(copied)") }
        return true
    }

    /// Once the models are ready, brings the saved copy up to date (only missing or changed files are copied).
    func refreshSavedCopy() async {
        guard keepEnabled, activity != .saving, activity != .restoring, let parent = savedParentFolder() else { return }
        let didAccess = parent.startAccessingSecurityScopedResource()
        defer { if didAccess { parent.stopAccessingSecurityScopedResource() } }
        let target = parent.appendingPathComponent(Self.copyFolderName, isDirectory: true)
        let copied = await Task.detached(priority: .utility) {
            Self.mergeCopy(folders: Self.modelFolderNames, from: Self.appSupport, to: target)
        }.value ?? 0
        if copied > 0 { Self.log("MJRM modelCopy updated files=\(copied)") }
    }

    private func savedParentFolder() -> URL? {
        guard let data = KeychainStore.data(Self.bookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            return nil
        }
        if stale, let fresh = try? url.bookmarkData() { KeychainStore.set(fresh, for: Self.bookmarkKey) }
        return url
    }

    /// The saved-copy folder for a picked folder: the folder itself, or "MuseJRM Models" inside it.
    nonisolated static func copyFolder(in picked: URL) -> URL? {
        let fm = FileManager.default
        func hasModels(_ url: URL) -> Bool {
            modelFolderNames.contains { fm.fileExists(atPath: url.appendingPathComponent($0).path) }
        }
        if hasModels(picked) { return picked }
        let inside = picked.appendingPathComponent(copyFolderName, isDirectory: true)
        return hasModels(inside) ? inside : nil
    }

    /// Copies every file under `from/<folder>` to `to/<folder>` that is missing there or has a different size.
    /// Files already in place are left alone, so this is quick when little changed and safe to run any time.
    /// Returns how many files were copied, or nil if writing failed.
    nonisolated static func mergeCopy(folders: [String], from: URL, to: URL) -> Int? {
        let fm = FileManager.default
        var copied = 0
        for name in folders {
            let sourceRoot = from.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: sourceRoot.path),
                  let walker = fm.enumerator(at: sourceRoot, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else {
                continue
            }
            let destRoot = to.appendingPathComponent(name, isDirectory: true)
            let prefix = sourceRoot.standardizedFileURL.path
            for case let file as URL in walker {
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let relative = String(file.standardizedFileURL.path.dropFirst(prefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard !relative.isEmpty, !relative.hasSuffix(".partial") else { continue }
                let dest = destRoot.appendingPathComponent(relative)
                let sourceSize = (try? fm.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
                let destSize = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value
                if let destSize, destSize == sourceSize { continue }
                do {
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if destSize != nil { try fm.removeItem(at: dest) }
                    try fm.copyItem(at: file, to: dest)
                    copied += 1
                } catch {
                    return nil
                }
            }
        }
        return copied
    }

    nonisolated private static func log(_ line: String) {
        logger.notice("\(line, privacy: .public)")
        DebugLogBuffer.shared.append(line)
    }
}

/// Small values kept in the keychain, which survives deleting the app.
enum KeychainStore {
    private static let service = "com.personal.musicplayer.offline.modelkeeper"

    static func data(_ key: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func set(_ value: Data, for key: String) {
        remove(key)
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecValueData as String: value
        ]
        SecItemAdd(item as CFDictionary, nil)
    }

    static func remove(_ key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
    }
}
