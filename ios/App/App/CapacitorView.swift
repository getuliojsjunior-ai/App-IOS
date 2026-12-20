import SwiftUI
import Capacitor
import WebKit
import AVFoundation

public struct CapacitorView: UIViewControllerRepresentable {
    public init() {}

    public func makeUIViewController(context: Context) -> CAPBridgeViewController {
        LeaozinhoBridgeViewController()
    }

    public func updateUIViewController(_ vc: CAPBridgeViewController, context: Context) {}
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(_ delegate: WKScriptMessageHandler) {
        self.delegate = delegate
        super.init()
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

final class LeaozinhoBridgeViewController: CAPBridgeViewController, WKScriptMessageHandler {
    private var audioEngine: AVAudioEngine?
    private var isCapturing = false
    private var handlerRegistered = false

    override func viewDidLoad() {
        super.viewDidLoad()
        registerMicHandlerIfNeeded()
    }

    override func capacitorDidLoad() {
        super.capacitorDidLoad()
        registerMicHandlerIfNeeded()
    }

    deinit {
        stopNativeMic()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "iosNativeMic")
    }

    private func registerMicHandlerIfNeeded() {
        guard !handlerRegistered, let controller = webView?.configuration.userContentController else {
            return
        }
        controller.add(WeakScriptMessageHandler(self), name: "iosNativeMic")
        handlerRegistered = true
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == "iosNativeMic" else { return }
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else {
            return
        }

        if action == "start" {
            startNativeMic()
        } else if action == "stop" {
            stopNativeMic()
        }
    }

    private func startNativeMic() {
        stopNativeMic()

        let handlePermission: (Bool) -> Void = { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard granted else {
                    self.notifyError("Permissão de microfone negada. Libere o microfone nos Ajustes do iPhone.")
                    return
                }
                self.beginAudioEngineCapture()
            }
        }

        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission(completionHandler: handlePermission)
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission(handlePermission)
        }
    }

    private func beginAudioEngineCapture() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playAndRecord,
                mode: .voiceChat,
                options: [.defaultToSpeaker, .allowBluetooth]
            )
            try session.setPreferredSampleRate(16000)
            try session.setActive(true)

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)

            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                notifyError("Microfone indisponível neste dispositivo.")
                return
            }

            guard let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: 16000,
                channels: 1,
                interleaved: true
            ),
            let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                notifyError("Não foi possível inicializar a captura de áudio 16kHz.")
                return
            }

            isCapturing = true
            audioEngine = engine

            inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
                guard let self = self, self.isCapturing else { return }

                let ratio = targetFormat.sampleRate / inputFormat.sampleRate
                let outputCapacity = max(1, AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64)
                guard let convertedBuffer = AVAudioPCMBuffer(
                    pcmFormat: targetFormat,
                    frameCapacity: outputCapacity
                ) else { return }

                var supplied = false
                var convError: NSError?
                let status = converter.convert(to: convertedBuffer, error: &convError) { _, outStatus in
                    if supplied {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    supplied = true
                    outStatus.pointee = .haveData
                    return buffer
                }

                guard convError == nil,
                      (status == .haveData || status == .inputRanDry),
                      convertedBuffer.frameLength > 0,
                      let int16Ptr = convertedBuffer.int16ChannelData?[0] else {
                    return
                }

                let frameCount = Int(convertedBuffer.frameLength)
                var sumSq: Double = 0
                for i in 0..<frameCount {
                    let norm = Double(int16Ptr[i]) / 32768.0
                    sumSq += norm * norm
                }
                let rms = sqrt(sumSq / Double(frameCount))
                let level = min(1.0, rms * 4.5)

                let byteCount = frameCount * MemoryLayout<Int16>.size
                let data = Data(bytes: int16Ptr, count: byteCount)
                let base64 = data.base64EncodedString()
                let levelStr = String(format: "%.4f", level)

                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.isCapturing else { return }
                    self.webView?.evaluateJavaScript(
                        "window.__onIosMicData && window.__onIosMicData('\(base64)', \(levelStr));",
                        completionHandler: nil
                    )
                }
            }

            engine.prepare()
            try engine.start()

            webView?.evaluateJavaScript(
                "window.__onIosMicReady && window.__onIosMicReady();",
                completionHandler: nil
            )
        } catch {
            stopNativeMic()
            notifyError("Erro ao iniciar microfone nativo: \(error.localizedDescription)")
        }
    }

    private func stopNativeMic() {
        isCapturing = false
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            audioEngine = nil
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func notifyError(_ message: String) {
        let jsString: String
        if let data = try? JSONEncoder().encode(message),
           let encoded = String(data: data, encoding: .utf8) {
            jsString = encoded
        } else {
            jsString = "\"Erro ao acessar o microfone no iOS.\""
        }
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(
                "window.__onIosMicError && window.__onIosMicError(\(jsString));",
                completionHandler: nil
            )
        }
    }
}
