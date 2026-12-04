import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import VideoToolbox

/// Hardware H.264 encoder tuned for interactive, low-latency screen streaming.
final class H264Encoder {
    struct Output {
        let data: Data        // AVCC (length-prefixed NAL units)
        let isKeyframe: Bool
        let avcC: Data?       // AVCDecoderConfigurationRecord
    }

    enum EncoderError: Error {
        case createFailed(OSStatus)
        case encodeFailed(OSStatus)
        case dropped
        case noOutput
    }

    let width: Int
    let height: Int
    private(set) var modeDescription = ""
    private var session: VTCompressionSession?

    init(width: Int, height: Int, fps: Int, bitrate: Int) throws {
        self.width = width
        self.height = height

        typealias Attempt = (name: String, spec: [CFString: Any], profile: CFString?, lowLatency: Bool)
        let attempts: [Attempt] = [
            ("low-latency, constrained baseline",
             [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true],
             kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel, true),
            ("low-latency",
             [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true], nil, true),
            ("hardware, baseline",
             [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true],
             kVTProfileLevel_H264_Baseline_AutoLevel, false),
            ("software, baseline", [:], kVTProfileLevel_H264_Baseline_AutoLevel, false),
        ]

        var lastStatus: OSStatus = 0
        for attempt in attempts {
            var created: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
                codecType: kCMVideoCodecType_H264, encoderSpecification: attempt.spec as CFDictionary,
                imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                compressionSessionOut: &created)
            guard status == noErr, let session = created else {
                lastStatus = status
                continue
            }
            if let profile = attempt.profile,
               VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile) != noErr {
                VTCompressionSessionInvalidate(session)
                continue
            }
            H264Encoder.configure(session, fps: fps, bitrate: bitrate, lowLatency: attempt.lowLatency)
            VTCompressionSessionPrepareToEncodeFrames(session)
            self.session = session
            modeDescription = attempt.name
            return
        }
        throw EncoderError.createFailed(lastStatus)
    }

    deinit { invalidate() }

    func invalidate() {
        if let session = session {
            VTCompressionSessionInvalidate(session)
            self.session = nil
        }
    }

    private static func configure(_ session: VTCompressionSession, fps: Int, bitrate: Int, lowLatency: Bool) {
        func set(_ key: CFString, _ value: CFTypeRef) {
            let status = VTSessionSetProperty(session, key: key, value: value)
            if status != noErr { Log.debug("VideoToolbox property \(key) not applied (\(status))") }
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate))
        set(kVTCompressionPropertyKey_DataRateLimits, [NSNumber(value: Double(bitrate) / 8 * 1.5), NSNumber(value: 1.0)] as CFArray)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        // Over a reliable transport periodic keyframes only add bursts; they're requested when needed.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 3600))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 3600))
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        if !lowLatency {
            set(kVTCompressionPropertyKey_MaxFrameDelayCount, NSNumber(value: 0))
        }
    }

    /// Encodes one frame; `completion` runs exactly once, on a VideoToolbox thread.
    func encode(_ pixelBuffer: CVPixelBuffer, forceKeyframe: Bool, completion: @escaping (Result<Output, Error>) -> Void) {
        guard let session = session else {
            completion(.failure(EncoderError.noOutput))
            return
        }
        let once = Once(completion)
        let pts = CMTime(value: CMTimeValue(DispatchTime.now().uptimeNanoseconds), timescale: 1_000_000_000)
        let properties: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            : nil
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                                                     duration: .invalid, frameProperties: properties,
                                                     infoFlagsOut: nil) { status, flags, sampleBuffer in
            if status != noErr {
                once.call(.failure(EncoderError.encodeFailed(status)))
            } else if flags.contains(.frameDropped) {
                once.call(.failure(EncoderError.dropped))
            } else if let sampleBuffer = sampleBuffer, let output = H264Encoder.package(sampleBuffer) {
                once.call(.success(output))
            } else {
                once.call(.failure(EncoderError.noOutput))
            }
        }
        if status != noErr {
            once.call(.failure(EncoderError.encodeFailed(status)))
        }
    }

    private static func package(_ sampleBuffer: CMSampleBuffer) -> Output? {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[String: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync as String] as? Bool, notSync {
            isKeyframe = false
        }
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard status == kCMBlockBufferNoErr else { return nil }

        var avcC: Data?
        if let format = CMSampleBufferGetFormatDescription(sampleBuffer),
           let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any] {
            avcC = atoms["avcC"] as? Data
        }
        return Output(data: data, isKeyframe: isKeyframe, avcC: avcC)
    }

    /// RFC 6381 codec string, e.g. "avc1.42C033".
    static func codecString(from avcC: Data) -> String {
        guard avcC.count >= 4 else { return "avc1.42E01F" }
        let bytes = [UInt8](avcC.prefix(4))
        return String(format: "avc1.%02X%02X%02X", bytes[1], bytes[2], bytes[3])
    }
}

/// Compatibility path for browsers without WebCodecs (e.g. plain-HTTP pages, older tablets).
enum JPEGEncoder {
    static func encode(_ pixelBuffer: CVPixelBuffer, quality: Double) -> Data? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let bytes = CFDataCreateWithBytesNoCopy(nil, base.assumingMemoryBound(to: UInt8.self),
                                                      bytesPerRow * height, kCFAllocatorNull),
              let provider = CGDataProvider(data: bytes),
              let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        guard let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: bytesPerRow, space: srgb, bitmapInfo: info, provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

/// Wraps a callback so it can only fire once, from any thread.
final class Once<T> {
    private var callback: ((T) -> Void)?
    private let lock = NSLock()

    init(_ callback: @escaping (T) -> Void) {
        self.callback = callback
    }

    func call(_ value: T) {
        lock.lock()
        let callback = self.callback
        self.callback = nil
        lock.unlock()
        callback?(value)
    }
}
