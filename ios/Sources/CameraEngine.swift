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
            let dims = CMFormatDescriptionGetMediaDimensions(sampleBuffer.formatDescription!)
            createEncoder(width: dims.width, height: dims.height)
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
            outputCallback: { refcon, _, sampleBuffer in
                guard let refcon, let sampleBuffer else { return }
                let engine = Unmanaged<CameraEngine>.fromOpaque(refcon).takeUnretainedValue()
                engine.handleEncoded(sampleBuffer)
            },
            sourceFrameRefcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &sessionOut)
        guard status == noErr, let encoder = sessionOut else {
            statusHandler?("encoder unavailable (\(status))")
            return
        }

        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_Main_NoB)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate, value: 3_000_000)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 2.0)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 30)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AllowFrameReordering, value: false)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_RealTime, value: true)
        VTCompressionSessionPrepareToEncodeFrames(encoder)
        compressionSession = sessionOut
    }

    private func handleEncoded(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferGetNumSamples(sampleBuffer) == 1,
              CMSampleBufferIsValid(sampleBuffer),
              let format = sampleBuffer.formatDescription,
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer)
        else { return }

        let isSync = (CMGetAttachment(sampleBuffer,
            key: kCMSampleBufferAttachmentKey_SampleAttachmentKey,
            attachmentModeOut: nil) as? String)
            == (kCMSampleBufferSampleAttachmentKey_IsSyncFrame as String)

        var au = Data()

        // SPS/PPS before every keyframe so the PC decoder can start mid-stream
        if isSync {
            for i in 0..<2 {
                var length = 0
                var ptr: UnsafePointer<UInt8>?
                guard CMFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &length, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil) == noErr, let ptr else { continue }
                au.append(contentsOf: [0, 0, 0, 1])
                au.append(UnsafeBufferPointer(start: ptr, count: length))
            }
        }

        // AVCC (4-byte length prefixed NALs) -> Annex-B start codes
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &totalLength,
                                          dataPointerOut: &dataPointer) == noErr,
              let dataPointer else { return }

        let ptr = UnsafeRawPointer(dataPointer).assumingMemoryBound(to: UInt8.self)
        var offset = 0
        while offset + 4 <= totalLength {
            let nalLen = (UInt32(ptr[offset]) << 24) | (UInt32(ptr[offset + 1]) << 16)
                | (UInt32(ptr[offset + 2]) << 8) | UInt32(ptr[offset + 3])
            offset += 4
            guard nalLen > 0, offset + Int(nalLen) <= totalLength else { break }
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
