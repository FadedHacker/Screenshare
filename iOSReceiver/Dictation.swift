import AVFoundation
import Speech

/// Voice typing for the laptop keyboard: listens to the phone's microphone and transcribes as you
/// talk. Uses on-device recognition when the phone supports it for the current language, so the
/// audio stays on the phone. The text is only typed on the Mac when the user sends it.
@MainActor
final class Dictation: ObservableObject {
    enum State: Equatable {
        case idle
        case starting
        case listening
        /// Why it can't listen (permission off, no recognizer for this language).
        case unavailable(String)
    }

    @Published private(set) var state: State = .idle
    /// What's been heard so far (partial results update it as you talk).
    @Published private(set) var transcript = ""

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let recognizer = SFSpeechRecognizer()

    var isActive: Bool { state == .starting || state == .listening }

    /// Asks for permission the first time, then starts listening.
    func start() async {
        guard !isActive else { return }
        transcript = ""
        state = .starting
        guard await Self.speechAllowed() else {
            state = .unavailable("Allow Speech Recognition for Screenshare in Settings › Privacy & Security.")
            return
        }
        guard await AVAudioApplication.requestRecordPermission() else {
            state = .unavailable("Allow the microphone for Screenshare in Settings › Privacy & Security.")
            return
        }
        guard let recognizer, recognizer.isAvailable else {
            state = .unavailable("Voice typing isn't available for this phone's language right now.")
            return
        }
        guard state == .starting else { return } // cancelled while asking
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
            self.request = request

            let input = engine.inputNode
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
                request.append(buffer)
            }
            engine.prepare()
            try engine.start()

            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let done = error != nil || (result?.isFinal ?? false)
                Task { @MainActor in
                    guard let self, self.request === request else { return }
                    if let text { self.transcript = text }
                    if done, self.state == .listening, error != nil, self.transcript.isEmpty { self.stopAudio() }
                }
            }
            state = .listening
        } catch {
            stopAudio()
            state = .unavailable("Couldn't start the microphone (\(error.localizedDescription)).")
        }
    }

    /// Stops listening and returns what was heard (empty if nothing).
    func finish() -> String {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        stopAudio()
        return text
    }

    /// Stops listening and throws the text away.
    func cancel() {
        stopAudio()
    }

    /// Clears a "can't listen" message.
    func dismissProblem() {
        if case .unavailable = state { state = .idle }
    }

    private func stopAudio() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        transcript = ""
        if isActive { state = .idle }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private static func speechAllowed() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { done in
                SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0 == .authorized) }
            }
        default: return false
        }
    }
}
