// Draws Screenmigo's icon: a monitor with a tablet beside it, on a blue-to-indigo squircle.
//
//   swiftc -O Scripts/make-icons.swift -o build/make-icons && build/make-icons
//
// Writes Resources/AppIcon.icns (through iconutil) and Web/icon-192.png, Web/icon-512.png.
import CoreGraphics
import Foundation
import ImageIO

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1]
                                                                 : FileManager.default.currentDirectoryPath)
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func rounded(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil)
}

func fill(_ ctx: CGContext, _ path: CGPath, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: sRGB, colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(gradient, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

func fill(_ ctx: CGContext, _ path: CGPath, _ fillColor: CGColor) {
    ctx.addPath(path)
    ctx.setFillColor(fillColor)
    ctx.fillPath()
}

/// Draws on a 1024-unit canvas with y pointing down. `fullBleed` grows the squircle to the edges
/// (web icons); otherwise it sits on Apple's icon grid with a drop shadow (macOS icon).
func draw(_ ctx: CGContext, size: Int, fullBleed: Bool) {
    let pixelsPerUnit = CGFloat(size) / 1024 * (fullBleed ? 1024 / 824 : 1)
    ctx.translateBy(x: 0, y: CGFloat(size))
    ctx.scaleBy(x: CGFloat(size) / 1024, y: -CGFloat(size) / 1024)
    if fullBleed {
        ctx.scaleBy(x: 1024 / 824, y: 1024 / 824)
        ctx.translateBy(x: -100, y: -100)
    }
    // Shadow offsets aren't affected by the transform: they're in pixels, y up.
    func shadow(_ y: CGFloat, _ blur: CGFloat, _ alpha: CGFloat) {
        ctx.setShadow(offset: CGSize(width: 0, height: -y * pixelsPerUnit), blur: blur * pixelsPerUnit,
                      color: color(0x0B0F2A, alpha))
    }

    // Background squircle.
    let squircle = rounded(100, 100, 824, 824, 185)
    if !fullBleed {
        ctx.saveGState()
        shadow(10, 22, 0.35)
        fill(ctx, squircle, color(0x5466FF))
        ctx.restoreGState()
    }
    fill(ctx, squircle, [color(0x4F8BFF), color(0x5B5CF6), color(0x7340E8)],
         from: CGPoint(x: 180, y: 100), to: CGPoint(x: 844, y: 924))
    fill(ctx, squircle, [color(0xFFFFFF, 0.18), color(0xFFFFFF, 0)],
         from: CGPoint(x: 512, y: 100), to: CGPoint(x: 512, y: 520))

    // Monitor.
    ctx.saveGState()
    shadow(10, 26, 0.30)
    fill(ctx, rounded(392, 600, 92, 92, 10), color(0xE6EAFF))           // neck
    fill(ctx, rounded(318, 676, 240, 34, 17), color(0xF4F6FF))          // base
    fill(ctx, rounded(170, 250, 536, 368, 34), color(0xFFFFFF))         // body
    ctx.restoreGState()
    let monitorScreen = rounded(192, 272, 492, 324, 16)
    fill(ctx, monitorScreen, [color(0x1A2150), color(0x2C2C72)], from: CGPoint(x: 192, y: 272), to: CGPoint(x: 684, y: 596))
    fill(ctx, rounded(192, 272, 492, 22, 0), color(0xFFFFFF, 0.16))     // menu bar
    fill(ctx, rounded(228, 324, 236, 156, 12), color(0xFFFFFF, 0.22))   // a window
    fill(ctx, rounded(228, 324, 236, 26, 12), color(0xFFFFFF, 0.20))

    // Tablet, in front and to the right: the extended desktop continues on it.
    let tablet = rounded(500, 470, 372, 262, 38)
    ctx.saveGState()
    shadow(18, 34, 0.40)
    fill(ctx, tablet, color(0xFFFFFF))
    ctx.restoreGState()
    let tabletScreen = rounded(518, 488, 336, 226, 22)
    fill(ctx, tabletScreen, [color(0x8DB0FF), color(0xA486FF)], from: CGPoint(x: 518, y: 488), to: CGPoint(x: 854, y: 714))
    fill(ctx, rounded(552, 522, 206, 138, 12), color(0xFFFFFF, 0.55))   // the window that moved over
    fill(ctx, rounded(552, 522, 206, 24, 12), color(0xFFFFFF, 0.45))
}

func render(size: Int, fullBleed: Bool) -> CGImage {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    draw(ctx, size: size, fullBleed: fullBleed)
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        fatalError("Couldn't create \(url.path)")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("Couldn't write \(url.path)") }
}

let fileManager = FileManager.default
let iconset = root.appendingPathComponent("build/AppIcon.iconset")
try? fileManager.removeItem(at: iconset)
try fileManager.createDirectory(at: iconset, withIntermediateDirectories: true)
try fileManager.createDirectory(at: root.appendingPathComponent("Resources"), withIntermediateDirectories: true)

for base in [16, 32, 128, 256, 512] {
    writePNG(render(size: base, fullBleed: false), to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    writePNG(render(size: base * 2, fullBleed: false), to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", "-o", root.appendingPathComponent("Resources/AppIcon.icns").path, iconset.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed") }

writePNG(render(size: 192, fullBleed: true), to: root.appendingPathComponent("Web/icon-192.png"))
writePNG(render(size: 512, fullBleed: true), to: root.appendingPathComponent("Web/icon-512.png"))
writePNG(render(size: 1024, fullBleed: false), to: root.appendingPathComponent("build/AppIcon-preview.png"))
print("Wrote Resources/AppIcon.icns, Web/icon-192.png, Web/icon-512.png")
