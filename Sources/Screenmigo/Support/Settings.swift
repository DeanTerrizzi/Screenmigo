import Foundation

enum ScreenMode: String, CaseIterable, Identifiable {
    case extend, mirror
    var id: String { rawValue }
    var title: String { self == .extend ? "Extend desktop" : "Mirror main display" }
}

/// How much desktop space the tablet gets. The base size is the tablet's own
/// "native" UI size; presets scale it like the Displays pane's "Larger Text ↔ More Space".
enum DisplaySizePreset: String, CaseIterable, Identifiable {
    case larger, standard, more, most
    var id: String { rawValue }

    var scale: Double {
        switch self {
        case .larger: return 0.8
        case .standard: return 1.0
        case .more: return 1.25
        case .most: return 1.5
        }
    }

    var title: String {
        switch self {
        case .larger: return "Larger text"
        case .standard: return "Default"
        case .more: return "More space"
        case .most: return "Most space"
        }
    }
}

enum Placement: String, CaseIterable, Identifiable {
    case right, left, above, below, system
    var id: String { rawValue }

    var title: String {
        switch self {
        case .right: return "Right"
        case .left: return "Left"
        case .above: return "Above"
        case .below: return "Below"
        case .system: return "Manual"
        }
    }
}

enum StreamQuality: String, CaseIterable, Identifiable {
    case balanced, high, maximum
    var id: String { rawValue }

    var title: String {
        switch self {
        case .balanced: return "Balanced"
        case .high: return "High"
        case .maximum: return "Maximum"
        }
    }

    /// Bits per pixel per frame for the H.264 encoder's average bitrate.
    var bitsPerPixel: Double {
        switch self {
        case .balanced: return 0.05
        case .high: return 0.08
        case .maximum: return 0.12
        }
    }

    var jpegQuality: Double {
        switch self {
        case .balanced: return 0.68
        case .high: return 0.78
        case .maximum: return 0.88
        }
    }
}

/// Values the streaming pipeline needs; copied onto session queues.
struct StreamSettings: Equatable {
    var quality: StreamQuality
    var maxFPS: Int
    var allowInput: Bool
}

final class AppSettings: ObservableObject {
    private let defaults = UserDefaults.standard

    @Published var mode: ScreenMode { didSet { defaults.set(mode.rawValue, forKey: "mode") } }
    @Published var sizePreset: DisplaySizePreset { didSet { defaults.set(sizePreset.rawValue, forKey: "sizePreset") } }
    @Published var placement: Placement { didSet { defaults.set(placement.rawValue, forKey: "placement") } }
    @Published var quality: StreamQuality { didSet { defaults.set(quality.rawValue, forKey: "quality") } }
    @Published var maxFPS: Int { didSet { defaults.set(maxFPS, forKey: "maxFPS") } }
    @Published var allowInput: Bool { didSet { defaults.set(allowInput, forKey: "allowInput") } }
    @Published var preventSleep: Bool { didSet { defaults.set(preventSleep, forKey: "preventSleep") } }
    @Published var autoUSB: Bool { didSet { defaults.set(autoUSB, forKey: "autoUSB") } }
    /// Secret embedded in the pairing QR code. Clients that present it connect without a prompt.
    @Published private(set) var pairingKey: String

    init() {
        mode = ScreenMode(rawValue: defaults.string(forKey: "mode") ?? "") ?? .extend
        sizePreset = DisplaySizePreset(rawValue: defaults.string(forKey: "sizePreset") ?? "") ?? .standard
        placement = Placement(rawValue: defaults.string(forKey: "placement") ?? "") ?? .right
        quality = StreamQuality(rawValue: defaults.string(forKey: "quality") ?? "") ?? .high
        let fps = defaults.integer(forKey: "maxFPS")
        maxFPS = (fps == 30 || fps == 60) ? fps : 60
        allowInput = defaults.object(forKey: "allowInput") as? Bool ?? true
        preventSleep = defaults.object(forKey: "preventSleep") as? Bool ?? true
        autoUSB = defaults.object(forKey: "autoUSB") as? Bool ?? true
        if let key = defaults.string(forKey: "pairingKey"), key.count >= 16 {
            pairingKey = key
        } else {
            pairingKey = AppSettings.makeKey()
            defaults.set(pairingKey, forKey: "pairingKey")
        }
    }

    var streamSettings: StreamSettings {
        StreamSettings(quality: quality, maxFPS: maxFPS, allowInput: allowInput)
    }

    /// Forgets every paired device: they will need to scan the QR code (or be approved) again.
    func regeneratePairingKey() {
        pairingKey = AppSettings.makeKey()
        defaults.set(pairingKey, forKey: "pairingKey")
    }

    private static func makeKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 18)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
