import CoreVideo
import ScreenmigoPrivate
import Foundation

/// `Screenmigo --benchmark`: measures the encoders on this Mac without touching the screen.
enum Benchmark {
    static func run() {
        let width = 2560, height = 1600
        print("Screenmigo benchmark — \(width)×\(height) synthetic frames")
        guard let pool = TestPattern.makePool(width: width, height: height) else {
            print("Couldn't allocate frames")
            return
        }

        do {
            let encoder = try H264Encoder(width: width, height: height, fps: 60, bitrate: 20_000_000)
            print("H.264 encoder: \(encoder.modeDescription)")
            var times: [Double] = []
            var sizes: [Int] = []
            var keyframes = 0
            let done = DispatchSemaphore(value: 0)
            for i in 0..<120 {
                guard let buffer = TestPattern.render(pool: pool, frame: i) else { continue }
                let start = monotonicNanos()
                encoder.encode(buffer, forceKeyframe: i == 0) { result in
                    times.append(Double(monotonicNanos() - start) / 1_000_000)
                    if case .success(let output) = result {
                        sizes.append(output.data.count)
                        if output.isKeyframe { keyframes += 1 }
                        if i == 0, let avcC = output.avcC { print("codec: \(H264Encoder.codecString(from: avcC))") }
                    }
                    done.signal()
                }
                done.wait()
            }
            report("H.264", times: times, sizes: sizes)
            print("keyframes: \(keyframes) (first frame \(sizes.first.map { "\($0 / 1024) KB" } ?? "?"))")
        } catch {
            print("H.264 encoder failed: \(error)")
        }

        var jpegTimes: [Double] = []
        var jpegSizes: [Int] = []
        for i in 0..<20 {
            guard let buffer = TestPattern.render(pool: pool, frame: i) else { continue }
            let start = monotonicNanos()
            if let data = JPEGEncoder.encode(buffer, quality: StreamQuality.high.jpegQuality) { jpegSizes.append(data.count) }
            jpegTimes.append(Double(monotonicNanos() - start) / 1_000_000)
        }
        report("JPEG", times: jpegTimes, sizes: jpegSizes)

        print("HTTPS identity: \(TLSIdentityProvider.loadOrCreateIdentity() != nil ? "ok" : "FAILED")")
        print("Virtual displays supported: \(SMVirtualDisplaySupport.isSupported)")
    }

    private static func report(_ label: String, times: [Double], sizes: [Int]) {
        guard !times.isEmpty else { return print("\(label): no frames") }
        let sorted = times.sorted()
        let average = times.reduce(0, +) / Double(times.count)
        let averageSize = sizes.isEmpty ? 0 : sizes.reduce(0, +) / sizes.count
        print(String(format: "%@: avg %.2f ms, median %.2f ms, p95 %.2f ms, avg size %d KB",
                     label, average, sorted[sorted.count / 2], sorted[Int(Double(sorted.count - 1) * 0.95)], averageSize / 1024))
    }
}


enum SMVirtualDisplaySupport {
    static var isSupported: Bool { SMVirtualDisplay.isSupported() }
}
