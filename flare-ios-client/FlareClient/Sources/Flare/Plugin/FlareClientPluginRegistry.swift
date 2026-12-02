import Foundation

public final class FlareClientPluginRegistry {
    private static var plugins = [String: FlareClientPlugin]()
    private static let lock = NSRecursiveLock()

    private init() {}

    public static func register(_ plugin: FlareClientPlugin) {
        guard !plugin.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if plugins[plugin.id] != nil {
            print("[FlareClientPluginRegistry] plugin '\(plugin.id)' overridden by app-level registration")
        }
        plugins[plugin.id] = plugin
    }

    public static func get(_ id: String) -> FlareClientPlugin? {
        lock.lock()
        defer { lock.unlock() }
        return plugins[id]
    }

    public static func registeredIds() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(plugins.keys)
    }
}