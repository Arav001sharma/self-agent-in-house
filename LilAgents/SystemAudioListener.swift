import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit
import Speech

/// Captures live macOS system audio (browser videos, YouTube, calls, etc.) using
/// ScreenCaptureKit (macOS 13.0+) and transcribes it continuously via SFSpeechRecognizer.
/// Reuses the existing macOS Screen Recording permission — no virtual audio drivers needed.
final class SystemAudioListener: NSObject, SCStreamOutput, SCStreamDelegate {
    static let shared = SystemAudioListener()

    private let audioQueue = DispatchQueue(label: "com.lilagents.systemaudio", qos: .userInitiated)
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale.current)

    private var stream: SCStream?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var restartWorkItem: DispatchWorkItem?

    private var transcriptSegments: [String] = []
    private var currentPartial = ""
    private let lock = NSLock()

    private(set) var isListening = false
    var onStateChanged: ((Bool) -> Void)?
    var onTranscriptChanged: ((String) -> Void)?

    // MARK: - Public API

    func toggle() {
        if isListening {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard !isListening else { return }

        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            guard let self = self else { return }
            guard status == .authorized else {
                NSLog("[LilAgents] Speech recognition permission not authorized for system audio.")
                DispatchQueue.main.async { self.onStateChanged?(false) }
                return
            }
            self.startCaptureStream()
        }
    }

    func stop() {
        restartWorkItem?.cancel()
        restartWorkItem = nil

        let wasListening = isListening
        isListening = false

        stopRecognition()

        if let activeStream = stream {
            stream = nil
            activeStream.stopCapture { error in
                if let error = error {
                    NSLog("[LilAgents] Failed to stop system audio stream: %@", error.localizedDescription)
                }
            }
        }

        if wasListening {
            DispatchQueue.main.async { self.onStateChanged?(false) }
        }
    }

    func clearTranscript() {
        lock.lock()
        transcriptSegments.removeAll()
        currentPartial = ""
        lock.unlock()
    }

    func latestTranscript(maxChars: Int = 1200) -> String {
        lock.lock()
        var parts = transcriptSegments
        if !currentPartial.isEmpty {
            parts.append(currentPartial)
        }
        lock.unlock()

        let joined = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if joined.count <= maxChars { return joined }
        return "…" + String(joined.suffix(maxChars))
    }

    /// Optional context block appended alongside screen context when system audio is active.
    func contextBlock() -> String? {
        let text = latestTranscript(maxChars: 1000)
        guard isListening || !text.isEmpty else { return nil }
        if text.isEmpty {
            return "Live System Audio Transcript: (listening, no speech detected yet)"
        }
        return "Live System Audio Transcript:\n\(text)"
    }

    // MARK: - ScreenCaptureKit Capture

    private func startCaptureStream() {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, error in
            guard let self = self else { return }
            if let error = error {
                NSLog("[LilAgents] ScreenCaptureKit error: %@", error.localizedDescription)
                DispatchQueue.main.async { self.onStateChanged?(false) }
                return
            }
            guard let display = content?.displays.first else {
                NSLog("[LilAgents] No display available for system audio capture.")
                DispatchQueue.main.async { self.onStateChanged?(false) }
                return
            }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48000
            config.channelCount = 2
            // Minimal video footprint since we only need system audio
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

            let scStream = SCStream(filter: filter, configuration: config, delegate: self)
            do {
                try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.audioQueue)
            } catch {
                NSLog("[LilAgents] Failed to add system audio output: %@", error.localizedDescription)
                DispatchQueue.main.async { self.onStateChanged?(false) }
                return
            }

            self.stream = scStream
            self.beginRecognitionSession()

            scStream.startCapture { startError in
                if let startError = startError {
                    NSLog("[LilAgents] Failed to start system audio capture: %@", startError.localizedDescription)
                    self.stop()
                    return
                }
                self.isListening = true
                DispatchQueue.main.async { self.onStateChanged?(true) }
            }
        }
    }

    // MARK: - Speech Recognition

    private func beginRecognitionSession() {
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            NSLog("[LilAgents] Speech recognizer unavailable for system audio.")
            return
        }

        stopRecognition()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if #available(macOS 13.0, *) {
            request.addsPunctuation = true
        }
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self = self else { return }
            if let result = result {
                let text = result.bestTranscription.formattedString
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    self.lock.lock()
                    if result.isFinal {
                        self.transcriptSegments.append(text)
                        if self.transcriptSegments.count > 20 {
                            self.transcriptSegments.removeFirst(self.transcriptSegments.count - 20)
                        }
                        self.currentPartial = ""
                    } else {
                        self.currentPartial = text
                    }
                    self.lock.unlock()

                    let snapshot = self.latestTranscript(maxChars: 1200)
                    DispatchQueue.main.async {
                        self.onTranscriptChanged?(snapshot)
                    }
                }

                if result.isFinal && self.isListening {
                    self.scheduleRecognitionRestart(delay: 0.15)
                }
            }

            if error != nil && self.isListening {
                self.commitPartial()
                self.scheduleRecognitionRestart(delay: 0.5)
            }
        }
    }

    private func commitPartial() {
        lock.lock()
        if !currentPartial.isEmpty {
            transcriptSegments.append(currentPartial)
            if transcriptSegments.count > 20 {
                transcriptSegments.removeFirst(transcriptSegments.count - 20)
            }
            currentPartial = ""
        }
        lock.unlock()
    }

    private func scheduleRecognitionRestart(delay: TimeInterval) {
        restartWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.isListening else { return }
            self.beginRecognitionSession()
        }
        restartWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func stopRecognition() {
        restartWorkItem?.cancel()
        restartWorkItem = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    // MARK: - SCStreamOutput & SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .audio else { return }
        guard sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        recognitionRequest?.appendAudioSampleBuffer(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("[LilAgents] System audio stream stopped with error: %@", error.localizedDescription)
        stop()
    }
}
