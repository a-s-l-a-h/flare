import Foundation

/// Cache of STATIC screen templates keyed by screen name: { hash, layout, variables }.
/// NEVER holds "state" (live values). L1 = RAM, L2 = Caches/flare_screen_cache/<base64>.json.
/// Mirrors FlareScreenCache.java / flare-screen-cache.js. Any disk problem = plain cache MISS.
public final class FlareScreenCache {

    private struct Stored {
        let hash: String
        let layoutData: Data
        let variablesData: Data
    }

    public struct Entry {
        public let hash: String
        public let layout: [String: Any]
        public let variables: [[String: Any]]
    }

    private static var store = [String: Stored]()
    private static var diskDir: URL?
    private static let lock = NSRecursiveLock()

    private init() {}

    public static func initCache() {
        lock.lock()
        defer { lock.unlock() }
        if diskDir != nil { return }
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let dir = caches.appendingPathComponent("flare_screen_cache", isDirectory: true)
        do {
            if !FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            diskDir = dir
        } catch {
            print("[FlareScreenCache] Disk cache unavailable — memory only: \(error.localizedDescription)")
        }
    }

    public static func getHash(_ screen: String?) -> String? {
        return load(screen)?.hash
    }

    public static func get(_ screen: String?) -> Entry? {
        guard let stored = load(screen) else { return nil }
        guard let layout = (try? JSONSerialization.jsonObject(with: stored.layoutData)) as? [String: Any] else {
            invalidate(screen)
            return nil
        }
        let vars = (try? JSONSerialization.jsonObject(with: stored.variablesData)) as? [[String: Any]] ?? []
        return Entry(hash: stored.hash, layout: layout, variables: vars)
    }

    public static func put(_ screen: String?, hash: String?, layout: [String: Any]?, variables: [[String: Any]]?) {
        guard let screen = screen, !screen.isEmpty,
              let hash = hash, !hash.isEmpty,
              let layout = layout else { return }

        let vars = variables ?? []
        guard JSONSerialization.isValidJSONObject(layout),
              JSONSerialization.isValidJSONObject(vars),
              let layoutData = try? JSONSerialization.data(withJSONObject: layout),
              let varsData = try? JSONSerialization.data(withJSONObject: vars) else { return }

        lock.lock()
        store[screen] = Stored(hash: hash, layoutData: layoutData, variablesData: varsData)
        let url = fileURL(for: screen)
        lock.unlock()

        guard let target = url else { return }
        let payload: [String: Any] = ["hash": hash, "layout": layout, "variables": vars]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        do {
            try data.write(to: target, options: .atomic)
        } catch {
            print("[FlareScreenCache] Could not write disk cache for \(screen): \(error.localizedDescription)")
        }
    }

    public static func invalidate(_ screen: String?) {
        guard let screen = screen, !screen.isEmpty else { return }
        lock.lock()
        store.removeValue(forKey: screen)
        let url = fileURL(for: screen)
        lock.unlock()
        if let url = url, FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    public static func clearAll() {
        lock.lock()
        store.removeAll()
        let dir = diskDir
        lock.unlock()
        guard let d = dir,
              let files = try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil) else { return }
        files.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    // MARK: - internals

    private static func load(_ screen: String?) -> Stored? {
        guard let screen = screen, !screen.isEmpty else { return nil }

        lock.lock()
        if let mem = store[screen] {
            lock.unlock()
            return mem
        }
        let url = fileURL(for: screen)
        lock.unlock()

        guard let fileUrl = url, FileManager.default.fileExists(atPath: fileUrl.path) else { return nil }

        guard let raw = try? Data(contentsOf: fileUrl),
              let obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
              let hash = obj["hash"] as? String, !hash.isEmpty,
              let layout = obj["layout"] as? [String: Any],
              let layoutData = try? JSONSerialization.data(withJSONObject: layout) else {
            invalidate(screen)
            return nil
        }
        let vars = obj["variables"] as? [[String: Any]] ?? []
        guard let varsData = try? JSONSerialization.data(withJSONObject: vars) else {
            invalidate(screen)
            return nil
        }

        let stored = Stored(hash: hash, layoutData: layoutData, variablesData: varsData)
        lock.lock()
        store[screen] = stored
        lock.unlock()
        return stored
    }

    private static func fileURL(for screen: String) -> URL? {
        guard let dir = diskDir else { return nil }
        let safe = Data(screen.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return dir.appendingPathComponent("\(safe).json")
    }
}