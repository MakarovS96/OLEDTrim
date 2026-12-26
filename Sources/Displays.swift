import AppKit

struct Target: Equatable, Identifiable {
    let id: CGDirectDisplayID
    let frame: CGRect
    let scale: CGFloat
    let refresh: Int
    let name: String
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
    var identityConflict = false
    var legacyConflict = false
    var width: Int { Int((frame.width * scale).rounded()) }
    var height: Int { Int((frame.height * scale).rounded()) }
    var isLegacyPanel: Bool { Self.matchesLegacyModel(vendor: vendor, model: model) }
    var profileKey: String? { Self.key(vendor, model, serial) }

    private static func matchesLegacyModel(vendor: UInt32, model: UInt32) -> Bool {
        vendor == 1556 && model == 802
    }

    // Ignore mode changes. Compare the raw identity even when neither
    // display supplies enough information for a persistent profile key.
    func matchesTemporaryDisplay(_ other: Target) -> Bool {
        id == other.id && name == other.name &&
        vendor == other.vendor && model == other.model && serial == other.serial
    }

    // Neither a connector nor a transient CGDirectDisplayID identifies a panel.
    // Some panels have no serial. A model-only key must be unique to be used.
    private static func key(_ vendor: UInt32, _ model: UInt32, _ serial: UInt32) -> String? {
        // IOKit's kDisplayVendorIDUnknown is the four-character code 'unkn'.
        guard vendor != 0, vendor != .max, vendor != 0x756E6B6E,
              model != 0, model != .max else { return nil }
        return "\(vendor)-\(model)-\(serial == .max ? 0 : serial)"
    }

    static func eligible(builtin: Bool, mirrored: Bool, active: Bool, rotation: Double) -> Bool {
        active && !builtin && !mirrored && rotation == 0
    }

    // Count every online external display, including a rotated or mirrored
    // twin that is not eligible for capture but has the same identity.
    private static func onlineCounts() -> [String: Int]? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var n: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &n) == .success else { return nil }
        var counts = [String: Int]()
        for id in ids.prefix(Int(n)) where CGDisplayIsBuiltin(id) == 0 {
            let vendor = CGDisplayVendorNumber(id), model = CGDisplayModelNumber(id)
            if matchesLegacyModel(vendor: vendor, model: model) {
                counts[ProfileStore.unclaimed, default: 0] += 1
            }
            if let key = Self.key(vendor, model, CGDisplaySerialNumber(id)) { counts[key, default: 0] += 1 }
        }
        return counts
    }

    static func isConnected(_ key: String) -> Bool {
        onlineCounts()?[key] != nil
    }

    @MainActor static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 == id }
    }

    @MainActor static func available() -> [Target] {
        guard let counts = onlineCounts() else { return [] }
        return NSScreen.screens.compactMap { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32,
                  eligible(builtin: CGDisplayIsBuiltin(id) != 0, mirrored: CGDisplayIsInMirrorSet(id) != 0,
                           active: CGDisplayIsActive(id) != 0, rotation: CGDisplayRotation(id)),
                  let mode = CGDisplayCopyDisplayMode(id) else { return nil }
            var t = Target(id: id, frame: screen.frame, scale: screen.backingScaleFactor,
                           refresh: max(1, screen.maximumFramesPerSecond), name: screen.localizedName,
                           vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id),
                           serial: CGDisplaySerialNumber(id))
            guard t.width > 0, t.height > 0, mode.pixelWidth == t.width, mode.pixelHeight == t.height else { return nil }
            if let key = t.profileKey {
                guard let count = counts[key] else { return nil }
                t.identityConflict = count > 1
            }
            t.legacyConflict = t.isLegacyPanel && (counts[ProfileStore.unclaimed] ?? 0) > 1
            return t
        }
    }
}

enum PanelPreset: String, CaseIterable, Codable {
    case qdOLED, woled, rgb, custom
    var title: String {
        switch self {
        case .qdOLED: return "QD-OLED"
        case .woled: return "WOLED"
        case .rgb: return "RGB OLED"
        case .custom: return "Custom"
        }
    }
}

// Additional sample offsets in screen points, relative to the base shift.
struct ChannelTrims: Codable, Equatable {
    var red = SIMD2<Double>.zero
    var green = SIMD2<Double>.zero
    var blue = SIMD2<Double>.zero
}

struct DisplayProfile: Codable, Equatable {
    static let shiftRange = -0.35...0.35
    static let shiftStep = 0.01

    var name: String
    var preset = PanelPreset.custom
    var horizontal = 0.0
    var vertical = 0.0
    var reverse = false
    var split = false
    var enabled = false
    // Missing keys in v1 profiles preserve the exact Classic rendering path.
    var adaptive: Bool?
    var trims: ChannelTrims?

    static func limited(_ number: Double) -> Double {
        number.isFinite ? min(shiftRange.upperBound, max(shiftRange.lowerBound, number)) : 0
    }

    mutating func use(_ value: PanelPreset) {
        preset = value
        // These are starting points for a visual comparison, not panel detection.
        guard value != .custom else { return }
        trims = nil
        horizontal = value == .woled ? 0.10 : 0
        vertical = value == .qdOLED ? 0.14 : 0
        reverse = false
    }

    static func initial(for display: Target) -> Self {
        Self(name: display.name)
    }
}

// Persist selection and settings together. Unknown or duplicate identities
// stay in memory only, and never inherit a previous screen's enabled state.
final class ProfileStore {
    private struct Book: Codable {
        var selected: String?
        var legacyOwner: String?
        var requireSelection = false
        var profiles: [String: DisplayProfile] = [:]
    }
    static let unclaimed = "unclaimed-apt0322"
    private static let storageKey = "displayProfiles.v1"
    private let defaults: UserDefaults
    private var book: Book
    var selected: String? { book.selected }
    var requireSelection: Bool { book.requireSelection }
    var current: DisplayProfile? { selected.flatMap { book.profiles[$0] } }
    var enabledKeys: [String] { book.profiles.filter { $0.value.enabled }.keys.sorted() }

    func profile(for key: String) -> DisplayProfile? { book.profiles[key] }

    init(_ defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey) {
            book = (try? JSONDecoder().decode(Book.self, from: data)) ?? Book()
            return
        }
        book = Book()
        if let legacy = Self.legacyProfile(from: defaults) {
            book.profiles[Self.unclaimed] = legacy
            book.selected = Self.unclaimed
        }
        save()
    }

    private static func legacyProfile(from defaults: UserDefaults) -> DisplayProfile? {
        let keys = ["enabled", "offset", "split", "reverse"]
        guard keys.contains(where: { defaults.object(forKey: $0) != nil }) else { return nil }
        let storedShift = defaults.object(forKey: "offset") as? Double ?? 0
        let shift = DisplayProfile.shiftRange.contains(storedShift) ? storedShift : 0
        let reverse = defaults.object(forKey: "reverse") as? Bool ?? (shift < 0)
        return DisplayProfile(name: "TYPEC", vertical: reverse ? -abs(shift) : abs(shift),
                              reverse: reverse, split: defaults.bool(forKey: "split"),
                              enabled: defaults.bool(forKey: "enabled"))
    }

    // Downgrades to 0.3.x must see only the original panel's preferences.
    private func usesLegacyDefaults(_ key: String) -> Bool {
        key == book.legacyOwner || key == Self.unclaimed
    }

    // Migrate the original single-display preferences even if the user is
    // editing another monitor when the original panel reconnects.
    func register(_ display: Target, key: String, migrateLegacy: Bool) -> DisplayProfile {
        if display.isLegacyPanel && book.legacyOwner == nil && migrateLegacy {
            book.legacyOwner = key
            if let prior = book.profiles.removeValue(forKey: Self.unclaimed), book.profiles[key] == nil {
                book.profiles[key] = prior
            }
            if selected == Self.unclaimed { book.selected = key }
            save()
        }
        var profile = book.profiles[key] ?? .initial(for: display)
        profile.name = display.name
        if book.profiles[key] != profile { update(profile, for: key) }
        return profile
    }

    func select(_ key: String?) {
        book.selected = key
        book.requireSelection = key == nil
        save()
    }

    func disable(_ key: String) {
        guard var profile = book.profiles[key], profile.enabled else { return }
        profile.enabled = false
        update(profile, for: key)
    }

    func update(_ profile: DisplayProfile, for key: String) {
        book.profiles[key] = profile
        save()
        if usesLegacyDefaults(key) {
            defaults.set(profile.enabled, forKey: "enabled")
            defaults.set(profile.vertical, forKey: "offset")
            defaults.set(profile.reverse, forKey: "reverse")
            defaults.set(profile.split, forKey: "split")
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(book) { defaults.set(data, forKey: Self.storageKey) }
    }

    func disableAfterStartupFailure() {
        for key in enabledKeys { disable(key) }
    }
}
