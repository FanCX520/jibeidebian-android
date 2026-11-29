import Foundation

/// File-backed save store, the iOS counterpart of the Android `appJsInterface.writeSave/readSave`.
///
/// TyranoScript is configured with `configSave=file` (the `;configSave=file` line in Config.tjs is
/// parsed as a setting, not a comment), so the game asks for file semantics. On iOS there is no
/// synchronous JS→native call, which is why all existing saves are injected into the page as a
/// JS map before the game boots (`window.__iosSaves`) and writes are queued asynchronously.
final class SaveStore {

    private let directory: URL
    private let queue = DispatchQueue(label: "jp.sukune.kyokuhoku.saves")

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        directory = base.appendingPathComponent("saves", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// key -> raw JSON text, exactly what `$.getStorageFile` is expected to return.
    func allSaves() -> [String: String] {
        var result: [String: String] = [:]
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return result
        }
        for name in names where name.hasSuffix(".json") {
            let key = String(name.dropLast(".json".count))
            let url = directory.appendingPathComponent(name)
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                result[key] = text
            }
        }
        return result
    }

    /// Atomic write: temp file first, then rename — a killed process can never leave half a save.
    func write(key: String, data: String) {
        let name = SaveStore.safeName(key)
        let temporary = directory.appendingPathComponent(name + ".json.tmp")
        let target = directory.appendingPathComponent(name + ".json")
        queue.async {
            do {
                try data.write(to: temporary, atomically: false, encoding: .utf8)
                if FileManager.default.fileExists(atPath: target.path) {
                    try? FileManager.default.removeItem(at: target)
                }
                try FileManager.default.moveItem(at: temporary, to: target)
            } catch {
                NSLog("[Kitanohokano] save write failed for %@: %@", key, String(describing: error))
            }
        }
    }

    /// Keys are engine generated (`<projectID>_tyrano_data`, `..._sf`, ...) but never trust a path.
    private static func safeName(_ key: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let scalars = key.unicodeScalars.map { allowed.contains($0) ? String($0) : "_" }
        return scalars.joined()
    }
}
