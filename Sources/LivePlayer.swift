import SwiftUI
import AVFoundation
import VideoToolbox
import UniformTypeIdentifiers

final class VideoSurface: UIView {
    let video = AVSampleBufferDisplayLayer()
    var angle: CGFloat = 0 { didSet { setNeedsLayout() } }
    override init(frame: CGRect) { super.init(frame: frame); layer.addSublayer(video); clipsToBounds = true }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        let turned = abs(sin(angle)) > 0.5
        video.setAffineTransform(.identity)
        video.bounds = CGRect(x: 0, y: 0, width: turned ? bounds.height : bounds.width,
                              height: turned ? bounds.width : bounds.height)
        video.position = CGPoint(x: bounds.midX, y: bounds.midY)
        video.setAffineTransform(CGAffineTransform(rotationAngle: angle))
    }
}

struct Surface: UIViewRepresentable {
    let view: VideoSurface
    func makeUIView(context: Context) -> VideoSurface { view }
    func updateUIView(_ uiView: VideoSurface, context: Context) {}
}

@MainActor final class LiveEngine: NSObject, ObservableObject {
    let surface = VideoSurface()
    let player = AVPlayer()
    @Published var time = 0.0
    @Published var length = 0.0
    @Published var playing = false
    @Published var live = true
    @Published var info = ""
    var rate: Float = 1
    var dragging = false
    private var output: AVPlayerItemVideoOutput?
    private var link: CADisplayLink?
    private var processor: VTFrameProcessor?
    private var pool: CVPixelBufferPool?
    private var previous: (buffer: CVPixelBuffer, time: CMTime)?
    private var busy = false
    private var shown = 0
    private var counted = CACurrentMediaTime()

    func open(_ url: URL) async {
        close()
        do {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { info = "No video found"; return }
            let (size, turn) = try await track.load(.naturalSize, .preferredTransform)
            length = try await asset.load(.duration).seconds
            let scale = min(1, 720 / min(size.width, size.height))
            let width = Int(size.width * scale) / 2 * 2, height = Int(size.height * scale) / 2 * 2

            var attributes: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            if VTLowLatencyFrameInterpolationConfiguration.isSupported,
               let config = VTLowLatencyFrameInterpolationConfiguration(frameWidth: width, frameHeight: height,
                                                                        numberOfInterpolatedFrames: 1) {
                let engine = VTFrameProcessor()
                try engine.startSession(configuration: config)
                processor = engine
                attributes = config.sourcePixelBufferAttributes as [String: Any]
                var target = config.destinationPixelBufferAttributes as [String: Any]
                for key in [kCVPixelBufferPixelFormatTypeKey as String] {
                    if let list = attributes[key] as? [OSType] { attributes[key] = list.first }
                    if let list = target[key] as? [OSType] { target[key] = list.first }
                }
                target[kCVPixelBufferWidthKey as String] = width
                target[kCVPixelBufferHeightKey as String] = height
                CVPixelBufferPoolCreate(nil, nil, target as CFDictionary, &pool)
            } else {
                info = "Live smoothing is not supported for this video"
            }
            attributes[kCVPixelBufferWidthKey as String] = width
            attributes[kCVPixelBufferHeightKey as String] = height

            let item = AVPlayerItem(asset: asset)
            let out = AVPlayerItemVideoOutput(pixelBufferAttributes: attributes)
            item.add(out)
            output = out
            surface.angle = atan2(turn.b, turn.a)
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            try? AVAudioSession.sharedInstance().setActive(true)
            player.replaceCurrentItem(with: item)
            link = CADisplayLink(target: self, selector: #selector(tick))
            link?.add(to: .main, forMode: .common)
            toggle()
        } catch { info = error.localizedDescription }
    }

    func close() {
        link?.invalidate(); link = nil
        player.pause(); player.replaceCurrentItem(with: nil)
        processor?.endSession(); processor = nil
        pool = nil; previous = nil; output = nil; playing = false; info = ""
    }

    func toggle() {
        guard player.currentItem != nil else { return }
        if playing { player.pause() } else {
            if time >= length - 0.2 { seek(0) }
            player.playImmediately(atRate: rate)
        }
        playing.toggle()
    }

    func setRate(_ value: Float) { rate = value; if playing { player.rate = value } }

    func seek(_ seconds: Double) {
        previous = nil
        time = min(max(0, seconds), length)
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func pauseForBackground() { player.pause(); playing = false }

    @objc private func tick() {
        guard let output else { return }
        if !dragging { time = player.currentTime().seconds }
        if playing && time >= length - 0.05 { playing = false }
        let now = CACurrentMediaTime()
        if now - counted >= 1 {
            if playing && processor != nil { info = "\(Int((Double(shown) / (now - counted)).rounded())) fps on screen" }
            shown = 0; counted = now
        }
        let at = output.itemTime(forHostTime: now)
        var stamp = CMTime.zero
        guard output.hasNewPixelBuffer(forItemTime: at),
              let buffer = output.copyPixelBuffer(forItemTime: at, itemTimeForDisplay: &stamp) else { return }
        let last = previous
        previous = (buffer, stamp)
        let cool = ![.serious, .critical].contains(ProcessInfo.processInfo.thermalState)
        guard live, cool, !busy, playing, let processor, let pool, let last else { show(buffer); return }
        let gap = stamp.seconds - last.time.seconds
        guard gap > 0.02, gap < 0.1 else { show(buffer); return }
        var middle: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &middle)
        let half = CMTime(seconds: last.time.seconds + gap / 2, preferredTimescale: 600000)
        guard let middle,
              let current = VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: stamp),
              let before = VTFrameProcessorFrame(buffer: last.buffer, presentationTimeStamp: last.time),
              let target = VTFrameProcessorFrame(buffer: middle, presentationTimeStamp: half),
              let parameters = VTLowLatencyFrameInterpolationParameters(sourceFrame: current, previousFrame: before,
                  interpolationPhase: [0.5], destinationFrames: [target])
        else { show(buffer); return }
        busy = true
        Task {
            do {
                try await processor.process(parameters: parameters)
                show(middle)
                try await Task.sleep(for: .seconds(gap / Double(rate) / 2))
            } catch { info = "Smoothing failed: \(error.localizedDescription)" }
            show(buffer)
            busy = false
        }
    }

    private func show(_ buffer: CVPixelBuffer) {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let renderer = surface.video.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
        shown += 1
    }
}

struct LiveView: View {
    @StateObject private var engine = LiveEngine()
    @Environment(\.scenePhase) private var phase
    @State private var picking = false
    @State private var fill = false

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Button { picking = true } label: { Label("Open", systemImage: "folder") }
                Spacer()
                Toggle("Live 60", isOn: $engine.live).fixedSize()
            }
            Surface(view: engine.surface).onTapGesture { engine.toggle() }
            Text(engine.info).font(.caption).foregroundStyle(.secondary)
            Slider(value: Binding(get: { engine.time }, set: { engine.time = $0 }), in: 0...max(engine.length, 0.1)) { editing in
                engine.dragging = editing
                if !editing { engine.seek(engine.time) }
            }
            HStack {
                Text(clock(engine.time)); Spacer(); Text(clock(engine.length))
            }.font(.caption.monospacedDigit())
            HStack {
                Menu {
                    ForEach([0.5, 1.0, 1.5, 2.0], id: \.self) { value in
                        Button("\(value, specifier: "%g")x") { engine.setRate(Float(value)) }
                    }
                } label: { Image(systemName: "speedometer") }
                Spacer()
                Button { engine.seek(engine.time - 10) } label: { Image(systemName: "gobackward.10") }
                Spacer()
                Button { engine.toggle() } label: {
                    Image(systemName: engine.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 56))
                }
                Spacer()
                Button { engine.seek(engine.time + 10) } label: { Image(systemName: "goforward.10") }
                Spacer()
                Button {
                    fill.toggle()
                    engine.surface.video.videoGravity = fill ? .resizeAspectFill : .resizeAspect
                } label: { Image(systemName: "aspectratio") }
            }.font(.title2)
        }
        .padding()
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .tint(.orange)
        .onChange(of: phase) { if phase == .background { engine.pauseForBackground() } }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.movie]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            let copy = URL.temporaryDirectory.appending(path: "live." + url.pathExtension)
            try? FileManager.default.removeItem(at: copy)
            do {
                try FileManager.default.copyItem(at: url, to: copy)
                Task { await engine.open(copy) }
            } catch { engine.info = error.localizedDescription }
            if access { url.stopAccessingSecurityScopedResource() }
        }
    }

    func clock(_ seconds: Double) -> String {
        let total = seconds.isFinite ? Int(seconds) : 0
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
