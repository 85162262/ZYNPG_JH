import AVFoundation
import Speech

/// 语音输入：仪表没有麦克风也没有键盘，所以收音放在 iPhone 上，
/// 识别结果实时回传，由 `WorkBuddyHost` 决定是执行本机指令还是问 AI。
final class WorkBuddyVoice {
    static let shared = WorkBuddyVoice()

    /// 边说边出的中间结果，用来在仪表上显示“正在听的这句话”。
    var onPartial: ((String) -> Void)?
    /// 一段话结束（识别完成、手动停止或超时）后的最终文本。
    var onFinal: ((String) -> Void)?
    var onListeningChanged: ((Bool) -> Void)?
    var onError: ((String) -> Void)?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var timeout: DispatchWorkItem?
    private var lastText = ""
    private(set) var isListening = false

    private init() {}

    func start() {
        guard !isListening else { return }
        guard let recognizer, recognizer.isAvailable else {
            onError?("语音识别暂不可用，请检查网络后重试")
            return
        }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                guard status == .authorized else {
                    self.onError?("未授权语音识别：设置 › 隐私与安全性 › 语音识别")
                    return
                }
                self.requestMicrophone { granted in
                    guard granted else {
                        self.onError?("未授权麦克风：设置 › 隐私与安全性 › 麦克风")
                        return
                    }
                    self.begin(recognizer)
                }
            }
        }
    }

    /// 手动停止：把已经识别出来的半句话当作最终文本交出去。
    func stop() {
        guard isListening else { return }
        finish(nil)
    }

    private func requestMicrophone(_ completion: @escaping (Bool) -> Void) {
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission { completion($0) }
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission { completion($0) }
        }
    }

    private func begin(_ recognizer: SFSpeechRecognizer) {
        do {
            let session = AVAudioSession.sharedInstance()
            // 只收音：不切扬声器、不打断 CarPlay 的播放路由（说完立刻还原）。
            try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition {
                // 车机场景网络不稳，优先本机识别；不支持时自动走在线识别。
                request.requiresOnDeviceRecognition = true
            }
            self.request = request
            lastText = ""

            let input = engine.inputNode
            input.removeTap(onBus: 0)
            let format = input.inputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                request.append(buffer)
            }
            engine.prepare()
            try engine.start()

            isListening = true
            onListeningChanged?(true)

            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                guard let self else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    DispatchQueue.main.async {
                        self.lastText = text
                        self.onPartial?(text)
                        if result.isFinal { self.finish(text) }
                    }
                }
                if error != nil, self.isListening {
                    // 静音超时、网络抖动都会走到这里：拿已有的半句话收尾，不弹错。
                    DispatchQueue.main.async { self.finish(nil) }
                }
            }

            let work = DispatchWorkItem { [weak self] in self?.finish(nil) }
            timeout = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
        } catch {
            onError?("麦克风启动失败：\(error.localizedDescription)")
            teardown()
        }
    }

    private func finish(_ text: String?) {
        let final = (text ?? lastText).trimmingCharacters(in: .whitespacesAndNewlines)
        teardown()
        if !final.isEmpty { onFinal?(final) }
    }

    private func teardown() {
        timeout?.cancel()
        timeout = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        request = nil
        task?.cancel()
        task = nil
        if isListening {
            isListening = false
            onListeningChanged?(false)
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
