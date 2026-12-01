import Foundation

struct VolumeKeySettings: Codable, Equatable {
    private(set) var version = 2
    var devices: [DeviceKey] = []
}

struct VolumeKeyStore {
    let url: URL
    let defaults: UserDefaults
    private let legacyKey = "volumeKeyAdjustment"

    init(url: URL = AppDataFile.volumeKeys.url(), defaults: UserDefaults = .standard) {
        self.url = url
        self.defaults = defaults
    }

    func load() throws -> VolumeKeySettings {
        struct Header: Decodable { let version: Int }
        struct Legacy: Decodable { let enabled: Bool; let failure: VolumeKeyFailure? }

        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            guard defaults.object(forKey: legacyKey) != nil else { return VolumeKeySettings() }
            return try migrate()
        }
        let decoder = JSONDecoder()
        switch try decoder.decode(Header.self, from: data).version {
        case 1:
            let old = try decoder.decode(Legacy.self, from: data)
            guard !old.enabled || old.failure == nil else { throw CocoaError(.fileReadCorruptFile) }
            return try migrate()
        case 2:
            let settings = try decoder.decode(VolumeKeySettings.self, from: data)
            guard settings.devices.allSatisfy({ !$0.uid.isEmpty }), Set(settings.devices).count == settings.devices.count else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return settings
        default:
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    // The old global switch conveyed no per-device choices.
    private func migrate() throws -> VolumeKeySettings {
        let settings = VolumeKeySettings()
        try save(settings)
        defaults.removeObject(forKey: legacyKey)
        return settings
    }

    func save(_ settings: VolumeKeySettings) throws {
        try AppDataFile.write(settings, to: url)
    }
}
