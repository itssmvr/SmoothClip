import AVFoundation
import ffmpegkit

enum FFmpegMedia {
    /// Converts MKV into an MP4 that AVFoundation can decode.
    /// It first remuxes the video stream (fast and lossless), then falls back
    /// to VideoToolbox H.264 encoding only when the original codec is unsupported.
    static func prepareForConversion(_ source: URL) async throws -> URL {
        guard source.pathExtension.lowercased() == "mkv" else { return source }

        let remuxed = temporaryMP4()
        let remuxSession = await run([
            "-hide_banner", "-y",
            "-i", quoted(source.path),
            "-map", "0:V:0",
            "-map", "0:a:0?",
            "-sn", "-dn",
            "-c:v", "copy",
            "-c:a", "aac",
            "-b:a", "192k",
            "-movflags", "+faststart",
            quoted(remuxed.path)
        ])

        if succeeded(remuxSession), await canDecodeFirstVideoFrame(remuxed) {
            return remuxed
        }
        try? FileManager.default.removeItem(at: remuxed)

        let transcoded = temporaryMP4()
        let transcodeSession = await run([
            "-hide_banner", "-y",
            "-i", quoted(source.path),
            "-map", "0:V:0",
            "-map", "0:a:0?",
            "-sn", "-dn",
            "-c:v", "h264_videotoolbox",
            "-b:v", "20M",
            "-pix_fmt", "yuv420p",
            "-c:a", "aac",
            "-b:a", "192k",
            "-fps_mode", "passthrough",
            "-movflags", "+faststart",
            quoted(transcoded.path)
        ])

        guard succeeded(transcodeSession), await canDecodeFirstVideoFrame(transcoded) else {
            let details = [transcodeSession?.getFailStackTrace(), transcodeSession?.getOutput()]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            try? FileManager.default.removeItem(at: transcoded)
            throw Failure(details.isEmpty
                ? "This MKV video codec could not be decoded on this iPhone."
                : details)
        }

        return transcoded
    }

    private static func temporaryMP4() -> URL {
        URL.temporaryDirectory
            .appending(path: UUID().uuidString)
            .appendingPathExtension("mp4")
    }

    private static func quoted(_ value: String) -> String {
        "\"" + value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func run(_ arguments: [String]) async -> FFmpegSession? {
        let command = arguments.joined(separator: " ")
        return await withCheckedContinuation {
            (continuation: CheckedContinuation<FFmpegSession?, Never>) in
            FFmpegKit.executeAsync(command, withCompleteCallback: { completed in
                continuation.resume(returning: completed)
            })
        }
    }

    private static func succeeded(_ session: FFmpegSession?) -> Bool {
        session?.getReturnCode()?.isValueSuccess() == true
    }

    private static func canDecodeFirstVideoFrame(_ url: URL) async -> Bool {
        do {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                return false
            }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(
                track: track,
                outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
            )
            guard reader.canAdd(output) else { return false }
            reader.add(output)
            guard reader.startReading() else { return false }
            let sample = output.copyNextSampleBuffer()
            let readable = sample != nil && reader.status != .failed
            reader.cancelReading()
            return readable
        } catch {
            return false
        }
    }
}
