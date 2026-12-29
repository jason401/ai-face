import Foundation

enum YoungilPreference {
    static let key = "face2DCharacter"
    static let closeUpKey = "youngilCloseUp"
    static let youngil = "youngil"
    static let classic = "classic"
    private static let migrated = "youngilDefaultV1"

    static func resolve(_ defaults: UserDefaults) -> String {
        // Old builds saved both automatic and explicit Classic identically.
        // Mark the migration complete even if 3D is currently selected.
        let saved = defaults.string(forKey: key)
        if !defaults.bool(forKey: migrated) {
            let choice = defaults.bool(forKey: "face3dOn") ? (saved ?? classic) : youngil
            defaults.set(choice, forKey: key)
            defaults.set(true, forKey: migrated)
            return choice
        }
        return saved == classic ? classic : youngil
    }

    static func resolveCloseUp(_ defaults: UserDefaults) -> Bool {
        return defaults.bool(forKey: closeUpKey)
    }
}
