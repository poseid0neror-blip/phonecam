import AVFoundation
import VideoToolbox
import CoreMedia

/// AVCaptureSession -> VideoToolbox H.264 -> Annex-B access units -> Sender.
final class CameraEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private var compressionSession: VTCompressionSession?
    private weak var sender: Sender?
    private var forceKeyframe = true
    private(set) var framesSent = 0
    private(set) var framesDropped = 0

    var statusHandler: ((String) -> Void)?
    private(set) var usingFrontCamera = false

    override init() {
        super.init()
        configureCamera(front: false)

        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: DispatchQueue(label: "phonecam.encode"))
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
    }

    func start(sender: Sender) {
        self.sender = sender
        forceKeyframe = true
        session.startRunning()
        statusHandler?("streaming")
    }

    func stop() {
        session.stopRunning()
        sender = nil
        statusHandler?("stopped")
    }

    func toggleCamera() {
        configureCamera(front: !usingFrontCamera)
        forceKeyframe = true
    }

    private func configureCamera(front: Bool) {
        usingFrontCamera = front
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }

        let position: AVCaptureDevice.Position = front ? .front : .back
        if let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
           let input = try? AVCaptureDeviceInput(device: device),
           session.canAddInput(input) {
            session.addInput(input)
        }
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        session.commitConfiguration()
    }

    // MARK: - capture delegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        if compressionSession == nil {
            let dims = sampleBuffer.formatDescription!.dimensions
            createEncoder(width: UInt32(max(dims.width, 0)), height: UInt32(max(dims.height, 0)))
        }
        guard let encoder = compressionSession else { return }

        let frameProps: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary
            : nil
        forceKeyframe = false

        let status = VTCompressionSessionEncodeFrame(
            encoder, imageBuffer: pixelBuffer,
            presentationTimeStamp: pts, duration: .invalid,
            frameProperties: frameProps,
            sourceFrameRefcon: nil, infoFlagsOut: nil)
        if status != noErr { statusHandler?("encode error \(status)") }
    }

    private func createEncoder(width: UInt32, height: UInt32) {
        var sessionOut: VTCompressionSession?
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: { _, refcon, status, _, sampleBufferOut in
                guard status == noErr, let sampleBufferOut, let refcon else { return }
                let engine = Unmanaged<CameraEngine>.fromOpaque(refcon).takeUnretainedValue()
                engine.handleEncoded(sampleBufferOut)
            },
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &sessionOut)
        guard status == noErr, let encoder = sessionOut else {
            statusHandler?("encoder unavailable (\(status))")
            return
        }

        func set(_ key: CFString, _ value: Any) {
            VTSessionSetProperty(encoder, key: key, value: value as! CFTypeRef)
        }
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, 3_000_000 as NSNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 2.0 as NSNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, 30 as NSNumber)
        set(kVTCompressionPropertyKey_AllowFrameReordering, false as NSNumber)
        set(kVTCompressionPropertyKey_RealTime, true as NSNumber)
        VTCompressionSessionPrepareToEncodeFrames(encoder)
        compressionSession = sessionOut
    }

    private func handleEncoded(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferGetNumSamples(sampleBuffer) == 1,
              CMSampleBufferIsValid(sampleBuffer),
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer)
        else { return }

        // AVCC (4-byte length prefixed NALs) -> Annex-B start codes
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &totalLength,
                                          dataPointerOut: &dataPointer) == noErr,
              let dataPointer
        else { return }

        let ptr = UnsafeRawPointer(dataPointer).assumingMemoryBound(to: UInt8.self)
        var au = Data()
        var isSync = false
        var offset = 0
        while offset + 4 <= totalLength {
            let nalLen = (UInt32(ptr[offset]) << 24) | (UInt32(ptr[offset + 1]) << 16)
                | (UInt32(ptr[offset + 2]) << 8) | UInt32(ptr[offset + 3])
            offset += 4
            guard nalLen > 0, offset + Int(nalLen) <= totalLength else { break }
            let nalType = ptr[offset] & 0x1F
            if nalType == 5 { isSync = true } // IDR slice; SPS(7)/PPS(8) ride along on keyframes
            au.append(contentsOf: [0, 0, 0, 1])
            au.append(UnsafeBufferPointer(start: ptr + offset, count: Int(nalLen)))
            offset += Int(nalLen)
        }
        guard !au.isEmpty else { return }

        if let sender, sender.send(accessUnit: au, isKeyframe: isSync) {
            framesSent += 1
        } else {
            framesDropped += 1
        }
    }
}
