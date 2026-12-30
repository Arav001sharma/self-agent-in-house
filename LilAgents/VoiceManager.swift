import AVFoundation
import AppKit
import Foundation
import Speech

/// Handles fast on-device speech-to-text (auto-submitting after a short pause)
/// and optional spoken answers via AVSpeechSynthesizer for all Lil' Agents providers.
final class VoiceManager: NSObject {
    static let shared = VoiceManager()

    private static let voiceRepliesKey = "voiceRepliesEnabled"

    private let audioEngine = AVAudioEngine()
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale.current)
    private let synthesizer = AVSpeechSynthesizer()

    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var lastTranscript = ""

    private(set) var isListening = false

    var onPartialTranscript: ((String) -> Void)?
    var onFinalTranscript: ((String) -> Void)?
    var onListeningStateChanged: ((Bool) -> Void)?

    var isVoiceRepliesEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.voiceRepliesKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: Self.voiceRepliesKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.voiceRepliesKey)
            if !newValue { stopSpeaking() }
        }
    }

    // MARK: - Permissions

    func requestPermissions(completion: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { speechStatus in
            guard speechStatus == .authorized else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { micGranted in
                DispatchQueue.main.async { completion(micGranted) }
            }
        }
    }

    // MARK: - Listening

    func toggleListening() {
        if isListening {
            stopListening(submitIfAvailable: true)
        } else {
            startListening()
        }
    }

    func startListening() {
        guard !isListening else { return }
        stopSpeaking()

        requestPermissions { [weak self] granted in
            guard let self = self, granted else {
                NSLog("[LilAgents] Microphone or Speech Recognition permission not granted.")
                self?.onListeningStateChanged?(false)
                return
            }
            self.beginRecognitionSession()
        }
    }

    private func beginRecognitionSession() {
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            NSLog("[LilAgents] Speech recognizer unavailable.")
            onListeningStateChanged?(false)
            return
        }

        cancelRecognition()
        lastTranscript = ""

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if #available(macOS 13.0, *) {
            request.addsPunctuation = true
        }
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            NSLog("[LilAgents] Audio engine failed to start: %@", error.localizedDescription)
            cancelRecognition()
            onListeningStateChanged?(false)
            return
        }

        isListening = true
        onListeningStateChanged?(true)

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self = self else { return }
            if let result = result {
                let text = result.bestTranscription.formattedString
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    self.lastTranscript = text
                    DispatchQueue.main.async {
                        self.onPartialTranscript?(text)
                        self.resetSilenceTimer()
                    }
                }
                if result.isFinal {
                    DispatchQueue.main.async {
                        self.stopListening(submitIfAvailable: true)
                    }
                    return
                }
            }

            if error != nil && self.isListening {
                DispatchQueue.main.async {
                    self.stopListening(submitIfAvailable: !self.lastTranscript.isEmpty)
                }
            }
        }
    }

    func stopListening(submitIfAvailable: Bool) {
        let final = lastTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let wasListening = isListening
        isListening = false
        cancelRecognition()
        lastTranscript = ""

        if wasListening {
            onListeningStateChanged?(false)
        }
        if submitIfAvailable && !final.isEmpty {
            onFinalTranscript?(final)
        }
    }

    private func resetSilenceTimer() {
        silenceTimer?.invalidate()
        // Auto-submit very quickly (~0.6s after the user finishes speaking)
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
            self?.stopListening(submitIfAvailable: true)
        }
    }

    private func cancelRecognition() {
        silenceTimer?.invalidate()
        silenceTimer = nil

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)

        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    // MARK: - Speech Output (TTS)

    func speak(_ text: String) {
        guard isVoiceRepliesEnabled else { return }
        let cleaned = text
            .replacingOccurrences(of: "```[\\s\\S]*?```", with: " code block omitted ", options: .regularExpression)
            .replacingOccurrences(of: "[`*_#]+", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        stopSpeaking()
        let utterance = AVSpeechUtterance(string: String(cleaned.prefix(500)))
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.18
        synthesizer.speak(utterance)
    }

    func stopSpeaking() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }
}
