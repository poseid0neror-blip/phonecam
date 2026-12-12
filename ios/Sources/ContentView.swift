import SwiftUI
import AVFoundation

@main
struct PhoneCamApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

final class KeepAlive {
    private let engine = AVAudioEngine()
    func start() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100)!
        buffer.frameLength = 44100 // zeros
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try? engine.start()
        node.scheduleBuffer(buffer, at: nil, options: .loops)
        node.play()
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    func makeUIView(context: Context) -> PreviewView { PreviewView(session: session) }
    func updateUIView(_ uiView: PreviewView, context: Context) {}
    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        init(session: AVCaptureSession) {
            super.init(frame: .zero)
            (layer as? AVCaptureVideoPreviewLayer)?.session = session
        }
        required init?(coder: NSCoder) { fatalError() }
    }
}

struct ContentView: View {
    @AppStorage("serverIp") private var serverIp = ""
    @StateObject private var model = StreamModel()

    var body: some View {
        ZStack {
            CameraPreview(session: model.engine.session)
                .ignoresSafeArea()
            VStack {
                HStack {
                    TextField("PC IP (192.168.0.112)", text: $serverIp)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.decimalPad)
                        .padding(8)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    Button(model.running ? "Stop" : "Start") {
                        model.toggle(ip: serverIp)
                    }
                    .buttonStyle(.borderedProminent)
                    Button {
                        model.engine.toggleCamera()
                    } label: {
                        Image(systemName: "camera.rotate")
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal)
                Spacer()
                Text(model.status)
                    .font(.footnote.monospaced())
                    .padding(6)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .padding(.bottom, 8)
            }
        }
        .onAppear { model.keepAlive.start() }
    }
}

final class StreamModel: ObservableObject {
    let engine = CameraEngine()
    let sender = Sender()
    let keepAlive = KeepAlive()
    @Published var running = false
    @Published var status = "idle"

    init() {
        sender.stateHandler = { [weak self] s in
            DispatchQueue.main.async { self?.status = s }
        }
        engine.statusHandler = { [weak self] s in
            DispatchQueue.main.async { self?.status = s }
        }
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.running else { return }
            self.status = "sent \(self.engine.framesSent) drop \(self.engine.framesDropped)"
        }
    }

    func toggle(ip: String) {
        if running {
            engine.stop()
            sender.disconnect()
            running = false
            status = "stopped"
        } else {
            guard !ip.isEmpty else { status = "enter PC ip"; return }
            sender.connect(host: ip, port: 7777)
            engine.start(sender: sender)
            running = true
        }
    }
}
