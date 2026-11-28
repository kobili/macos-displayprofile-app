import AppKit
import CoreGraphics
import Observation

/// Stores the logical resolution, framebuffer dimensions, and refresh rate used to match a mode.
struct DisplayMode: Codable, Hashable, Identifiable {
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double

    init(_ mode: CGDisplayMode) {
        width = mode.width
        height = mode.height
        pixelWidth = mode.pixelWidth
        pixelHeight = mode.pixelHeight
        refreshRate = mode.refreshRate
    }

    var id: Self { self }
    var resolution: String { "\(width) × \(height)" }
    var framebuffer: String { "\(pixelWidth) × \(pixelHeight)" }
    var scaling: String {
        let scale = Double(pixelWidth) / Double(width)
        let label = pixelWidth > width || pixelHeight > height ? "HiDPI" : "Standard"
        return "\(label) (\(scale.formatted(.number.precision(.fractionLength(0...2))))×)"
    }
    var refresh: String {
        guard refreshRate > 0 else { return "Unspecified" }
        return "\(refreshRate.formatted(.number.precision(.fractionLength(0...3)))) Hz"
    }
    var summary: String { "\(resolution) · \(scaling) · \(refresh)" }
    var pickerLabel: String { "\(summary) · \(framebuffer) pixels" }
}

/// Associates a named mode with a display UUID across launches and reconnections.
struct DisplayProfile: Codable, Identifiable {
    var id = UUID()
    let displayID: UUID
    var name: String
    var mode: DisplayMode
    // Older saved profiles omit this field.
    var isDefault: Bool?
}

/// Holds the live state of a display, including its current Core Graphics hardware ID.
struct ConnectedDisplay: Identifiable {
    let id: UUID
    let hardwareID: CGDirectDisplayID
    let name: String
    let modes: [DisplayMode]
    let currentMode: DisplayMode?

    var icon: String { CGDisplayIsBuiltin(hardwareID) != 0 ? "laptopcomputer" : "display" }
}

extension NSScreen {
    // Bridge the AppKit screen to the ID used by Core Graphics.
    var displayHardwareID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

/// Shares live display information and locally saved profiles between the menu and Settings.
@Observable final class DisplayStore {
    private let defaults = UserDefaults.standard
    private let profilesKey = "displayProfiles"
    private(set) var displays: [ConnectedDisplay] = []
    private(set) var profiles: [DisplayProfile] = []
    var selectedDisplayID: UUID?

    init() {
        if let data = defaults.data(forKey: profilesKey) ?? legacyProfileData(),
           let saved = try? JSONDecoder().decode([DisplayProfile].self, from: data) {
            profiles = saved
            if defaults.data(forKey: profilesKey) == nil {
                defaults.set(data, forKey: profilesKey)
            }
        }
        refreshDisplays()
    }

    func refreshDisplays() {
        let connectedDisplays: [ConnectedDisplay] = NSScreen.screens.compactMap { screen in
            guard let hardwareID = screen.displayHardwareID,
                  let uuid = CGDisplayCreateUUIDFromDisplayID(hardwareID)?.takeRetainedValue(),
                  let id = UUID(uuidString: CFUUIDCreateString(nil, uuid) as String)
            else { return nil }

            let current = CGDisplayCopyDisplayMode(hardwareID).map { DisplayMode($0) }
            var modes = Set(Self.desktopModes(for: hardwareID).map { DisplayMode($0) })
            if let current { modes.insert(current) }
            return ConnectedDisplay(
                id: id, hardwareID: hardwareID, name: screen.localizedName,
                modes: modes.sorted {
                    ($0.width, $0.height, $0.pixelWidth, $0.pixelHeight, $0.refreshRate)
                        > ($1.width, $1.height, $1.pixelWidth, $1.pixelHeight, $1.refreshRate)
                },
                currentMode: current
            )
        }
        // Capture each display’s original mode once, including displays connected later.
        var updatedProfiles = profiles
        for display in connectedDisplays {
            guard let mode = display.currentMode,
                  !updatedProfiles.contains(where: { $0.displayID == display.id && $0.isDefault == true })
            else { continue }

            updatedProfiles.insert(
                DisplayProfile(displayID: display.id, name: "Default", mode: mode, isDefault: true),
                at: 0
            )
        }
        if updatedProfiles.count != profiles.count {
            // Applying a mode requires a successfully saved baseline for that display.
            try? persist(updatedProfiles)
        }
        displays = connectedDisplays
        if !displays.contains(where: { $0.id == selectedDisplayID }) {
            selectedDisplayID = displays.first?.id
        }
    }

    func profiles(for displayID: UUID) -> [DisplayProfile] {
        profiles.filter { $0.displayID == displayID }
    }

    func save(_ profile: DisplayProfile) throws {
        try requireEditable(profile)
        var updated = profiles
        if let index = updated.firstIndex(where: { $0.id == profile.id }) {
            updated[index] = profile
        } else {
            updated.append(profile)
        }
        try persist(updated)
    }

    func delete(_ profile: DisplayProfile) throws {
        try requireEditable(profile)
        try persist(profiles.filter { $0.id != profile.id })
    }

    // Attempt every connected display so one failure does not skip the remaining restores.
    func restoreDefaultModes() -> [String] {
        refreshDisplays()
        let connectedDisplays = displays
        var failures: [String] = []
        for display in connectedDisplays {
            guard let profile = profiles(for: display.id).first(where: { $0.isDefault == true }) else {
                failures.append("\(display.name) — No saved Default mode is available.")
                continue
            }
            do {
                try apply(profile)
            } catch {
                failures.append("\(display.name) — \(error.localizedDescription)")
            }
        }
        return failures
    }

    // Resolve the saved mode against the current hardware before starting a transaction.
    func apply(_ profile: DisplayProfile) throws {
        refreshDisplays()
        guard let display = displays.first(where: { $0.id == profile.displayID }) else {
            throw DisplayError(message: "The display for this profile is disconnected.")
        }
        if display.currentMode == profile.mode { return }
        guard profiles.contains(where: { $0.displayID == display.id && $0.isDefault == true }) else {
            throw DisplayError(message: "Could not save the original display mode for \(display.name).")
        }
        guard let mode = Self.desktopModes(for: display.hardwareID)
            .first(where: { DisplayMode($0) == profile.mode })
        else {
            throw DisplayError(message: "This mode is no longer available on \(display.name).")
        }

        var configuration: CGDisplayConfigRef?
        let begin = CGBeginDisplayConfiguration(&configuration)
        guard begin == .success, let configuration else {
            throw DisplayError(message: "Could not begin display configuration (\(begin.rawValue)).")
        }
        let configure = CGConfigureDisplayWithDisplayMode(configuration, display.hardwareID, mode, nil)
        guard configure == .success else {
            CGCancelDisplayConfiguration(configuration)
            throw DisplayError(message: "Could not set the display mode (\(configure.rawValue)).")
        }
        // Commit the configuration so the selected mode persists until changed or restored.
        let complete = CGCompleteDisplayConfiguration(configuration, .permanently)
        guard complete == .success else {
            throw DisplayError(message: "macOS rejected \(profile.mode.summary) on \(display.name) (Core Graphics error \(complete.rawValue)).")
        }
        refreshDisplays()
    }

    private func legacyProfileData() -> Data? {
        // Earlier builds stored preferences inside the App Sandbox container.
        guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Containers/\(bundleID)/Data/Library/Preferences/\(bundleID).plist")
        guard let contents = try? Data(contentsOf: url),
              let preferences = try? PropertyListSerialization.propertyList(from: contents, format: nil),
              let values = preferences as? [String: Any]
        else { return nil }
        return values[profilesKey] as? Data
    }

    private func persist(_ updated: [DisplayProfile]) throws {
        let data = try JSONEncoder().encode(updated)
        // Publish changes to the UI after writing the encoded profiles to preferences.
        defaults.set(data, forKey: profilesKey)
        profiles = updated
    }

    private func requireEditable(_ profile: DisplayProfile) throws {
        guard profile.isDefault != true,
              !profiles.contains(where: { $0.id == profile.id && $0.isDefault == true })
        else {
            throw DisplayError(message: "The Default profile preserves the original display mode.")
        }
    }

    private static func desktopModes(for displayID: CGDirectDisplayID) -> [CGDisplayMode] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] ?? []
        // Core Graphics can list modes that WindowServer will reject for desktop use.
        return modes.filter { $0.isUsableForDesktopGUI() }
    }
}

struct DisplayError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
