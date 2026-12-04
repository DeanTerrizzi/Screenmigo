import AppKit
import SwiftUI

struct MainView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HeaderView()
                ForEach(model.approvals) { ApprovalCard(request: $0) }
                if !model.screenRecordingGranted || !model.accessibilityGranted {
                    PermissionsCard()
                }
                WiFiCard()
                USBCard()
                ScreensCard()
                SettingsCard()
                ActivityCard()
            }
            .padding(20)
        }
        .frame(minWidth: 540, minHeight: 480)
    }
}

// MARK: - Building blocks

private struct Card<Content: View>: View {
    let title: String
    let systemImage: String
    var tint: Color = .accentColor
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .foregroundColor(.primary)
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(tint.opacity(0.18)))
    }
}

private struct Caption: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Header

private struct HeaderView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text("Screenmigo").font(.system(size: 26, weight: .bold))
                Text("Turn any tablet, phone or laptop into an extra display for this Mac.")
                    .foregroundColor(.secondary)
            }
            Spacer()
            statusPill
        }
    }

    private var statusPill: some View {
        let (text, color): (String, Color) = {
            if let error = model.serverError { return (error.isEmpty ? "Error" : "Server error", .red) }
            if model.httpPort == nil { return ("Starting…", .orange) }
            let count = model.sessions.count
            return (count == 0 ? "Ready" : "\(count) connected", .green)
        }()
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(.callout.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(color.opacity(0.12)))
    }
}

// MARK: - Approvals & permissions

private struct ApprovalCard: View {
    @EnvironmentObject private var model: AppModel
    let request: ApprovalRequest

    var body: some View {
        Card(title: "A screen wants to connect", systemImage: "plus.rectangle.on.rectangle", tint: .orange) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(request.name).font(.title3.weight(.semibold))
                    Caption("From \(request.address). Only allow devices you recognise. Scanning the QR code skips this step.")
                }
                Spacer()
                Button("Deny") { model.resolveApproval(request.id, allow: false) }
                Button("Allow") { model.resolveApproval(request.id, allow: true) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

private struct PermissionsCard: View {
    @EnvironmentObject private var model: AppModel

    /// macOS ties these permissions to one exact build of Screenmigo, so an entry left over from
    /// an earlier build can look ticked yet not apply.
    static let stillOffHint = "Already on but still shown here? Select Screenmigo, remove it with –, then add it again with +."

    var body: some View {
        Card(title: "Finish setting up", systemImage: "lock.shield", tint: .orange) {
            if !model.screenRecordingGranted {
                PermissionRow(
                    title: "Screen Recording",
                    detail: model.requestedScreenRecording
                        ? "In \(SettingsText.privacyPane(SettingsText.screenRecording)), \(SettingsText.unlockStep)turn on Screenmigo, then click Relaunch. " + PermissionsCard.stillOffHint
                        : "Required: this is how Screenmigo sends the extra display to your tablet.",
                    required: true
                ) {
                    Button(model.requestedScreenRecording ? "Open \(SettingsText.app)" : "Allow…") {
                        model.requestScreenRecording()
                    }
                    if model.requestedScreenRecording {
                        Button("Relaunch") { AppRelauncher.relaunch() }
                    }
                }
            }
            if !model.accessibilityGranted {
                PermissionRow(
                    title: "Accessibility",
                    detail: model.requestedAccessibility
                        ? "In \(SettingsText.privacyPane("Accessibility")), \(SettingsText.unlockStep)turn on Screenmigo. " + PermissionsCard.stillOffHint
                        : model.touchNeedsAccessibility
                            ? "Your tablet tried to click — allow Accessibility so touches and the pen can control the Mac."
                            : "Optional: lets you click, drag and scroll on the Mac by touching the tablet.",
                    required: false
                ) {
                    Button(model.requestedAccessibility ? "Open \(SettingsText.app)" : "Allow…") {
                        model.requestAccessibility()
                    }
                }
            }
        }
    }
}

private struct PermissionRow<Buttons: View>: View {
    let title: String
    let detail: String
    let required: Bool
    @ViewBuilder var buttons: Buttons

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: required ? "exclamationmark.triangle.fill" : "hand.tap")
                .foregroundColor(required ? .orange : .secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                Caption(detail)
            }
            Spacer()
            buttons
        }
    }
}

// MARK: - Connecting

private struct WiFiCard: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Card(title: "Connect over Wi-Fi", systemImage: "wifi") {
            if let url = model.wifiURL, let pairing = model.pairingURL {
                HStack(alignment: .top, spacing: 16) {
                    if let qr = QRCode.image(for: pairing) {
                        Image(nsImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 150, height: 150)
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white))
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Scan this code with the tablet's camera, or type this address into its browser:")
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Text(url)
                                .font(.system(.title3, design: .monospaced).weight(.semibold))
                                .textSelection(.enabled)
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(url, forType: .string)
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                            .help("Copy address")
                        }
                        Caption("The tablet must be on the same Wi-Fi network. On the tablet, choose “HD mode” for the sharpest, smoothest picture. Typed addresses ask for your OK here the first time.")
                        if model.addresses.count > 1, let port = model.httpPort {
                            Caption("Other addresses: " + model.addresses.dropFirst().map { "http://\($0.ip):\(port)" }.joined(separator: "  "))
                        }
                    }
                }
            } else if let error = model.serverError {
                Text(error).foregroundColor(.red)
            } else if model.httpPort != nil {
                Text("This Mac isn't connected to a network. Connect to Wi-Fi, or use a USB cable below.")
                    .foregroundColor(.secondary)
            } else {
                ProgressView("Starting…")
            }
        }
    }
}

private struct USBCard: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var adb: ADBManager
    @State private var showHelp = false

    var body: some View {
        Card(title: "Connect with a USB cable (Android)", systemImage: "cable.connector") {
            switch adb.tool {
            case .searching:
                ProgressView().controlSize(.small)
            case .missing:
                Text("A USB cable gives the lowest delay, the sharpest picture and keeps the tablet charged. It needs Google's free Android USB tools.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Download Android USB tools") { adb.downloadPlatformTools() }
                    Caption("≈ 15 MB from Google. Or run: brew install android-platform-tools")
                }
            case .downloading(let progress):
                ProgressView(value: progress) { Text("Downloading Android USB tools…") }
            case .failed(let message):
                Text(message).foregroundColor(.red)
                Button("Try again") { adb.downloadPlatformTools() }
            case .ready:
                if adb.devices.isEmpty {
                    Text("Plug your tablet into this Mac. If nothing shows up here, turn on USB debugging on the tablet.")
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(adb.devices) { device in DeviceRow(device: device) }
                }
                DisclosureGroup("How to turn on USB debugging", isExpanded: $showHelp) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("1. On the tablet open Settings → About tablet → Software information.")
                        Text("2. Tap “Build number” seven times until it says developer mode is on.")
                        Text("3. Go back to Settings → Developer options and turn on “USB debugging”.")
                        Text("4. Plug in the cable and tap “Allow” when the tablet asks.")
                        Text("5. Click “Open on tablet” here, or open http://localhost:\(String(model.httpPort ?? 7070)) in Chrome on the tablet.")
                    }
                    .font(.callout)
                    .padding(.top, 4)
                }
            }
        }
    }
}

private struct DeviceRow: View {
    @EnvironmentObject private var adb: ADBManager
    @EnvironmentObject private var settings: AppSettings
    let device: ADBManager.Device

    var body: some View {
        HStack {
            Image(systemName: "ipad.landscape").foregroundColor(.accentColor)
            Text(device.displayName).font(.body.weight(.semibold))
            Spacer()
            switch device.state {
            case "device":
                if device.forwarded {
                    Button("Open on tablet") { adb.openOnDevice(device.serial) }
                        .buttonStyle(.borderedProminent)
                } else if settings.autoUSB {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Set up") { adb.setUp(device.serial) }
                }
            case "unauthorized":
                Text("Tap “Allow” on the tablet").foregroundColor(.orange)
            default:
                Text(device.state.capitalized).foregroundColor(.secondary)
            }
        }
    }
}

// MARK: - Connected screens

private struct ScreensCard: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Card(title: "Connected screens", systemImage: "display.2") {
            if model.sessions.isEmpty {
                Text("No screens yet. Open the address above on your tablet.").foregroundColor(.secondary)
            } else {
                ForEach(model.sessions) { session in
                    SessionRow(session: session)
                    if session.id != model.sessions.last?.id { Divider() }
                }
            }
        }
    }
}

private struct SessionRow: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "ipad.landscape")
                    .font(.title2)
                    .foregroundColor(session.isStreaming ? .accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.name).font(.body.weight(.semibold))
                    Caption(captionLine)
                }
                Spacer()
                Button("Disconnect") { model.disconnect(session.id) }
            }
            if session.isStreaming {
                Text(statsLine)
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            if session.mode == .extend && !session.isTest {
                HStack {
                    Text("Size").frame(width: 60, alignment: .leading)
                    Picker("Size", selection: Binding(get: { session.sizePreset },
                                                      set: { model.setSize($0, for: session.id) })) {
                        ForEach(DisplaySizePreset.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
                HStack {
                    Text("Position").frame(width: 60, alignment: .leading)
                    Picker("Position", selection: Binding(get: { session.placement },
                                                          set: { model.setPlacement($0, for: session.id) })) {
                        ForEach(Placement.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var captionLine: String {
        // Loopback addresses (USB, or a browser on this Mac) say nothing the transport doesn't.
        let local = session.address.isEmpty || session.address == "::1" || session.address.hasPrefix("127.")
        return [session.status, session.transport, local ? nil : session.address].compactMap { $0 }.joined(separator: " · ")
    }

    private var statsLine: String {
        var parts = [session.isTest ? "Test pattern" : session.mode == .extend ? "Looks like \(session.looksLike)" : "Mirroring"]
        if !session.codec.isEmpty { parts.append("\(session.codec) \(session.resolution)") }
        parts.append("\(Int(session.fps)) fps")
        parts.append(String(format: "%.1f Mbps", session.mbps))
        if let latency = session.latencyMs { parts.append("\(Int(latency)) ms") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Settings & activity

private struct SettingsCard: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: AppSettings

    var body: some View {
        Card(title: "Settings", systemImage: "gearshape") {
            row("New screens") {
                Picker("New screens", selection: $settings.mode) {
                    ForEach(ScreenMode.allCases) { Text($0.title).tag($0) }
                }
            }
            row("Default size") {
                Picker("Default size", selection: $settings.sizePreset) {
                    ForEach(DisplaySizePreset.allCases) { Text($0.title).tag($0) }
                }
            }
            row("Position") {
                Picker("Position", selection: $settings.placement) {
                    ForEach(Placement.allCases) { Text($0.title).tag($0) }
                }
            }
            row("Quality") {
                Picker("Quality", selection: $settings.quality) {
                    ForEach(StreamQuality.allCases) { Text($0.title).tag($0) }
                }
            }
            row("Frame rate") {
                Picker("Frame rate", selection: $settings.maxFPS) {
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                }
            }
            Toggle("Allow touch and pen control from connected screens", isOn: $settings.allowInput)
            Toggle("Keep this Mac's display awake while a screen is connected", isOn: $settings.preventSleep)
            Toggle("Set up Android tablets plugged in over USB automatically", isOn: $settings.autoUSB)
            HStack {
                Caption("Devices that scanned the QR code (or that you allowed) reconnect without asking.")
                Spacer()
                Button("Forget paired devices") { model.forgetPairedDevices() }
            }
        }
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(title).frame(width: 100, alignment: .leading)
            content().labelsHidden().pickerStyle(.segmented)
        }
    }
}

private struct ActivityCard: View {
    @ObservedObject private var log = LogStore.shared
    @State private var expanded = false

    var body: some View {
        Card(title: "Activity", systemImage: "list.bullet.rectangle") {
            DisclosureGroup(expanded ? "Hide log" : "Show log", isExpanded: $expanded) {
                ScrollView {
                    Text(log.lines.suffix(120).joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(height: 160)
            }
        }
    }
}
