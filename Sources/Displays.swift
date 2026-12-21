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
    var isLegacyPanel: Bool { vendor == 1556 && model == 802 }
    var profileKey: String? { Self.key(vendor, model, serial) }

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
            if vendor == 1556 && model == 802 { counts[ProfileStore.unclaimed, default: 0] += 1 }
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

struct DisplayProfile: Codable, Equatable {
    var name: String
    var preset = PanelPreset.custom
    var horizontal = 0.0
    var vertical = 0.0
    var reverse = false
    var split = false
    var enabled = false

    static func limited(_ number: Double) -> Double {
        number.isFinite ? min(0.35, max(-0.35, number)) : 0
    }

    mutating func use(_ value: PanelPreset) {
        preset = value
        // These are starting points for a visual comparison, not panel detection.
        guard value != .custom else { return }
        horizontal = value == .woled ? 0.10 : 0
        vertical = value == .qdOLED ? 0.14 : 0
        reverse = false
    }

    static func initial(for display: Target) -> Self {
        var result = Self(name: display.name)
        if display.isLegacyPanel { result.vertical = 0.14 }
        return result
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

    init(_ defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey) {
            book = (try? JSONDecoder().decode(Book.self, from: data)) ?? Book()
            return
        }
        book = Book()
        if ["enabled", "offset", "split", "reverse"].contains(where: { defaults.object(forKey: $0) != nil }) {
            let old = defaults.object(forKey: "offset") as? Double ?? 0.14
            let shift = abs(old) <= 0.35 ? old : 0.14
            let reverse = defaults.object(forKey: "reverse") as? Bool ?? (shift < 0)
            book.profiles[Self.unclaimed] = DisplayProfile(name: "TYPEC", vertical: reverse ? -abs(shift) : abs(shift),
                reverse: reverse, split: defaults.bool(forKey: "split"), enabled: defaults.bool(forKey: "enabled"))
            book.selected = Self.unclaimed
        }
        save()
    }

    func select(_ display: Target) -> DisplayProfile {
        guard let key = display.profileKey else { return .initial(for: display) }
        if display.isLegacyPanel && book.legacyOwner == nil {
            book.legacyOwner = key
            if let prior = book.profiles.removeValue(forKey: Self.unclaimed) { book.profiles[key] = prior }
        }
        book.selected = key
        book.requireSelection = false
        var profile = book.profiles[key] ?? .initial(for: display)
        profile.name = display.name
        update(profile)
        return profile
    }

    func requireManualSelection(conflicting key: String?) {
        if let key, var prior = book.profiles[key], prior.enabled {
            prior.enabled = false
            book.profiles[key] = prior
            if key == book.legacyOwner || key == Self.unclaimed { defaults.set(false, forKey: "enabled") }
        }
        book.selected = nil
        book.requireSelection = true
        save()
    }

    func update(_ profile: DisplayProfile) {
        guard let key = selected else { return }
        book.profiles[key] = profile
        save()
        // Keep downgrades to 0.3.x scoped to the original panel.
        if key == book.legacyOwner || key == Self.unclaimed {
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
        if var profile = current {
            profile.enabled = false
            update(profile)
        }
    }
}
