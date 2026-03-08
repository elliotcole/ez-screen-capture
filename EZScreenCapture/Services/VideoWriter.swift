import AVFoundation
import CoreMedia

/// Writes video + audio CMSampleBuffers to an MP4 file using constant frame rate H.264.
final class VideoWriter {
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    private let onFailure: ((Error) -> Void)?

    // Single serial queue for all append/finish operations — prevents data races
    // between the video and audio delivery queues in ScreenRecorder.
    private let queue = DispatchQueue(label: "ez.videowriter", qos: .userInteractive)

    private var sessionStarted = false
    private var sessionStartPTS: CMTime = .invalid   // original PTS of first frame
    private var lastVideoPTS: CMTime = .invalid
    private var frameCount: Int64 = 0
    private var didReportFailure = false
    private let frameRate: Int32
    private let timeScale: CMTimeScale
    // Duration of one frame in writer time base, e.g. 1000/30000 s = 1/30 s at 30 fps
    private let frameDuration: CMTime

    init(
        outputURL: URL,
        preset: RecordingPreset,
        includeAudio: Bool,
        onFailure: ((Error) -> Void)? = nil
    ) throws {
        self.onFailure = onFailure
        self.frameRate  = Int32(preset.frameRate)
        self.timeScale  = CMTimeScale(preset.frameRate * 1000)
        self.frameDuration = CMTime(
            value: Int64(timeScale) / Int64(preset.frameRate),   // e.g. 1000 at 30fps
            timescale: timeScale
        )

        NSLog("[VW] init — %dx%d %dfps %dMbps audio:%d", preset.width, preset.height, preset.frameRate, preset.bitrate/1_000_000, includeAudio ? 1 : 0)
        NSLog("[VW] outputURL: %@", outputURL.path)

        writer = try AVAssetWriter(url: outputURL, fileType: .mp4)
        // Explicitly set movie time scale — critical for CFR output
        writer.movieTimeScale = timeScale

        // MARK: Video input
        let videoCompressionProps: [String: Any] = [
            AVVideoExpectedSourceFrameRateKey: preset.frameRate,
            AVVideoMaxKeyFrameIntervalKey: preset.frameRate,   // one keyframe per second
            AVVideoAverageBitRateKey: preset.bitrate,
            // Note: AVVideoProfileLevelH264High41 is omitted — it caps out at ~2M pixels
            // and silently fails for 1440p and 4K, producing 0-byte output files.
        ]
        // BT.709 is the standard color space for HD/UHD social-media video (YouTube,
        // Instagram, Threads). Without explicit color properties the H.264 encoder asks
        // ColorSync to convert from SCKit's native display color space (often P3) to an
        // unspecified target, which triggers kVTColorSyncTransformConvertFailure (-16122)
        // ~2 s into every recording.
        let colorProperties: [String: Any] = [
            AVVideoColorPrimariesKey:    AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey:  AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey:       AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        let videoSettings: [String: Any] = [
            AVVideoCodecKey:                    AVVideoCodecType.h264,
            AVVideoWidthKey:                    preset.width,
            AVVideoHeightKey:                   preset.height,
            AVVideoCompressionPropertiesKey:    videoCompressionProps,
            AVVideoColorPropertiesKey:          colorProperties,
        ]
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        // mediaTimeScale MUST be set explicitly — default 0 produces VFR output
        videoInput.mediaTimeScale = timeScale
        videoInput.expectsMediaDataInRealTime = true
        writer.add(videoInput)
        NSLog("[VW] add(videoInput) done  writerStatus:%d", writer.status.rawValue)

        // MARK: Audio input
        if includeAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 256_000,
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            NSLog("[VW] add(audioInput) done  writerStatus:%d", writer.status.rawValue)
            audioInput = input
        } else {
            audioInput = nil
        }

        let started = writer.startWriting()
        NSLog("[VW] startWriting:%d  status:%d  error:%@", started ? 1 : 0, writer.status.rawValue, writer.error?.localizedDescription ?? "nil")
        guard started else {
            throw writer.error ?? VideoWriterError.startFailed
        }
        NSLog("[VW] init complete — ready to record")
    }

    /// Append a video frame. Timestamps are re-derived from frame count for strict CFR.
    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        queue.async { [self] in
            if writer.status == .failed {
                reportFailureIfNeeded(writer.error ?? VideoWriterError.appendFailed(.video))
                return
            }

            let ready = videoInput.isReadyForMoreMediaData
            if !ready {
                if frameCount < 10 {
                    NSLog("[VW] appendVideo frame%lld: NOT ready — dropping", frameCount)
                }
                return
            }

            if !sessionStarted {
                sessionStartPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                writer.startSession(atSourceTime: sessionStartPTS)
                sessionStarted = true
                NSLog("[VW] session started — first frame PTS=%.3fs  status=%d", sessionStartPTS.seconds, writer.status.rawValue)
            }

            // Quantize source time to the target frame grid while preserving
            // real elapsed time so dropped frames don't compress the timeline.
            let sourcePTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let elapsedFromStart = CMTimeSubtract(sourcePTS, sessionStartPTS)
            let elapsedValue = max(Int64(0), CMTimeConvertScale(elapsedFromStart, timescale: timeScale, method: .default).value)
            let quantizedValue = (elapsedValue / frameDuration.value) * frameDuration.value
            var pts = CMTimeAdd(sessionStartPTS, CMTime(value: quantizedValue, timescale: timeScale))
            if lastVideoPTS.isValid, pts <= lastVideoPTS {
                pts = CMTimeAdd(lastVideoPTS, frameDuration)
            }
            let appended: Bool
            if let restamped = sampleBuffer.copyWithPTS(pts, duration: frameDuration) {
                appended = videoInput.append(restamped)
            } else {
                appended = videoInput.append(sampleBuffer)   // fallback: use original timing
            }

            guard appended else {
                let error = writer.error ?? VideoWriterError.appendFailed(.video)
                NSLog("[VW] appendVideo FAILED — status:%d error:%@", writer.status.rawValue, error.localizedDescription)
                reportFailureIfNeeded(error)
                return
            }

            if frameCount == 0 {
                NSLog("[VW] frame 0 appended:%d  writerStatus:%d  writerError:%@", appended ? 1 : 0, writer.status.rawValue, writer.error?.localizedDescription ?? "nil")
            } else if frameCount % (Int64(frameRate) * 5) == 0 {
                NSLog("[VW] frame %lld appended:%d  writerStatus:%d", frameCount, appended ? 1 : 0, writer.status.rawValue)
            }
            lastVideoPTS = pts
            frameCount += 1
        }
    }

    /// Append an audio buffer as-is (SCKit delivers them at the correct sample rate).
    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        queue.async { [self] in
            guard sessionStarted, let audioInput else { return }

            if writer.status == .failed {
                reportFailureIfNeeded(writer.error ?? VideoWriterError.appendFailed(.audio))
                return
            }
            guard audioInput.isReadyForMoreMediaData else { return }

            let appended = audioInput.append(sampleBuffer)
            guard appended else {
                let error = writer.error ?? VideoWriterError.appendFailed(.audio)
                NSLog("[VW] appendAudio FAILED — status:%d error:%@", writer.status.rawValue, error.localizedDescription)
                reportFailureIfNeeded(error)
                return
            }
        }
    }

    /// Finalize the file. Calls the completion handler on the main queue.
    func finish(completion: @escaping (Error?) -> Void) {
        queue.async { [self] in
            NSLog("[VW] finish — sessionStarted:%d  frameCount:%lld  writerStatus:%d", sessionStarted ? 1 : 0, frameCount, writer.status.rawValue)

            if writer.status == .failed {
                let error = writer.error ?? VideoWriterError.finishFailed
                NSLog("[VW] finish early-fail — %@", error.localizedDescription)
                DispatchQueue.main.async { completion(error) }
                return
            }

            // If no frames arrived at all (e.g. permission denied), we still need
            // to start a session before finishWriting, or the file will be corrupt.
            if !sessionStarted {
                writer.startSession(atSourceTime: .zero)
            }
            videoInput.markAsFinished()
            audioInput?.markAsFinished()
            writer.finishWriting {
                NSLog("[VW] finishWriting done — status:%d  error:%@", self.writer.status.rawValue, self.writer.error?.localizedDescription ?? "nil")
                DispatchQueue.main.async {
                    completion(self.writer.status == .failed ? self.writer.error : nil)
                }
            }
        }
    }

    private func reportFailureIfNeeded(_ error: Error) {
        guard !didReportFailure else { return }
        didReportFailure = true
        NSLog("[VW] reportFailureIfNeeded — %@", error.localizedDescription)
        DispatchQueue.main.async { [onFailure] in
            onFailure?(error)
        }
    }
}

// MARK: - Errors

enum VideoWriterError: LocalizedError {
    case startFailed
    case finishFailed
    case appendFailed(MediaType)

    enum MediaType {
        case video
        case audio
    }

    var errorDescription: String? {
        switch self {
        case .startFailed:
            return "Failed to start the video writer. The output file may be in use or the codec settings are unsupported."
        case .finishFailed:
            return "Failed to finalize the video file."
        case .appendFailed(let type):
            switch type {
            case .video: return "Failed to append a video frame to the recording."
            case .audio: return "Failed to append an audio sample to the recording."
            }
        }
    }
}

// MARK: - CMSampleBuffer restamping

private extension CMSampleBuffer {
    func copyWithPTS(_ newPTS: CMTime, duration: CMTime) -> CMSampleBuffer? {
        var timingInfo = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: newPTS,
            decodeTimeStamp: .invalid
        )
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: self,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timingInfo,
            sampleBufferOut: &out
        )
        return out
    }
}
