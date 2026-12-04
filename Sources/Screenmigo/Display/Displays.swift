import AppKit
import CoreGraphics

/// The virtual display mode to create for a client.
struct DisplaySpec: Equatable {
    let pointsWidth: Int
    let pointsHeight: Int
    let hiDPI: Bool
    let maxPixels: Int
    let sizeInMillimeters: CGSize

    var pixelWidth: Int { hiDPI ? pointsWidth * 2 : pointsWidth }
    var pixelHeight: Int { hiDPI ? pointsHeight * 2 : pointsHeight }

    init(screen: ClientScreen, preset: DisplaySizePreset) {
        let dpr = max(1, screen.dpr)
        let physicalW = Double(screen.physicalWidth)
        let physicalH = Double(screen.physicalHeight)
        let hiDPI = dpr >= 1.5

        // The "native" desktop size for this screen.
        let baseW: Double
        let baseH: Double
        if hiDPI && abs(dpr - 2) <= 0.3 {
            baseW = physicalW / 2   // pixel-perfect Retina
            baseH = physicalH / 2
        } else if hiDPI {
            baseW = screen.w
            baseH = screen.h
        } else {
            baseW = physicalW
            baseH = physicalH
        }

        var w = baseW * preset.scale
        var h = baseH * preset.scale
        let shortSide = min(w, h)
        if shortSide < 480 {
            w *= 480 / shortSide
            h *= 480 / shortSide
        }
        let longSide = max(w, h)
        let limit = hiDPI ? 3840.0 : 7680.0
        if longSide > limit {
            w *= limit / longSide
            h *= limit / longSide
        }

        pointsWidth = even(w)
        pointsHeight = even(h)
        self.hiDPI = hiDPI

        // Large enough for every size preset in both orientations.
        let factor = hiDPI ? 2.0 : 1.0
        let largest = max(baseW, baseH) * DisplaySizePreset.most.scale * factor
        let needed = Double(max(pointsWidth, pointsHeight)) * factor
        maxPixels = min(8192, Int(ceil(max(largest, needed) / 16)) * 16)

        let pointsPerInch = hiDPI ? 160.0 : 96.0
        sizeInMillimeters = CGSize(width: screen.w / pointsPerInch * 25.4, height: screen.h / pointsPerInch * 25.4)
    }
}

enum EncodeSizing {
    /// Keeps streams within what tablet hardware decoders handle (≈4K).
    static let maxArea: CGFloat = 3840 * 2160

    /// Fits the captured display into the tablet's physical pixels (never upscales).
    static func fit(source: CGSize, into target: CGSize) -> CGSize {
        guard source.width > 0, source.height > 0 else { return CGSize(width: 1280, height: 800) }
        var scale = min(1, target.width / source.width, target.height / source.height)
        let area = source.width * source.height * scale * scale
        if area > maxArea { scale *= (maxArea / area).squareRoot() }
        scale = min(scale, 4096 / source.width, 4096 / source.height)
        return CGSize(width: even(Double(source.width * scale)), height: even(Double(source.height * scale)))
    }
}

enum DisplayArranger {
    static func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// Moves a display next to the others so the pointer can travel onto it.
    /// Fails while the Mac's displays are asleep; callers retry when they wake.
    @discardableResult
    static func place(_ id: CGDirectDisplayID, placement: Placement) -> Bool {
        guard placement != .system, id != 0 else { return true }
        let main = CGMainDisplayID()
        guard id != main else { return true }
        let others = activeDisplays()
            .filter { $0 != id && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
            .map { CGDisplayBounds($0) }
        let mainBounds = CGDisplayBounds(main)
        let me = CGDisplayBounds(id)
        let all = others.isEmpty ? [mainBounds] : others

        let origin: CGPoint
        switch placement {
        case .right:
            let anchor = all.max { $0.maxX < $1.maxX } ?? mainBounds
            origin = CGPoint(x: anchor.maxX, y: anchor.midY - me.height / 2)
        case .left:
            let anchor = all.min { $0.minX < $1.minX } ?? mainBounds
            origin = CGPoint(x: anchor.minX - me.width, y: anchor.midY - me.height / 2)
        case .above:
            let anchor = all.min { $0.minY < $1.minY } ?? mainBounds
            origin = CGPoint(x: anchor.midX - me.width / 2, y: anchor.minY - me.height)
        case .below:
            let anchor = all.max { $0.maxY < $1.maxY } ?? mainBounds
            origin = CGPoint(x: anchor.midX - me.width / 2, y: anchor.maxY)
        case .system:
            return true
        }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        CGConfigureDisplayOrigin(config, id, Int32(origin.x.rounded()), Int32(origin.y.rounded()))
        let result = CGCompleteDisplayConfiguration(config, .forSession)
        if result != .success {
            Log.debug("Couldn't position display \(id) yet (error \(result.rawValue))")
            return false
        }
        return true
    }
}

/// Notifies observers (on the main queue, coalesced) when the display configuration changes.
final class DisplayWatcher {
    static let shared = DisplayWatcher()

    private var observers: [() -> Void] = []
    private var registered = false
    private var scheduled = false

    func observe(_ handler: @escaping () -> Void) {
        observers.append(handler)
        guard !registered else { return }
        registered = true
        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            if flags.contains(.beginConfigurationFlag) { return }
            DispatchQueue.main.async { DisplayWatcher.shared.fire() }
        }, nil)
    }

    private func fire() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.scheduled = false
            self.observers.forEach { $0() }
        }
    }
}
