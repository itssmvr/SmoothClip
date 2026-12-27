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
    @State private var player: AVPlayer?
    @State private var output: URL?
    @State private var fps = 60
    @State private var slow = 1
    @State private var progress = 0.0
    @State private var busy = false
    @State private var message = ""

    var body: some View {
        NavigationStack {
            Form {
                PhotosPicker("Video chunein", selection: $item, matching: .videos).disabled(busy)
                if let player { VideoPlayer(player: player).frame(height: 300) }
                Picker("Frame rate", selection: $fps) {
                    Text("60 fps").tag(60); Text("120 fps").tag(120)
                }.pickerStyle(.segmented)
                Picker("Speed", selection: $slow) {
                    Text("Normal").tag(1); Text("Slow 2x").tag(2); Text("Slow 4x").tag(4)
                }.pickerStyle(.segmented)
                Button("Convert karein") { convert() }.disabled(input == nil || busy)
                if busy { ProgressView(value: progress) }
                if output != nil { Button("Photos me save karein") { save() }.disabled(busy) }
                if !message.isEmpty { Text(message) }
            }
            .navigationTitle("SmoothClip")
        }
        .onChange(of: item) {
            Task {
                clean(input); clean(output); input = nil; output = nil; player = nil
                do {
                    input = try await item?.loadTransferable(type: Movie.self)?.url
                    if let input { player = AVPlayer(url: input) }
                } catch { message = error.localizedDescription }
            }
        }
    }

    func clean(_ url: URL?) { if let url { try? FileManager.default.removeItem(at: url) } }

    func convert() {
        guard let input else { return }
        busy = true; progress = 0; message = ""
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            do {
                clean(output); output = nil
                let result = try await Converter.run(input, fps: fps, slow: slow) { value in
                    Task { @MainActor in progress = value }
                }
                output = result; player = AVPlayer(url: result); message = "Ho gaya!"
            } catch { message = "Error: \(error.localizedDescription)" }
            busy = false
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
