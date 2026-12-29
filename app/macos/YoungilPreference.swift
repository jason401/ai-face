import Foundation

/// The 3D switch remains independent. Resolve this choice before the server creates
/// settings, its discovery file, or the launch log. Never infer an upgrade from a missing key.
enum YoungilPreference {
    static let key = "face2DCharacter"
    static let closeUpKey = "youngilCloseUp"
    static let youngil = "youngil"
    static let classic = "classic"

    static func resolve(_ defaults: UserDefaults, support: URL) -> String {
        if let saved = defaults.string(forKey:key) { return saved == youngil ? youngil : classic }
        let files = FileManager.default
        let legacy = support.deletingLastPathComponent().appendingPathComponent("ESP32Face")
        let lived = ["app-launch.log","controller.json","settings.json","history","moods.json",
                     "face_modes.json","connections.json","update.json","connected-app-colors.json"]
        let existing = files.fileExists(atPath:legacy.path) ||
            lived.contains { files.fileExists(atPath:support.appendingPathComponent($0).path) } ||
            ["face3dOn","face3dLook","connectedAppRingColors"].contains { defaults.object(forKey:$0) != nil }
        let result = existing ? classic : youngil
        defaults.set(result, forKey:key)
        return result
    }

    static func resolveCloseUp(_ defaults: UserDefaults) -> Bool {
        return defaults.bool(forKey: closeUpKey)
    }
}
