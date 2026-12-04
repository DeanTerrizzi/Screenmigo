import AppKit
import ApplicationServices
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import IOKit.pwr_mgt

enum Permissions {
    /// Screen Recording: required to capture the virtual display.
    static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }

    /// Accessibility: required to turn touches on the tablet into clicks on the Mac.
    static var accessibility: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt (first time only) and registers the app in System Preferences.
    @discardableResult
    static func requestScreenRecording() -> Bool { CGRequestScreenCaptureAccess() }

    static func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func openScreenRecordingSettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    static func openAccessibilitySettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    private static func open(_ string: String) {
        if let url = URL(string: string) { NSWorkspace.shared.open(url) }
    }
}

/// Names for the privacy settings as this version of macOS shows them.
enum SettingsText {
    private static func atLeast(_ major: Int) -> Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: major, minorVersion: 0, patchVersion: 0))
    }

    /// "System Settings" from macOS 13, "System Preferences" before.
    static var app: String { atLeast(13) ? "System Settings" : "System Preferences" }

    static var screenRecording: String { atLeast(15) ? "Screen & System Audio Recording" : "Screen Recording" }

    /// Where a privacy list lives, e.g. "System Settings → Privacy & Security → Accessibility".
    static func privacyPane(_ list: String) -> String {
        atLeast(13) ? "System Settings → Privacy & Security → \(list)" : "System Preferences → Security & Privacy → \(list)"
    }

    /// Up to macOS 12 the privacy lists are locked until you click the padlock.
    static var unlockStep: String { atLeast(13) ? "" : "click the lock, " }
}

/// Keeps the Mac's displays awake while a screen is connected (an idle Mac would otherwise
/// put the virtual display to sleep along with the built-in one, freezing the tablet).
final class DisplaySleepBlocker {
    private var assertionID: IOPMAssertionID = 0
    private(set) var isActive = false

    func set(active: Bool) {
        if active, !isActive {
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Screenmigo is showing your desktop on another screen" as CFString,
                &assertionID)
            isActive = result == kIOReturnSuccess
        } else if !active, isActive {
            IOPMAssertionRelease(assertionID)
            isActive = false
        }
    }
}

enum QRCode {
    static func image(for string: String, pixelsPerModule: CGFloat = 8) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: pixelsPerModule, y: pixelsPerModule)) else {
            return nil
        }
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cg = context.createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: output.extent.width / 2, height: output.extent.height / 2))
    }
}

enum AppRelauncher {
    /// Quits and reopens the app (needed after granting Screen Recording on macOS 12).
    static func relaunch() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", path]
        try? task.run()
        NSApp.terminate(nil)
    }
}

/// Stable 32-bit FNV-1a hash (Swift's hashValue is randomized per launch).
func stableHash32(_ string: String) -> UInt32 {
    var hash: UInt32 = 2_166_136_261
    for byte in string.utf8 {
        hash ^= UInt32(byte)
        hash = hash &* 16_777_619
    }
    return hash
}

func even(_ value: Double) -> Int {
    max(2, Int((value / 2).rounded()) * 2)
}

func monotonicNanos() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds
}
