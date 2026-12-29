import Foundation
import ffmpegkit

enum FFmpegMedia {
    /// MKV is normalized to an AVFoundation-readable MP4 before preview and frame conversion.
    /// Other formats continue through the existing AVFoundation path unchanged.
    static func prepareForConversion(_ source: URL) async throws -> URL {
        guard source.pathExtension.lowercased() == "mkv" else { return source }

        let output = URL.temporaryDirectory
            .appending(path: UUID().uuidString)
            .appendingPathExtension("mp4")

        func quoted(_ value: String) -> String {
            "\"" + value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }

        let command = [
            "-hide_banner",
            "-y",
            "-i", quoted(source.path),
            "-map", "0:v:0",
            "-map", "0:a:0?",
            "-sn",
            "-dn",
            "-c:v", "h264_videotoolbox",
            "-b:v", "20M",
            "-pix_fmt", "yuv420p",
            "-c:a", "aac",
            "-b:a", "192k",
            "-fps_mode", "passthrough",
            "-movflags", "+faststart",
            quoted(output.path)
        ].joined(separator: " ")

        let session: FFmpegSession? = await withCheckedContinuation {
            (continuation: CheckedContinuation<FFmpegSession?, Never>) in
            FFmpegKit.executeAsync(command, withCompleteCallback: { completed in
                continuation.resume(returning: completed)
            })
        }

        guard let session, session.getReturnCode()?.isValueSuccess() == true else {
            let details = [session?.getFailStackTrace(), session?.getOutput()]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            try? FileManager.default.removeItem(at: output)
            throw Failure(details.isEmpty ? "MKV decode failed. Please try another MKV file." : details)
        }

        let values = try output.resourceValues(forKeys: [.fileSizeKey])
        guard (values.fileSize ?? 0) > 0 else {
            try? FileManager.default.removeItem(at: output)
            throw Failure("MKV conversion produced an empty video.")
        }

        return output
    }
}
