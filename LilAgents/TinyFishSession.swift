import AppKit
import Foundation

// MARK: - TinyFish Configuration

struct TinyFishConfig {
    var apiKey: String

    private static let defaults = UserDefaults.standard
    private static let apiKeyStorageKey = "tinyFishApiKey"

    static func load() -> TinyFishConfig {
        var key = defaults.string(forKey: apiKeyStorageKey) ?? ""
        if key.isEmpty {
            key = ProcessInfo.processInfo.environment["TINYFISH_API_KEY"] ?? ""
        }
        if key.isEmpty {
            // Also inspect ~/.zshrc directly for GUI launched processes
            let zshrcURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zshrc")
            if let content = try? String(contentsOf: zshrcURL, encoding: .utf8) {
                for line in content.components(separatedBy: "\n") {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("export TINYFISH_API_KEY=") {
                        var val = String(trimmed.dropFirst("export TINYFISH_API_KEY=".count))
                        val = val.trimmingCharacters(in: CharacterSet(charactersIn: "\"'\n\r\t "))
                        if !val.isEmpty {
                            key = val
                            defaults.set(key, forKey: apiKeyStorageKey)
                            break
                        }
                    }
                }
            }
        }
        return TinyFishConfig(apiKey: key)
    }

    func save() {
        Self.defaults.set(apiKey, forKey: Self.apiKeyStorageKey)
    }
}

// MARK: - TinyFish Session

class TinyFishSession: NSObject, AgentSession, URLSessionDataDelegate {
    private var dataTask: URLSessionDataTask?
    private var urlSession: URLSession?
    private var buffer = ""
    private var activeRunId: String?

    private(set) var isRunning = false
    private(set) var isBusy = false
    var history: [AgentMessage] = []

    var onText: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onToolUse: ((String, [String: Any]) -> Void)?
    var onToolResult: ((String, Bool) -> Void)?
    var onSessionReady: (() -> Void)?
    var onTurnComplete: (() -> Void)?
    var onProcessExit: (() -> Void)?

    private var config: TinyFishConfig {
        TinyFishConfig.load()
    }

    // MARK: - Lifecycle

    func start() {
        let key = config.apiKey
        if key.isEmpty {
            let msg = "TinyFish API key not found.\n\nSet TINYFISH_API_KEY in ~/.zshrc or configure it via the Provider settings menu."
            onError?(msg)
            history.append(AgentMessage(role: .error, text: msg))
            return
        }

        isRunning = true
        onSessionReady?()
    }

    func send(message: String) {
        send(message: message, screenContext: nil)
    }

    func send(message: String, screenContext: String?) {
        let key = config.apiKey
        guard isRunning, !key.isEmpty else {
            onError?("TinyFish is not connected. Please check your API key.")
            return
        }

        isBusy = true
        history.append(AgentMessage(role: .user, text: message))

        // Extract URL from user's message only so OCR URLs don't override it
        let detectedUrl = extractURL(from: message) ?? "https://www.google.com"
        let goal = ScreenContextFormatter.wrap(message: message, screenContext: screenContext)

        guard let requestUrl = URL(string: "https://agent.tinyfish.ai/v1/automation/run-sse") else {
            onError?("Invalid TinyFish endpoint URL.")
            isBusy = false
            return
        }

        var req = URLRequest(url: requestUrl)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "X-API-Key")

        let body: [String: Any] = [
            "url": detectedUrl,
            "goal": goal
        ]

        guard let httpBody = try? JSONSerialization.data(withJSONObject: body) else {
            onError?("Failed to encode request payload.")
            isBusy = false
            return
        }
        req.httpBody = httpBody

        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest = 180
        sessionConfig.timeoutIntervalForResource = 300
        let session = URLSession(configuration: sessionConfig, delegate: self, delegateQueue: OperationQueue.main)
        self.urlSession = session

        buffer = ""
        activeRunId = nil

        let task = session.dataTask(with: req)
        self.dataTask = task
        task.resume()
    }

    func terminate() {
        if let runId = activeRunId, !runId.isEmpty {
            cancelRun(runId: runId)
        }
        dataTask?.cancel()
        dataTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        isRunning = false
        isBusy = false
        onProcessExit?()
    }

    private func cancelRun(runId: String) {
        guard let url = URL(string: "https://agent.tinyfish.ai/v1/runs/\(runId)/cancel") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(config.apiKey, forHTTPHeaderField: "X-API-Key")
        URLSession.shared.dataTask(with: req).resume()
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            let errorMsg = "TinyFish request returned HTTP \(httpResponse.statusCode)"
            DispatchQueue.main.async { [weak self] in
                self?.onError?(errorMsg)
                self?.history.append(AgentMessage(role: .error, text: errorMsg))
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let chunk = String(data: data, encoding: .utf8) else { return }
        buffer.append(chunk)

        var lines = buffer.components(separatedBy: "\n")
        buffer = lines.removeLast() // keep incomplete last line in buffer

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("data:") else { continue }

            let jsonText = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let jsonData = jsonText.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                continue
            }

            handleSSEEvent(obj)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.isBusy = false
            if let error = error as NSError?, error.code != NSURLErrorCancelled {
                self.onError?("Request error: \(error.localizedDescription)")
            }
            self.onTurnComplete?()
        }
    }

    // MARK: - Event Handling

    private func handleSSEEvent(_ event: [String: Any]) {
        guard let type = event["type"] as? String else { return }

        switch type {
        case "STARTED":
            if let runId = event["run_id"] as? String {
                activeRunId = runId
            }

        case "STREAMING_URL":
            if let streamUrl = event["streaming_url"] as? String {
                onText?("🌐 Live View: \(streamUrl)\n\n")
            }

        case "PROGRESS":
            if let purpose = event["purpose"] as? String {
                onToolUse?("TinyFish", ["purpose": purpose])
                onText?("⚡︎ \(purpose)\n")
            }

        case "COMPLETE":
            let status = event["status"] as? String ?? "UNKNOWN"
            if status == "COMPLETED" {
                if let result = event["result"] {
                    let resultString: String
                    if let dict = result as? [String: Any],
                       let d = try? JSONSerialization.data(withJSONObject: dict, options: .prettyPrinted),
                       let s = String(data: d, encoding: .utf8) {
                        resultString = s
                    } else if let s = result as? String {
                        resultString = s
                    } else {
                        resultString = "\(result)"
                    }
                    onText?("\nResult:\n\(resultString)\n")
                    history.append(AgentMessage(role: .assistant, text: resultString))
                }
            } else if status == "CANCELLED" {
                onText?("\n[Run was cancelled]\n")
            } else {
                let err = event["error"] as? String ?? "Execution stopped"
                onError?("\nError: \(err)\n")
                history.append(AgentMessage(role: .error, text: err))
            }

            isBusy = false
            onTurnComplete?()

        default:
            break
        }
    }

    // MARK: - Helpers

    private func extractURL(from text: String) -> String? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let matches = detector.matches(in: text, options: [], range: NSRange(location: 0, length: text.utf16.count))
        for match in matches {
            if let url = match.url {
                return url.absoluteString
            }
        }
        return nil
    }

    // MARK: - Settings UI

    static func showSettingsPanel(onSave: (() -> Void)? = nil) {
        let config = TinyFishConfig.load()
        let alert = NSAlert()
        alert.messageText = "TinyFish Web Agent Configuration"
        alert.informativeText = "TinyFish enables autonomous web automation, browsing, and live search for your dock companion."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 110))

        let lbl = NSTextField(labelWithString: "API Key:")
        lbl.frame = NSRect(x: 0, y: 70, width: 90, height: 20)
        lbl.font = .systemFont(ofSize: 13)
        container.addSubview(lbl)

        let field = NSSecureTextField(frame: NSRect(x: 95, y: 68, width: 300, height: 24))
        field.stringValue = config.apiKey
        field.placeholderString = "sk-tinyfish-..."
        container.addSubview(field)

        let hint = NSTextField(wrappingLabelWithString: "Get your API key at agent.tinyfish.ai. You can also export TINYFISH_API_KEY in ~/.zshrc.")
        hint.frame = NSRect(x: 0, y: 10, width: 400, height: 45)
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        container.addSubview(hint)

        alert.accessoryView = container

        if alert.runModal() == .alertFirstButtonReturn {
            let newConfig = TinyFishConfig(apiKey: field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
            newConfig.save()
            onSave?()
        }
    }
}
