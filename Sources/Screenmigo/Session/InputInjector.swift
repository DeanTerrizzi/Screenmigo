import AppKit
import CoreGraphics

/// Turns touch, pen and mouse events from the tablet into real mouse events on the Mac.
/// Coordinates arrive normalized (0…1) to the streamed display. Requires Accessibility permission.
/// Used from a single session queue.
final class InputInjector {
    var onUntrusted: (() -> Void)?

    private let source = CGEventSource(stateID: .hidSystemState)
    private let doubleClickInterval = NSEvent.doubleClickInterval
    private var pressed: Set<Int> = []
    private var lastPoint = CGPoint.zero
    private var lastClick: (time: TimeInterval, point: CGPoint, button: Int, count: Int)?
    private var scrollRemainder = (x: 0.0, y: 0.0)
    private var trusted = false
    private var trustCheckedAt: TimeInterval = -10
    private var reportedUntrusted = false

    func handle(_ message: [String: Any], displayID: CGDirectDisplayID) {
        guard isTrusted() else {
            if !reportedUntrusted {
                reportedUntrusted = true
                onUntrusted?()
            }
            return
        }
        guard let kind = message["e"] as? String else { return }
        let bounds = CGDisplayBounds(displayID)
        guard bounds.width > 0 else { return }

        func point() -> CGPoint? {
            guard let x = message["x"] as? Double, let y = message["y"] as? Double else { return nil }
            let nx = min(max(x, 0), 0.9999), ny = min(max(y, 0), 0.9999)
            return CGPoint(x: bounds.minX + nx * bounds.width, y: bounds.minY + ny * bounds.height)
        }
        let button = min(max((message["b"] as? Int) ?? 0, 0), 2)
        let pressure = message["p"] as? Double

        switch kind {
        case "move":
            if let p = point() { move(to: p, pressure: pressure) }
        case "down":
            if let p = point() { down(button, at: p, pressure: pressure) }
        case "up":
            up(button, at: point() ?? lastPoint)
        case "click":
            if let p = point() {
                move(to: p, pressure: nil)
                down(button, at: p, pressure: nil)
                up(button, at: p)
            }
        case "scroll":
            let dx = (message["dx"] as? Double ?? 0) * Double(bounds.width)
            let dy = (message["dy"] as? Double ?? 0) * Double(bounds.height)
            scroll(dx: dx, dy: dy)
        default:
            break
        }
    }

    /// Releases any buttons still held (e.g. the connection dropped mid-drag).
    func releaseAll() {
        guard isTrusted() else { pressed.removeAll(); return }
        for button in pressed { post(upType(button), at: lastPoint, button: cgButton(button), clickState: 1, pressure: 0) }
        pressed.removeAll()
    }

    private func isTrusted() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if now - trustCheckedAt > 2 {
            trusted = AXIsProcessTrusted()
            trustCheckedAt = now
            if trusted { reportedUntrusted = false }
        }
        return trusted
    }

    private func move(to point: CGPoint, pressure: Double?) {
        lastPoint = point
        if pressed.contains(0) {
            post(.leftMouseDragged, at: point, button: .left, clickState: nil, pressure: pressure ?? 1)
        } else if pressed.contains(1) {
            post(.rightMouseDragged, at: point, button: .right, clickState: nil, pressure: pressure ?? 1)
        } else if pressed.contains(2) {
            post(.otherMouseDragged, at: point, button: .center, clickState: nil, pressure: pressure ?? 1)
        } else {
            post(.mouseMoved, at: point, button: .left, clickState: nil, pressure: nil)
        }
    }

    private func down(_ button: Int, at point: CGPoint, pressure: Double?) {
        let now = ProcessInfo.processInfo.systemUptime
        var count = 1
        if let last = lastClick, last.button == button, now - last.time <= doubleClickInterval,
           hypot(last.point.x - point.x, last.point.y - point.y) < 8 {
            count = last.count + 1
        }
        lastClick = (now, point, button, count)
        pressed.insert(button)
        lastPoint = point
        post(downType(button), at: point, button: cgButton(button), clickState: count, pressure: pressure ?? 1)
    }

    private func up(_ button: Int, at point: CGPoint) {
        guard pressed.contains(button) else { return }
        pressed.remove(button)
        lastPoint = point
        post(upType(button), at: point, button: cgButton(button), clickState: lastClick?.count ?? 1, pressure: 0)
    }

    private func scroll(dx: Double, dy: Double) {
        let totalX = dx + scrollRemainder.x
        let totalY = dy + scrollRemainder.y
        let ix = Int32(totalX.rounded(.towardZero))
        let iy = Int32(totalY.rounded(.towardZero))
        scrollRemainder = (totalX - Double(ix), totalY - Double(iy))
        guard ix != 0 || iy != 0 else { return }
        CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: iy, wheel2: ix, wheel3: 0)?
            .post(tap: .cghidEventTap)
    }

    private func post(_ type: CGEventType, at point: CGPoint, button: CGMouseButton, clickState: Int?, pressure: Double?) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        if let clickState = clickState { event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState)) }
        if let pressure = pressure { event.setDoubleValueField(.mouseEventPressure, value: pressure) }
        event.post(tap: .cghidEventTap)
    }

    private func cgButton(_ button: Int) -> CGMouseButton {
        switch button {
        case 1: return .right
        case 2: return .center
        default: return .left
        }
    }

    private func downType(_ button: Int) -> CGEventType {
        switch button {
        case 1: return .rightMouseDown
        case 2: return .otherMouseDown
        default: return .leftMouseDown
        }
    }

    private func upType(_ button: Int) -> CGEventType {
        switch button {
        case 1: return .rightMouseUp
        case 2: return .otherMouseUp
        default: return .leftMouseUp
        }
    }
}
