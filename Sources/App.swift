import SwiftUI
import PhotosUI
import AVKit
import Photos

@main struct SmoothClipApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct Movie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { file in
            let copy = URL.temporaryDirectory.appending(path: UUID().uuidString + ".mov")
            try FileManager.default.copyItem(at: file.file, to: copy)
            return Movie(url: copy)
        }
    }
}

struct ContentView: View {
    @State private var item: PhotosPickerItem?
    @State private var input: URL?
    @State private var output: URL?
    @State private var player = AVPlayer()
    @State private var fps = 60
    @State private var slow = 1
    @State private var length = 0.0
    @State private var from = 0.0
    @State private var to = 0.0
    @State private var usedFrom = 0.0
    @State private var usedSlow = 1
    @State private var smooth = false
    @State private var progress = 0.0
    @State private var began = Date()
    @State private var task: Task<Void, Never>?
    @State private var hot = false
    @State private var message = ""
    var busy: Bool { task != nil }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("SmoothClip").font(.largeTitle.bold())
                PhotosPicker(selection: $item, matching: .videos) {
                    Label("Video chunein", systemImage: "film").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).disabled(busy)

                if input != nil {
                    VideoPlayer(player: player).frame(height: 380)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                    if output != nil {
                        Picker("Compare", selection: $smooth) {
                            Text("Before").tag(false); Text("After").tag(true)
                        }.pickerStyle(.segmented)
                    }
                    card {
                        Text(String(format: "Trim: %.1fs se %.1fs", from, to))
                        Slider(value: $from, in: 0...max(length, 0.1))
                        Slider(value: $to, in: 0...max(length, 0.1))
                        Picker("FPS", selection: $fps) {
                            Text("60 fps").tag(60); Text("120 fps").tag(120)
                        }.pickerStyle(.segmented)
                        Picker("Speed", selection: $slow) {
                            Text("Normal").tag(1); Text("Slow 2x").tag(2); Text("Slow 4x").tag(4)
                        }.pickerStyle(.segmented)
                    }.disabled(busy)

                    if busy {
                        card {
                            ProgressView(value: progress)
                            Text(status).monospacedDigit()
                            Button("Cancel", role: .destructive) { task?.cancel() }
                        }
                    } else {
                        Button { convert() } label: {
                            Label("Smooth banayein", systemImage: "sparkles").frame(maxWidth: .infinity)
                        }.buttonStyle(.borderedProminent).disabled(to - from < 0.2)
                        if output != nil {
                            Button("Photos me save karein") { save() }.buttonStyle(.bordered)
                        }
                    }
                }
                Text(message).foregroundStyle(.secondary)
            }.padding()
        }
        .controlSize(.large)
        .tint(.indigo)
        .preferredColorScheme(.dark)
        .onChange(of: item) { load() }
        .onChange(of: smooth) { compare() }
    }

    func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 12, content: content).padding()
            .frame(maxWidth: .infinity)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
    }

    var status: String {
        if hot { return "Phone garam hai, thanda hone ka wait..." }
        let percent = "\(Int(progress * 100))%"
        guard progress > 0.03 else { return percent }
        let left = Int(Date().timeIntervalSince(began) / progress * (1 - progress))
        return "\(percent), lagbhag \(left / 60)m \(left % 60)s baaki"
    }

    func clean(_ url: URL?) { if let url { try? FileManager.default.removeItem(at: url) } }

    func show(_ url: URL) { player.replaceCurrentItem(with: AVPlayerItem(url: url)) }

    // Before aur After me same scene par rahein
    func compare() {
        guard let input, let output else { return }
        let now = player.currentTime().seconds
        let target = smooth ? (now - usedFrom) * Double(usedSlow) : now / Double(usedSlow) + usedFrom
        show(smooth ? output : input)
        player.seek(to: CMTime(seconds: max(0, target), preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func load() {
        Task {
            player.replaceCurrentItem(with: nil)
            clean(input); clean(output); input = nil; output = nil; smooth = false; message = ""
            do {
                guard let url = try await item?.loadTransferable(type: Movie.self)?.url else { return }
                length = try await AVURLAsset(url: url).load(.duration).seconds
                from = 0; to = length; input = url
                show(url)
            } catch { message = error.localizedDescription }
        }
    }

    func convert() {
        guard let input else { return }
        player.pause(); smooth = false; show(input)
        clean(output); output = nil
        progress = 0; hot = false; message = ""; began = Date()
        UIApplication.shared.isIdleTimerDisabled = true
        let start = from, end = to, speed = slow, rate = fps
        task = Task {
            do {
                let result = try await Converter.run(input, fps: rate, slow: speed, trim: start...end,
                    progress: { value in Task { @MainActor in progress = value } },
                    hot: { value in Task { @MainActor in hot = value } })
                usedFrom = start; usedSlow = speed
                output = result; smooth = true; message = "Ho gaya!"
            } catch {
                message = Task.isCancelled ? "Cancel kar diya" : "Error: \(error.localizedDescription)"
            }
            task = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    func save() {
        guard let output else { return }
        PHPhotoLibrary.shared().performChanges {
            _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: output)
        } completionHandler: { ok, error in
            Task { @MainActor in message = ok ? "Save ho gaya" : (error?.localizedDescription ?? "Save nahi hua") }
        }
    }
}
