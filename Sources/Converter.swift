import AVFoundation
import VideoToolbox

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

enum Converter {
    static func run(_ url: URL, fps: Int, slow: Int, progress: @escaping (Double) -> Void) async throws -> URL {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure("Video nahi mila") }
        let (size, transform, range) = try await track.load(.naturalSize, .preferredTransform, .timeRange)
        let width = Int(size.width), height = Int(size.height)

        guard let config = VTFrameRateConversionConfiguration(frameWidth: width, frameHeight: height,
            usePrecomputedFlow: false, qualityPrioritization: .normal, revision: .revision1)
        else { throw Failure("Ye resolution supported nahi hai, 1080p video try karein") }

        var attributes = config.sourcePixelBufferAttributes as [String: Any]
        let key = kCVPixelBufferPixelFormatTypeKey as String
        let format = (attributes[key] as? [OSType])?.first ?? (attributes[key] as? OSType)
            ?? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        attributes[key] = format

        let reader = try AVAssetReader(asset: asset)
        let source = AVAssetReaderTrackOutput(track: track, outputSettings: attributes)
        reader.add(source)

        let silent = URL.temporaryDirectory.appending(path: UUID().uuidString + ".mov")
        let writer = try AVAssetWriter(outputURL: silent, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: width * height * fps / 8]])
        input.transform = transform
        input.expectsMediaDataInRealTime = false
        var outputAttributes = config.destinationPixelBufferAttributes as [String: Any]
        outputAttributes[key] = format
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: outputAttributes)
        writer.add(input)

        guard reader.startReading(), writer.startWriting() else { throw writer.error ?? reader.error ?? Failure("Start nahi hua") }
        writer.startSession(atSourceTime: .zero)

        let processor = VTFrameProcessor()
        try processor.startSession(configuration: config)
        defer { processor.endSession() }

        var index = 0
        let step = 1.0 / Double(fps * slow)
        let start = range.start.seconds, duration = range.duration.seconds

        func write(_ buffer: CVPixelBuffer) async throws {
            while !input.isReadyForMoreMediaData {
                if writer.status == .failed { throw writer.error ?? Failure("Write fail") }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps)))
            else { throw writer.error ?? Failure("Write fail") }
            index += 1
        }

        var current = source.copyNextSampleBuffer()
        while let a = current, let first = CMSampleBufferGetImageBuffer(a) {
            let next = source.copyNextSampleBuffer()
            let ta = a.presentationTimeStamp.seconds
            let tb = next?.presentationTimeStamp.seconds ?? (start + duration)
            var t = start + Double(index) * step
            var planned = index
            var phases: [Float] = []
            var frames: [VTFrameProcessorFrame] = []
            while t < tb - 0.000001 {
                let phase = Float((t - ta) / (tb - ta))
                if next != nil, phase > 0.02 {
                    var buffer: CVPixelBuffer?
                    if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
                    guard let buffer, let frame = VTFrameProcessorFrame(buffer: buffer,
                        presentationTimeStamp: CMTime(seconds: t, preferredTimescale: 600000))
                    else { throw Failure("Memory kam hai") }
                    phases.append(phase); frames.append(frame)
                } else {
                    try await write(first)
                }
                planned += 1
                t = start + Double(planned) * step
            }
            if !frames.isEmpty, let b = next, let second = CMSampleBufferGetImageBuffer(b) {
                guard let f1 = VTFrameProcessorFrame(buffer: first, presentationTimeStamp: a.presentationTimeStamp),
                      let f2 = VTFrameProcessorFrame(buffer: second, presentationTimeStamp: b.presentationTimeStamp),
                      let parameters = VTFrameRateConversionParameters(sourceFrame: f1, nextFrame: f2,
                          opticalFlow: nil, interpolationPhase: phases, submissionMode: .random, destinationFrames: frames)
                else { throw Failure("Frame process nahi hua") }
                try await processor.process(parameters: parameters)
                for frame in frames { try await write(frame.buffer) }
            }
            progress(min((tb - start) / duration, 1))
            current = next
        }
        if reader.status == .failed { throw reader.error ?? Failure("Read fail") }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? Failure("Save fail") }

        // Normal speed par original audio jodein; slow motion bina awaaz ke
        guard slow == 1, let audio = try await asset.loadTracks(withMediaType: .audio).first else { return silent }
        let mix = AVMutableComposition()
        let video = AVURLAsset(url: silent)
        guard let v = try await video.loadTracks(withMediaType: .video).first,
              let mv = mix.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let ma = mix.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return silent }
        let length = try await video.load(.duration)
        try mv.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: v, at: .zero)
        mv.preferredTransform = transform
        let audioRange = try await audio.load(.timeRange)
        try ma.insertTimeRange(CMTimeRange(start: audioRange.start, duration: min(length, audioRange.duration)), of: audio, at: .zero)
        let final = URL.temporaryDirectory.appending(path: UUID().uuidString + ".mov")
        guard let export = AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetPassthrough) else { return silent }
        try await export.export(to: final, as: .mov)
        try? FileManager.default.removeItem(at: silent)
        return final
    }
}
