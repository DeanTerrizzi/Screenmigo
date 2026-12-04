import AppKit
import CoreGraphics
import CoreText
import CoreVideo
import IOSurface

/// A captured frame. Keeps the underlying IOSurface out of the capture pool while alive.
final class Frame {
    let pixelBuffer: CVPixelBuffer
    private let surface: IOSurfaceRef?

    init?(surface: IOSurfaceRef) {
        var unmanaged: Unmanaged<CVPixelBuffer>?
        guard CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, nil, &unmanaged) == kCVReturnSuccess,
              let buffer = unmanaged?.takeRetainedValue() else { return nil }
        pixelBuffer = buffer
        self.surface = surface
        IOSurfaceIncrementUseCount(surface)
    }

    init(pixelBuffer: CVPixelBuffer) {
        self.pixelBuffer = pixelBuffer
        surface = nil
    }

    deinit {
        if let surface = surface { IOSurfaceDecrementUseCount(surface) }
    }
}

protocol FrameSource: AnyObject {
    func start() -> Bool
    func stop()
}

/// Captures a display with CGDisplayStream. Frames arrive only when the screen changes.
final class DisplayCaptureSource: FrameSource {
    private var stream: CGDisplayStream?

    init(displayID: CGDirectDisplayID, width: Int, height: Int, pixelFormat: OSType, fps: Int,
         queue: DispatchQueue, handler: @escaping (Frame) -> Void) {
        var properties: [CFString: Any] = [
            CGDisplayStream.showCursor: true,
            CGDisplayStream.minimumFrameTime: 1.0 / Double(max(1, fps)),
            CGDisplayStream.queueDepth: 6,
            CGDisplayStream.preserveAspectRatio: true,
        ]
        if let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
            properties[CGDisplayStream.colorSpace] = srgb
        }
        if pixelFormat != kCVPixelFormatType_32BGRA {
            properties[CGDisplayStream.yCbCrMatrix] = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        }
        stream = CGDisplayStream(dispatchQueueDisplay: displayID, outputWidth: width, outputHeight: height,
                                 pixelFormat: Int32(bitPattern: pixelFormat), properties: properties as CFDictionary,
                                 queue: queue) { status, _, surface, _ in
            guard status == .frameComplete, let surface = surface, let frame = Frame(surface: surface) else { return }
            handler(frame)
        }
    }

    func start() -> Bool {
        guard let stream = stream else { return false }
        return stream.start() == .success
    }

    func stop() {
        _ = stream?.stop()
        stream = nil
    }
}

/// Synthetic frames for testing the network/decoder path without capturing the screen.
/// Open the client with `?test=1` to use it.
final class TestPatternSource: FrameSource {
    private let width: Int
    private let height: Int
    private let fps: Int
    private let queue: DispatchQueue
    private let handler: (Frame) -> Void
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private var frameNumber = 0

    init(width: Int, height: Int, fps: Int, queue: DispatchQueue, handler: @escaping (Frame) -> Void) {
        self.width = width
        self.height = height
        self.fps = fps
        self.queue = queue
        self.handler = handler
    }

    func start() -> Bool {
        pool = TestPattern.makePool(width: width, height: height)
        guard pool != nil else { return false }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / Double(max(1, fps)))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
        return true
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        guard let pool = pool, let buffer = TestPattern.render(pool: pool, frame: frameNumber) else { return }
        frameNumber += 1
        handler(Frame(pixelBuffer: buffer))
    }
}

enum TestPattern {
    static func makePool(width: Int, height: Int) -> CVPixelBufferPool? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        return pool
    }

    static func render(pool: CVPixelBufferPool, frame: Int) -> CVPixelBuffer? {
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let buffer = output else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }

        let w = CGFloat(width), h = CGFloat(height)
        ctx.setFillColor(CGColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // Color bars along the top.
        let bars: [(CGFloat, CGFloat, CGFloat)] = [(1, 1, 1), (1, 1, 0), (0, 1, 1), (0, 1, 0), (1, 0, 1), (1, 0, 0), (0, 0, 1)]
        let barWidth = w / CGFloat(bars.count)
        for (i, c) in bars.enumerated() {
            ctx.setFillColor(CGColor(red: c.0, green: c.1, blue: c.2, alpha: 1))
            ctx.fill(CGRect(x: CGFloat(i) * barWidth, y: h * 0.82, width: barWidth + 1, height: h * 0.18))
        }

        // Fine grid to judge sharpness.
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.12))
        ctx.setLineWidth(1)
        var x: CGFloat = 0
        while x < w { ctx.move(to: CGPoint(x: x + 0.5, y: 0)); ctx.addLine(to: CGPoint(x: x + 0.5, y: h * 0.82)); x += 64 }
        var y: CGFloat = 0
        while y < h * 0.82 { ctx.move(to: CGPoint(x: 0, y: y + 0.5)); ctx.addLine(to: CGPoint(x: w, y: y + 0.5)); y += 64 }
        ctx.strokePath()

        // A ball bouncing left-right to judge smoothness.
        let t = CGFloat(frame) / 30
        let radius = h * 0.06
        let cx = radius + (w - 2 * radius) * (0.5 + 0.5 * sin(t * 1.3))
        ctx.setFillColor(CGColor(red: 0.36, green: 0.55, blue: 1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: cx - radius, y: h * 0.25 - radius, width: radius * 2, height: radius * 2))

        let time = Date()
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        draw("Screenmigo test pattern", size: h * 0.06, at: CGPoint(x: w * 0.05, y: h * 0.62), in: ctx, alpha: 1)
        draw("\(width) × \(height)   frame \(frame)   \(formatter.string(from: time))",
             size: h * 0.035, at: CGPoint(x: w * 0.05, y: h * 0.52), in: ctx, alpha: 0.8)
        draw("Small text: The quick brown fox jumps over the lazy dog 0123456789",
             size: max(11, h * 0.012), at: CGPoint(x: w * 0.05, y: h * 0.45), in: ctx, alpha: 0.9)
        return buffer
    }

    private static func draw(_ text: String, size: CGFloat, at point: CGPoint, in ctx: CGContext, alpha: CGFloat) {
        let font = CTFontCreateWithName("Helvetica Neue" as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: alpha),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        ctx.textPosition = point
        CTLineDraw(line, ctx)
    }
}
