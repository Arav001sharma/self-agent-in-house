import AppKit
import CoreGraphics
import Foundation
import Vision

// MARK: - Snapshot Models

struct WindowSummary {
    let ownerName: String
    let title: String
    let bounds: CGRect
    let displayIndex: Int

    var label: String {
        title.isEmpty ? ownerName : "\(ownerName) — \(title)"
    }
}

struct DisplayCapture {
    let displayIndex: Int
    let displayID: CGDirectDisplayID
    let name: String
    let frame: CGRect
    let cgBounds: CGRect
    let isMain: Bool
    let isCursorHere: Bool
    let visibleWindows: [String]
    let ocrText: String
    let textNearCursor: String
    let screenshotPath: String?
}

struct LiveScreenSnapshot {
    let timestamp: Date
    let hasScreenRecordingPermission: Bool
    let frontmostAppName: String
    let frontmostBundleId: String?
    let cursorAppKitLocation: NSPoint
    let cursorQuartzLocation: CGPoint
    let cursorScreenIndex: Int
    let cursorScreenName: String
    let cursorRelativeRegion: String
    let cursorNormalizedPoint: CGPoint
    let windowUnderCursor: WindowSummary?
    let displays: [DisplayCapture]
    let recentActivity: [String]
    let detectedErrorLines: [String]

    /// Compact summary for `/screen` slash command in TerminalView.
    func terminalSummary() -> String {
        var lines: [String] = []
        let permText = hasScreenRecordingPermission ? "granted" : "NOT granted (window titles/OCR limited)"
        lines.append("Screen Recording: \(permText)")
        lines.append("Connected Displays: \(displays.count)")
        lines.append("Active App: \(frontmostAppName)")
        lines.append("Cursor: Display \(cursorScreenIndex) (\(cursorScreenName)) @ (\(Int(cursorAppKitLocation.x)), \(Int(cursorAppKitLocation.y))) [\(cursorRelativeRegion)]")
        if let win = windowUnderCursor {
            lines.append("Window Under Cursor: \(win.label)")
        }
        if !detectedErrorLines.isEmpty {
            lines.append("Detected Error Signals: \(detectedErrorLines.prefix(3).joined(separator: " | "))")
        }
        for d in displays {
            let marker = d.isCursorHere ? " [CURSOR]" : ""
            lines.append("")
            lines.append("Display \(d.displayIndex) — \(d.name) (\(Int(d.frame.width))x\(Int(d.frame.height)))\(marker):")
            if !d.visibleWindows.isEmpty {
                lines.append("  Windows: \(d.visibleWindows.prefix(4).joined(separator: " | "))")
            }
            if !d.textNearCursor.isEmpty {
                lines.append("  Near Cursor: \(d.textNearCursor.replacingOccurrences(of: "\n", with: " ⏎ ").prefix(240))")
            } else if !d.ocrText.isEmpty {
                lines.append("  Visible Text: \(d.ocrText.replacingOccurrences(of: "\n", with: " ⏎ ").prefix(240))")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Structured context block injected into agent prompts.
    func promptContextString() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"

        var out: [String] = []
        out.append("Captured: \(formatter.string(from: timestamp))")
        if !hasScreenRecordingPermission {
            out.append("Note: macOS Screen Recording permission is NOT granted yet, so pixel OCR and window titles are restricted; ask the user to grant Screen Recording permission in Lil' Agents -> Screen Watch menu if deeper visual inspection is needed.")
        }
        out.append("Frontmost App: \(frontmostAppName)")
        out.append("Mouse Cursor: Display \(cursorScreenIndex) (\(cursorScreenName)), region \(cursorRelativeRegion), screen coords (\(Int(cursorAppKitLocation.x)), \(Int(cursorAppKitLocation.y)))")
        if let win = windowUnderCursor {
            out.append("Window Under Cursor: \(win.label)")
        }
        if !recentActivity.isEmpty {
            out.append("Recent User Activity:")
            for item in recentActivity.suffix(5) {
                out.append("  - \(item)")
            }
        }
        if !detectedErrorLines.isEmpty {
            out.append("Detected Potential Errors/Blockers on Screen:")
            for err in detectedErrorLines.prefix(6) {
                out.append("  ! \(err)")
            }
        }

        out.append("Connected Displays (\(displays.count)):")
        for d in displays {
            let role = d.isCursorHere ? "CURSOR HERE" : (d.isMain ? "MAIN" : "SECONDARY")
            out.append("")
            out.append("=== Display \(d.displayIndex): \(d.name) [\(role)] (\(Int(d.frame.width))x\(Int(d.frame.height))) ===")
            if !d.visibleWindows.isEmpty {
                out.append("Visible Windows: \(d.visibleWindows.joined(separator: " | "))")
            }
            if let path = d.screenshotPath {
                out.append("Latest Screenshot File: \(path)")
            }
            if d.isCursorHere && !d.textNearCursor.isEmpty {
                out.append("Text Near Mouse Cursor:")
                out.append(d.textNearCursor)
            }
            if !d.ocrText.isEmpty {
                out.append("Visible Screen Text (OCR):")
                out.append(d.ocrText)
            }
        }

        return out.joined(separator: "\n")
    }
}

// MARK: - Screen Watcher

/// Continuously watches all connected displays, tracks mouse cursor screen/window context,
/// runs incremental Vision OCR, and detects when the user appears stuck while coding.
class ScreenWatcher {
    private static let watchEnabledKey = "screenWatchEnabled"
    private static let proactiveEnabledKey = "proactivePartnerEnabled"
    private static let suggestAnyActivityKey = "suggestOnAnyActivityEnabled"

    private let workQueue = DispatchQueue(label: "com.lilagents.screenwatcher", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var isCapturing = false

    private struct CachedDisplayOCR {
        let pixelHash: UInt64
        let ocrText: String
        let observations: [(text: String, box: CGRect)]
        let screenshotPath: String?
    }

    private var cachedDisplays: [CGDirectDisplayID: CachedDisplayOCR] = [:]
    private var recentActivity: [String] = []
    private var lastActivityEntry = ""

    // Proactive / stuck detection state
    private var currentErrorSignature = ""
    private var consecutiveErrorTicks = 0
    private var staticCodingTicks = 0
    private var lastActiveScreenHash: UInt64 = 0
    private var lastWindowContextKey = ""
    private var windowContextStableTicks = 0
    private var lastProactiveTriggerTime: Date = .distantPast
    private var analyzedSignatures: [String: Date] = [:]

    private(set) var latestSnapshot: LiveScreenSnapshot?
    var onProactiveHelpNeeded: ((LiveScreenSnapshot, String) -> Void)?
    var onPermissionStatusChanged: ((Bool) -> Void)?

    var isWatchEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.watchEnabledKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: Self.watchEnabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.watchEnabledKey)
            if newValue {
                start()
            } else {
                stop()
            }
        }
    }

    var isProactivePartnerEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.proactiveEnabledKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: Self.proactiveEnabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.proactiveEnabledKey)
        }
    }

    var isSuggestOnAnyActivityEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.suggestAnyActivityKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: Self.suggestAnyActivityKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.suggestAnyActivityKey)
        }
    }

    var hasScreenRecordingPermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    private lazy var cacheDir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("LilAgents/screens", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    // MARK: - Lifecycle

    func start() {
        guard isWatchEnabled else { return }
        if timer != nil { return }

        let t = DispatchSource.makeTimerSource(queue: workQueue)
        t.schedule(deadline: .now() + 0.5, repeating: 4.0)
        t.setEventHandler { [weak self] in
            self?.performTick(forceOCR: false, triggerProactive: true, completion: nil)
        }
        timer = t
        t.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    @discardableResult
    func requestScreenRecordingPermission() -> Bool {
        let granted = CGRequestScreenCaptureAccess()
        onPermissionStatusChanged?(granted)
        if !granted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            DispatchQueue.main.async {
                NSWorkspace.shared.open(url)
            }
        }
        return granted
    }

    /// Returns a fresh snapshot (capturing immediately if the cached snapshot is older than 1.5s).
    func captureFreshSnapshot(completion: @escaping (LiveScreenSnapshot) -> Void) {
        if let existing = latestSnapshot,
           Date().timeIntervalSince(existing.timestamp) < 1.5 {
            DispatchQueue.main.async {
                completion(existing)
            }
            return
        }

        workQueue.async { [weak self] in
            self?.performTick(forceOCR: true, triggerProactive: false) { snapshot in
                DispatchQueue.main.async {
                    completion(snapshot)
                }
            }
        }
    }

    /// Manually runs a proactive check immediately (e.g. from menubar testing).
    func triggerManualProactiveCheck() {
        workQueue.async { [weak self] in
            self?.performTick(forceOCR: true, triggerProactive: false) { snapshot in
                DispatchQueue.main.async {
                    self?.onProactiveHelpNeeded?(snapshot, "Manual screen partner check")
                }
            }
        }
    }

    // MARK: - Capture & Analysis

    private struct ScreenMeta {
        let index: Int
        let displayID: CGDirectDisplayID
        let name: String
        let frame: CGRect
        let cgBounds: CGRect
        let isMain: Bool
        let isCursorHere: Bool
    }

    private func performTick(
        forceOCR: Bool,
        triggerProactive: Bool,
        completion: ((LiveScreenSnapshot) -> Void)?
    ) {
        if isCapturing && !forceOCR { return }
        isCapturing = true
        defer { isCapturing = false }

        // Read AppKit screen/cursor/workspace metadata safely on main thread
        var screensMeta: [ScreenMeta] = []
        var mouseLocation = NSPoint.zero
        var primaryHeight: CGFloat = 0
        var frontAppName = "Unknown"
        var frontBundleId: String?

        let readAppKitState = {
            mouseLocation = NSEvent.mouseLocation
            let screens = NSScreen.screens
            primaryHeight = screens.first?.frame.height ?? 0
            if let front = NSWorkspace.shared.frontmostApplication {
                frontAppName = front.localizedName ?? "Unknown"
                frontBundleId = front.bundleIdentifier
            }
            for (idx, screen) in screens.enumerated() {
                let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
                    ?? CGMainDisplayID()
                let cgBounds = CGDisplayBounds(displayID)
                let cursorHere = NSMouseInRect(mouseLocation, screen.frame, false)
                let name = screen.localizedName.isEmpty ? "Display \(idx + 1)" : screen.localizedName
                screensMeta.append(ScreenMeta(
                    index: idx + 1,
                    displayID: displayID,
                    name: name,
                    frame: screen.frame,
                    cgBounds: cgBounds,
                    isMain: screen == NSScreen.main,
                    isCursorHere: cursorHere
                ))
            }
        }
        if Thread.isMainThread {
            readAppKitState()
        } else {
            DispatchQueue.main.sync(execute: readAppKitState)
        }

        let cgCursor = CGPoint(x: mouseLocation.x, y: primaryHeight - mouseLocation.y)
        let hasPermission = CGPreflightScreenCaptureAccess()

        let cursorMeta = screensMeta.first(where: { $0.isCursorHere }) ?? screensMeta.first
        let cursorNorm = normalizedCursorPoint(mouseLocation: mouseLocation, in: cursorMeta?.frame ?? .zero)
        let cursorRegion = Self.describeRegion(normalized: cursorNorm)

        // Collect visible windows across all displays (Quartz top-left coordinates)
        let windows = Self.collectVisibleWindows(displays: screensMeta)
        let windowUnderCursor = windows.first(where: { $0.bounds.contains(cgCursor) })

        // Capture each connected display + run incremental Vision OCR
        var captures: [DisplayCapture] = []
        var activeDisplayHash: UInt64 = 0

        for meta in screensMeta {
            let displayWindows = windows
                .filter { $0.displayIndex == meta.index }
                .map { $0.label }

            var ocrText = ""
            var textNearCursor = ""
            var screenshotPath: String? = cachedDisplays[meta.displayID]?.screenshotPath

            if hasPermission, let cgImage = CGDisplayCreateImage(meta.displayID) {
                let pixelHash = Self.thumbnailHash(of: cgImage)
                if meta.isCursorHere {
                    activeDisplayHash = pixelHash
                }

                let cached = cachedDisplays[meta.displayID]
                let observations: [(text: String, box: CGRect)]
                if !forceOCR, let cached = cached, cached.pixelHash == pixelHash {
                    ocrText = cached.ocrText
                    observations = cached.observations
                    screenshotPath = cached.screenshotPath
                } else {
                    let savedPath = saveDownscaledScreenshot(cgImage, displayIndex: meta.index)
                    let recognized = Self.recognizeText(in: cgImage)
                    let charLimit = meta.isCursorHere ? 1200 : 500
                    ocrText = Self.formatObservations(recognized, charLimit: charLimit)
                    observations = recognized
                    screenshotPath = savedPath
                    cachedDisplays[meta.displayID] = CachedDisplayOCR(
                        pixelHash: pixelHash,
                        ocrText: ocrText,
                        observations: recognized,
                        screenshotPath: savedPath
                    )
                }

                if meta.isCursorHere {
                    textNearCursor = Self.extractTextNearCursor(
                        observations: observations,
                        normalizedCursor: cursorNorm
                    )
                }
            }

            captures.append(DisplayCapture(
                displayIndex: meta.index,
                displayID: meta.displayID,
                name: meta.name,
                frame: meta.frame,
                cgBounds: meta.cgBounds,
                isMain: meta.isMain,
                isCursorHere: meta.isCursorHere,
                visibleWindows: displayWindows,
                ocrText: ocrText,
                textNearCursor: textNearCursor,
                screenshotPath: screenshotPath
            ))
        }

        recordActivity(
            appName: frontAppName,
            windowTitle: windowUnderCursor?.title ?? captures.first(where: { $0.isCursorHere })?.visibleWindows.first ?? "",
            displayIndex: cursorMeta?.index ?? 1
        )

        let errorLines = Self.detectErrorLines(in: captures)

        let snapshot = LiveScreenSnapshot(
            timestamp: Date(),
            hasScreenRecordingPermission: hasPermission,
            frontmostAppName: frontAppName,
            frontmostBundleId: frontBundleId,
            cursorAppKitLocation: mouseLocation,
            cursorQuartzLocation: cgCursor,
            cursorScreenIndex: cursorMeta?.index ?? 1,
            cursorScreenName: cursorMeta?.name ?? "Main Display",
            cursorRelativeRegion: cursorRegion,
            cursorNormalizedPoint: cursorNorm,
            windowUnderCursor: windowUnderCursor,
            displays: captures,
            recentActivity: recentActivity,
            detectedErrorLines: errorLines
        )

        latestSnapshot = snapshot
        completion?(snapshot)

        if triggerProactive {
            evaluateProactiveOpportunity(
                snapshot: snapshot,
                activeDisplayHash: activeDisplayHash
            )
        }
    }

    // MARK: - Proactive Activity & Stuck Detection

    private func evaluateProactiveOpportunity(snapshot: LiveScreenSnapshot, activeDisplayHash: UInt64) {
        guard isWatchEnabled, isProactivePartnerEnabled else { return }
        guard snapshot.hasScreenRecordingPermission else { return }
        if snapshot.frontmostBundleId == Bundle.main.bundleIdentifier { return }

        let now = Date()
        let sinceLast = now.timeIntervalSince(lastProactiveTriggerTime)

        // 1. Highest priority: persistent coding/CLI/app errors anywhere on screen
        let errorSig = snapshot.detectedErrorLines.prefix(3).joined(separator: "|")
        if !errorSig.isEmpty {
            if errorSig == currentErrorSignature {
                consecutiveErrorTicks += 1
            } else {
                currentErrorSignature = errorSig
                consecutiveErrorTicks = 1
            }

            if sinceLast >= 45 && consecutiveErrorTicks >= 3 && !wasRecentlyAnalyzed(errorSig, now: now) {
                analyzedSignatures[errorSig] = now
                lastProactiveTriggerTime = now
                consecutiveErrorTicks = 0
                let reason = "Persistent error detected on screen"
                DispatchQueue.main.async { [weak self] in
                    self?.onProactiveHelpNeeded?(snapshot, reason)
                }
                return
            }
        } else {
            currentErrorSignature = ""
            consecutiveErrorTicks = 0
        }

        guard sinceLast >= 75 else { return }

        // 2. General laptop activity suggestions across any app/screen
        if isSuggestOnAnyActivityEnabled {
            let activeCapture = snapshot.displays.first(where: { $0.isCursorHere }) ?? snapshot.displays.first
            let hasMeaningfulText = (activeCapture?.ocrText.count ?? 0) >= 40
            let windowTitle = snapshot.windowUnderCursor?.title ?? activeCapture?.visibleWindows.first ?? ""
            let windowKey = "\(snapshot.frontmostAppName)|\(windowTitle)"

            if windowKey == lastWindowContextKey {
                windowContextStableTicks += 1
            } else {
                lastWindowContextKey = windowKey
                windowContextStableTicks = 1
            }

            let activitySig = "activity:\(windowKey)"
            if hasMeaningfulText && windowContextStableTicks >= 3 && !wasRecentlyAnalyzed(activitySig, now: now) {
                analyzedSignatures[activitySig] = now
                lastProactiveTriggerTime = now
                windowContextStableTicks = 0
                let reason = "Active laptop workflow in \(snapshot.frontmostAppName)"
                DispatchQueue.main.async { [weak self] in
                    self?.onProactiveHelpNeeded?(snapshot, reason)
                }
                return
            }
        }

        // 3. Fallback: prolonged pause/stuck state inside coding/terminal apps
        if Self.isCodingApp(snapshot.frontmostAppName) && activeDisplayHash != 0 {
            if activeDisplayHash == lastActiveScreenHash {
                staticCodingTicks += 1
            } else {
                lastActiveScreenHash = activeDisplayHash
                staticCodingTicks = 0
            }

            let idleSig = "idle:\(activeDisplayHash)"
            if staticCodingTicks >= 7 && !wasRecentlyAnalyzed(idleSig, now: now) {
                analyzedSignatures[idleSig] = now
                lastProactiveTriggerTime = now
                staticCodingTicks = 0
                let reason = "User paused on coding screen"
                DispatchQueue.main.async { [weak self] in
                    self?.onProactiveHelpNeeded?(snapshot, reason)
                }
            }
        } else {
            staticCodingTicks = 0
        }
    }

    private func wasRecentlyAnalyzed(_ signature: String, now: Date) -> Bool {
        guard let last = analyzedSignatures[signature] else { return false }
        return now.timeIntervalSince(last) < 300
    }

    private static func isCodingApp(_ appName: String) -> Bool {
        let lower = appName.lowercased()
        let codingKeywords = [
            "xcode", "code", "cursor", "antigravity", "terminal", "iterm",
            "warp", "ghostty", "alacritty", "pycharm", "webstorm", "intellij",
            "android studio", "zed", "sublime", "neovide", "vim", "emacs"
        ]
        return codingKeywords.contains(where: { lower.contains($0) })
    }

    private static func detectErrorLines(in captures: [DisplayCapture]) -> [String] {
        let errorPatterns = [
            "error:", "fatal:", "traceback", "syntaxerror", "typeerror",
            "referenceerror", "uncaught", "exception", "build failed",
            "command failed", "exited with code", "exit code", "cannot find",
            "module not found", "unexpected argument", "permission denied",
            "operation not permitted", "panic:", "npm err!", "segmentation fault",
            "compilation error", "failed to compile", "assertion failed"
        ]

        var matched: [String] = []
        var seen = Set<String>()

        let ordered = captures.sorted { ($0.isCursorHere ? 0 : 1) < ($1.isCursorHere ? 0 : 1) }
        for display in ordered {
            for rawLine in display.ocrText.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.count >= 8 && line.count <= 220 else { continue }
                let lower = line.lowercased()
                if errorPatterns.contains(where: { lower.contains($0) }) {
                    if seen.insert(lower).inserted {
                        matched.append(line)
                        if matched.count >= 8 { return matched }
                    }
                }
            }
        }
        return matched
    }

    // MARK: - Activity History

    private func recordActivity(appName: String, windowTitle: String, displayIndex: Int) {
        let compactTitle = windowTitle.isEmpty ? appName : windowTitle
        let entryKey = "\(appName)|\(compactTitle)|\(displayIndex)"
        guard entryKey != lastActivityEntry else { return }
        lastActivityEntry = entryKey

        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let stamped = "[\(formatter.string(from: Date()))] Display \(displayIndex): \(compactTitle.prefix(80))"
        recentActivity.append(stamped)
        if recentActivity.count > 8 {
            recentActivity.removeFirst(recentActivity.count - 8)
        }
    }

    // MARK: - Window, Cursor & OCR Helpers

    private static func collectVisibleWindows(displays: [ScreenMeta]) -> [WindowSummary] {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        let ignoredOwners: Set<String> = [
            "Dock", "Window Server", "Spotlight", "Control Center",
            "Notification Center", "Lil' Agents", "LilAgents"
        ]

        var results: [WindowSummary] = []
        for info in rawList {
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            guard layer == 0 else { continue }
            guard let owner = info[kCGWindowOwnerName as String] as? String,
                  !ignoredOwners.contains(owner) else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 80 && bounds.height >= 50 else { continue }

            let title = (info[kCGWindowName as String] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // Match the display containing the largest overlap (or window center)
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let matchedDisplay = displays.first(where: { $0.cgBounds.contains(center) })
                ?? displays.max(by: {
                    let a = $0.cgBounds.intersection(bounds)
                    let b = $1.cgBounds.intersection(bounds)
                    return (a.width * a.height) < (b.width * b.height)
                })

            results.append(WindowSummary(
                ownerName: owner,
                title: title,
                bounds: bounds,
                displayIndex: matchedDisplay?.index ?? 1
            ))
        }
        return results
    }

    private func normalizedCursorPoint(mouseLocation: NSPoint, in frame: CGRect) -> CGPoint {
        guard frame.width > 0 && frame.height > 0 else {
            return CGPoint(x: 0.5, y: 0.5)
        }
        let nx = max(0, min(1, (mouseLocation.x - frame.minX) / frame.width))
        let ny = max(0, min(1, (mouseLocation.y - frame.minY) / frame.height))
        return CGPoint(x: nx, y: ny)
    }

    private static func describeRegion(normalized p: CGPoint) -> String {
        let horiz = p.x < 0.33 ? "left" : (p.x > 0.67 ? "right" : "center")
        // AppKit normalized Y: 1.0 = top, 0.0 = bottom
        let vert = p.y > 0.67 ? "top" : (p.y < 0.33 ? "bottom" : "middle")
        if vert == "middle" && horiz == "center" { return "center" }
        return "\(vert)-\(horiz)"
    }

    private static func recognizeText(in image: CGImage) -> [(text: String, box: CGRect)] {
        var collected: [(text: String, box: CGRect)] = []
        let request = VNRecognizeTextRequest { req, _ in
            guard let observations = req.results as? [VNRecognizedTextObservation] else { return }
            let sorted = observations.sorted {
                if abs($0.boundingBox.midY - $1.boundingBox.midY) > 0.015 {
                    return $0.boundingBox.midY > $1.boundingBox.midY
                }
                return $0.boundingBox.minX < $1.boundingBox.minX
            }
            for obs in sorted {
                if let candidate = obs.topCandidates(1).first {
                    let s = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty {
                        collected.append((s, obs.boundingBox))
                    }
                }
            }
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([request])
        return collected
    }

    private static func formatObservations(_ items: [(text: String, box: CGRect)], charLimit: Int) -> String {
        var result = ""
        for item in items {
            let addition = result.isEmpty ? item.text : "\n" + item.text
            if result.count + addition.count > charLimit {
                break
            }
            result += addition
        }
        return result
    }

    private static func extractTextNearCursor(
        observations: [(text: String, box: CGRect)],
        normalizedCursor: CGPoint
    ) -> String {
        let nearby = observations.filter { obs in
            let dx = abs(obs.box.midX - normalizedCursor.x)
            let dy = abs(obs.box.midY - normalizedCursor.y)
            let insideBox = obs.box.insetBy(dx: -0.05, dy: -0.05).contains(normalizedCursor)
            return insideBox || (dy <= 0.14 && dx <= 0.35)
        }
        return formatObservations(nearby, charLimit: 400)
    }

    private static func thumbnailHash(of image: CGImage) -> UInt64 {
        let w = 24
        let h = 14
        var pixels = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 0
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        var hash: UInt64 = 14695981039346656037
        for byte in pixels {
            // Quantize slightly so subtle cursor blink / subpixel antialiasing doesn't trigger OCR
            hash ^= UInt64(byte >> 3)
            hash &*= 1099511628211
        }
        return hash
    }

    private func saveDownscaledScreenshot(_ image: CGImage, displayIndex: Int) -> String? {
        let maxWidth: CGFloat = 1440
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        guard width > 0 && height > 0 else { return nil }

        let scale = min(1.0, maxWidth / width)
        let targetW = Int(width * scale)
        let targetH = Int(height * scale)

        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))

        guard let scaled = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: scaled)
        guard let pngData = rep.representation(using: .png, properties: [:]) else { return nil }

        let fileURL = cacheDir.appendingPathComponent("display-\(displayIndex).png")
        do {
            try pngData.write(to: fileURL, options: .atomic)
            return fileURL.path
        } catch {
            return nil
        }
    }
}
