import SwiftUI
import AppKit
#if canImport(Sparkle)
import Sparkle
#else
public final class SPUStandardUpdaterController: NSObject {
    public init(startingUpdater: Bool, updaterDelegate: Any?, userDriverDelegate: Any?) { super.init() }
    @objc public func checkForUpdates(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Lil' Agents"
        alert.informativeText = "You are running the latest custom build."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
#endif

@main
struct LilAgentsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var controller: LilAgentsController?
    var statusItem: NSStatusItem?
    let updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        controller = LilAgentsController()
        controller?.start()
        setupMenuBar()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.characters.forEach { $0.session?.terminate() }
    }

    // MARK: - Menu Bar

    func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem?.button {
            button.image = NSImage(named: "MenuBarIcon") ?? NSImage(systemSymbolName: "figure.walk", accessibilityDescription: "lil agents")
        }

        let menu = NSMenu()

        let char1Item = NSMenuItem(title: "Bruce", action: #selector(toggleChar1), keyEquivalent: "1")
        char1Item.state = .on
        menu.addItem(char1Item)

        let char2Item = NSMenuItem(title: "Jazz", action: #selector(toggleChar2), keyEquivalent: "2")
        char2Item.state = .on
        menu.addItem(char2Item)

        menu.addItem(NSMenuItem.separator())

        let soundItem = NSMenuItem(title: "Sounds", action: #selector(toggleSounds(_:)), keyEquivalent: "")
        soundItem.state = .on
        menu.addItem(soundItem)

        // Provider submenu (applies to all characters)
        let providerItem = NSMenuItem(title: "Provider", action: nil, keyEquivalent: "")
        let providerMenu = NSMenu(title: "Provider")
        providerMenu.delegate = self
        let currentProvider = controller?.characters.first?.provider ?? .claude
        for (i, provider) in AgentProvider.allCases.enumerated() {
            let item = NSMenuItem(title: provider.displayName, action: #selector(switchProvider(_:)), keyEquivalent: "")
            item.tag = i
            item.state = provider == currentProvider ? .on : .off
            if !provider.isAvailable {
                item.isEnabled = false
            }
            providerMenu.addItem(item)
        }
        providerMenu.addItem(NSMenuItem.separator())
        let tinyFishItem = NSMenuItem(title: "TinyFish Settings\u{2026}", action: #selector(openTinyFishSettings), keyEquivalent: "")
        tinyFishItem.tag = -2
        providerMenu.addItem(tinyFishItem)
        let gatewayItem = NSMenuItem(title: "OpenClaw Settings\u{2026}", action: #selector(openGatewaySettings), keyEquivalent: "")
        gatewayItem.tag = -1
        providerMenu.addItem(gatewayItem)

        providerItem.submenu = providerMenu
        menu.addItem(providerItem)

        // Size submenu (applies to all characters)
        let sizeItem = NSMenuItem(title: "Size", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        let currentSize = controller?.characters.first?.size ?? .large
        for (i, size) in CharacterSize.allCases.enumerated() {
            let item = NSMenuItem(title: size.displayName, action: #selector(switchCharacterSize(_:)), keyEquivalent: "")
            item.tag = i
            item.state = size == currentSize ? .on : .off
            sizeMenu.addItem(item)
        }
        sizeItem.submenu = sizeMenu
        menu.addItem(sizeItem)

        // Theme submenu
        let themeItem = NSMenuItem(title: "Style", action: nil, keyEquivalent: "")
        let themeMenu = NSMenu()
        for (i, theme) in PopoverTheme.allThemes.enumerated() {
            let item = NSMenuItem(title: theme.name, action: #selector(switchTheme(_:)), keyEquivalent: "")
            item.tag = i
            item.state = theme.name == PopoverTheme.current.name ? .on : .off
            themeMenu.addItem(item)
        }
        themeItem.submenu = themeMenu
        menu.addItem(themeItem)

        // Display submenu
        let displayItem = NSMenuItem(title: "Display", action: nil, keyEquivalent: "")
        let displayMenu = NSMenu(title: "Display")
        displayMenu.delegate = self
        let autoItem = NSMenuItem(title: "Auto (Main Display)", action: #selector(switchDisplay(_:)), keyEquivalent: "")
        autoItem.tag = -1
        autoItem.state = .on
        displayMenu.addItem(autoItem)
        displayMenu.addItem(NSMenuItem.separator())
        for (i, screen) in NSScreen.screens.enumerated() {
            let name = screen.localizedName
            let item = NSMenuItem(title: name, action: #selector(switchDisplay(_:)), keyEquivalent: "")
            item.tag = i
            item.state = .off
            displayMenu.addItem(item)
        }
        displayItem.submenu = displayMenu
        menu.addItem(displayItem)

        // Screen Watch submenu
        let watchItem = NSMenuItem(title: "Screen Watch", action: nil, keyEquivalent: "")
        let watchMenu = NSMenu(title: "Screen Watch")
        watchMenu.delegate = self

        let watchToggle = NSMenuItem(title: "Watch All Screens", action: #selector(toggleScreenWatch(_:)), keyEquivalent: "")
        watchToggle.tag = 100
        watchToggle.state = (controller?.screenWatcher.isWatchEnabled ?? true) ? .on : .off
        watchMenu.addItem(watchToggle)

        let partnerToggle = NSMenuItem(title: "Proactive Working Partner", action: #selector(toggleProactivePartner(_:)), keyEquivalent: "")
        partnerToggle.tag = 101
        partnerToggle.state = (controller?.screenWatcher.isProactivePartnerEnabled ?? true) ? .on : .off
        watchMenu.addItem(partnerToggle)

        let anyActivityToggle = NSMenuItem(title: "Suggest on Any Activity", action: #selector(toggleSuggestAnyActivity(_:)), keyEquivalent: "")
        anyActivityToggle.tag = 104
        anyActivityToggle.state = (controller?.screenWatcher.isSuggestOnAnyActivityEnabled ?? true) ? .on : .off
        watchMenu.addItem(anyActivityToggle)

        watchMenu.addItem(NSMenuItem.separator())

        let permItem = NSMenuItem(title: "Screen Recording Permission…", action: #selector(requestScreenPermission), keyEquivalent: "")
        permItem.tag = 102
        watchMenu.addItem(permItem)

        let checkNowItem = NSMenuItem(title: "Check Screen & Assist Now", action: #selector(runProactiveCheckNow), keyEquivalent: "")
        checkNowItem.tag = 103
        watchMenu.addItem(checkNowItem)

        let relaunchItem = NSMenuItem(title: "Restart Lil' Agents", action: #selector(relaunchApp), keyEquivalent: "")
        relaunchItem.tag = 105
        watchMenu.addItem(relaunchItem)

        watchItem.submenu = watchMenu
        menu.addItem(watchItem)

        // Voice submenu
        let voiceItem = NSMenuItem(title: "Voice", action: nil, keyEquivalent: "")
        let voiceMenu = NSMenu(title: "Voice")
        voiceMenu.delegate = self

        let listenItem = NSMenuItem(title: "Listen Now (Mic)", action: #selector(toggleVoiceFromMenu), keyEquivalent: "")
        listenItem.tag = 200
        voiceMenu.addItem(listenItem)

        let sysAudioItem = NSMenuItem(title: "Listen to System Audio", action: #selector(toggleSystemAudio(_:)), keyEquivalent: "")
        sysAudioItem.tag = 203
        sysAudioItem.state = SystemAudioListener.shared.isListening ? .on : .off
        voiceMenu.addItem(sysAudioItem)

        let clearAudioItem = NSMenuItem(title: "Clear Audio Transcript", action: #selector(clearSystemAudioTranscript), keyEquivalent: "")
        clearAudioItem.tag = 204
        voiceMenu.addItem(clearAudioItem)

        let speakItem = NSMenuItem(title: "Speak Answers", action: #selector(toggleVoiceReplies(_:)), keyEquivalent: "")
        speakItem.tag = 201
        speakItem.state = VoiceManager.shared.isVoiceRepliesEnabled ? .on : .off
        voiceMenu.addItem(speakItem)

        voiceMenu.addItem(NSMenuItem.separator())

        let voicePermItem = NSMenuItem(title: "Grant Mic & Speech Access…", action: #selector(requestVoicePermissions), keyEquivalent: "")
        voicePermItem.tag = 202
        voiceMenu.addItem(voicePermItem)

        voiceItem.submenu = voiceMenu
        menu.addItem(voiceItem)

        menu.addItem(NSMenuItem.separator())

        let updateItem = NSMenuItem(title: "Check for Updates…", action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "")
        updateItem.target = updaterController
        menu.addItem(updateItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q")
        menu.addItem(quitItem)

        statusItem?.menu = menu
    }

    // MARK: - Menu Actions

    @objc func switchTheme(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard idx < PopoverTheme.allThemes.count else { return }
        PopoverTheme.current = PopoverTheme.allThemes[idx]

        if let themeMenu = sender.menu {
            for item in themeMenu.items {
                item.state = item.tag == idx ? .on : .off
            }
        }

        controller?.characters.forEach { char in
            let wasOpen = char.isIdleForPopover
            if wasOpen { char.popoverWindow?.orderOut(nil) }
            char.popoverWindow = nil
            char.terminalView = nil
            char.thinkingBubbleWindow = nil
            if wasOpen {
                char.createPopoverWindow()
                if let session = char.session, !session.history.isEmpty {
                    char.terminalView?.replayHistory(session.history)
                }
                char.updatePopoverPosition()
                char.popoverWindow?.orderFrontRegardless()
                char.popoverWindow?.makeKey()
                if let terminal = char.terminalView {
                    char.popoverWindow?.makeFirstResponder(terminal.inputField)
                }
            }
        }
    }

    @objc func switchProvider(_ sender: NSMenuItem) {
        let idx = sender.tag
        let allProviders = AgentProvider.allCases
        guard idx < allProviders.count else { return }
        let newProvider = allProviders[idx]

        controller?.characters.forEach { char in
            if char.provider == newProvider { return }
            char.provider = newProvider
            char.session?.terminate()
            char.session = nil
            char.popoverWindow?.orderOut(nil)
            char.popoverWindow = nil
            char.terminalView = nil
            char.thinkingBubbleWindow?.orderOut(nil)
            char.thinkingBubbleWindow = nil
        }

        if let providerMenu = sender.menu {
            for item in providerMenu.items {
                item.state = item.tag == idx ? .on : .off
            }
        }
    }

    @objc func switchCharacterSize(_ sender: NSMenuItem) {
        let idx = sender.tag
        let allSizes = CharacterSize.allCases
        guard idx < allSizes.count else { return }
        let newSize = allSizes[idx]

        controller?.characters.forEach { $0.size = newSize }

        if let sizeMenu = sender.menu {
            for item in sizeMenu.items {
                item.state = item.tag == idx ? .on : .off
            }
        }
    }

    @objc func switchDisplay(_ sender: NSMenuItem) {
        let idx = sender.tag
        controller?.pinnedScreenIndex = idx

        if let displayMenu = sender.menu {
            for item in displayMenu.items {
                item.state = item.tag == idx ? .on : .off
            }
        }
    }

    @objc func toggleChar1(_ sender: NSMenuItem) {
        guard let chars = controller?.characters, chars.count > 0 else { return }
        let char = chars[0]
        if char.isManuallyVisible {
            char.setManuallyVisible(false)
            sender.state = .off
        } else {
            char.setManuallyVisible(true)
            sender.state = .on
        }
    }

    @objc func toggleChar2(_ sender: NSMenuItem) {
        guard let chars = controller?.characters, chars.count > 1 else { return }
        let char = chars[1]
        if char.isManuallyVisible {
            char.setManuallyVisible(false)
            sender.state = .off
        } else {
            char.setManuallyVisible(true)
            sender.state = .on
        }
    }

    @objc func toggleSounds(_ sender: NSMenuItem) {
        WalkerCharacter.soundsEnabled.toggle()
        sender.state = WalkerCharacter.soundsEnabled ? .on : .off
    }

    @objc func toggleScreenWatch(_ sender: NSMenuItem) {
        guard let watcher = controller?.screenWatcher else { return }
        watcher.isWatchEnabled.toggle()
        sender.state = watcher.isWatchEnabled ? .on : .off
    }

    @objc func toggleProactivePartner(_ sender: NSMenuItem) {
        guard let watcher = controller?.screenWatcher else { return }
        watcher.isProactivePartnerEnabled.toggle()
        sender.state = watcher.isProactivePartnerEnabled ? .on : .off
    }

    @objc func toggleSuggestAnyActivity(_ sender: NSMenuItem) {
        guard let watcher = controller?.screenWatcher else { return }
        watcher.isSuggestOnAnyActivityEnabled.toggle()
        sender.state = watcher.isSuggestOnAnyActivityEnabled ? .on : .off
    }

    @objc func requestScreenPermission() {
        _ = controller?.screenWatcher.requestScreenRecordingPermission()
    }

    @objc func runProactiveCheckNow() {
        controller?.screenWatcher.triggerManualProactiveCheck()
    }

    @objc func toggleVoiceFromMenu() {
        guard let target = controller?.characters.first(where: { $0.isIdleForPopover })
            ?? controller?.characters.first else { return }
        if !target.isIdleForPopover {
            target.openPopover()
        }
        target.terminalView?.onVoiceToggleRequested?()
    }

    @objc func toggleSystemAudio(_ sender: NSMenuItem) {
        SystemAudioListener.shared.toggle()
        sender.state = SystemAudioListener.shared.isListening ? .on : .off
    }

    @objc func clearSystemAudioTranscript() {
        SystemAudioListener.shared.clearTranscript()
    }

    @objc func toggleVoiceReplies(_ sender: NSMenuItem) {
        VoiceManager.shared.isVoiceRepliesEnabled.toggle()
        sender.state = VoiceManager.shared.isVoiceRepliesEnabled ? .on : .off
    }

    @objc func requestVoicePermissions() {
        VoiceManager.shared.requestPermissions { granted in
            NSLog("[LilAgents] Voice permissions granted: %@", granted ? "YES" : "NO")
        }
    }

    @objc func relaunchApp() {
        let bundlePath = Bundle.main.bundlePath
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-n", bundlePath]
        try? proc.run()
        NSApp.terminate(nil)
    }

    @objc func openTinyFishSettings() {
        TinyFishSession.showSettingsPanel { [weak self] in
            guard AgentProvider.current == .tinyfish else { return }
            self?.controller?.characters.forEach { char in
                char.session?.terminate()
                char.session = nil
            }
        }
    }

    @objc func openGatewaySettings() {
        OpenClawSession.showSettingsPanel { [weak self] in
            // If OpenClaw is the active provider, reconnect with new settings
            guard AgentProvider.current == .openclaw else { return }
            self?.controller?.characters.forEach { char in
                char.session?.terminate()
                char.session = nil
            }
        }
    }

    @objc func quitApp() {
        NSApp.terminate(nil)
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu.title == "Provider" {
            let allProviders = AgentProvider.allCases
            let currentProvider = controller?.characters.first?.provider ?? .claude
            for item in menu.items where item.tag >= 0 && item.tag < allProviders.count {
                let provider = allProviders[item.tag]
                item.state = provider == currentProvider ? .on : .off
                item.isEnabled = provider.isAvailable
            }
        } else if menu.title == "Screen Watch" {
            let watcher = controller?.screenWatcher
            let watchEnabled = watcher?.isWatchEnabled ?? true
            let partnerEnabled = watcher?.isProactivePartnerEnabled ?? true
            let anyActivityEnabled = watcher?.isSuggestOnAnyActivityEnabled ?? true
            let granted = watcher?.hasScreenRecordingPermission ?? false

            if let watchItem = menu.item(withTag: 100) {
                watchItem.state = watchEnabled ? .on : .off
            }
            if let partnerItem = menu.item(withTag: 101) {
                partnerItem.state = partnerEnabled ? .on : .off
                partnerItem.isEnabled = watchEnabled
            }
            if let anyItem = menu.item(withTag: 104) {
                anyItem.state = anyActivityEnabled ? .on : .off
                anyItem.isEnabled = watchEnabled && partnerEnabled
            }
            if let permItem = menu.item(withTag: 102) {
                permItem.title = granted
                    ? "Screen Access: Granted"
                    : "Grant Screen Recording Access…"
            }
            if let checkItem = menu.item(withTag: 103) {
                checkItem.isEnabled = watchEnabled
            }
        } else if menu.title == "Voice" {
            if let listenItem = menu.item(withTag: 200) {
                listenItem.title = VoiceManager.shared.isListening ? "Stop Listening" : "Listen Now (Mic)"
            }
            if let sysAudioItem = menu.item(withTag: 203) {
                sysAudioItem.state = SystemAudioListener.shared.isListening ? .on : .off
            }
            if let speakItem = menu.item(withTag: 201) {
                speakItem.state = VoiceManager.shared.isVoiceRepliesEnabled ? .on : .off
            }
        } else if menu.title == "Display" {
            menu.removeAllItems()
            let autoItem = NSMenuItem(title: "Auto (Main Display)", action: #selector(switchDisplay(_:)), keyEquivalent: "")
            autoItem.tag = -1
            let pinned = controller?.pinnedScreenIndex ?? -1
            autoItem.state = pinned == -1 ? .on : .off
            menu.addItem(autoItem)
            menu.addItem(NSMenuItem.separator())
            for (i, screen) in NSScreen.screens.enumerated() {
                let name = screen.localizedName.isEmpty ? "Display \(i + 1)" : screen.localizedName
                let item = NSMenuItem(title: name, action: #selector(switchDisplay(_:)), keyEquivalent: "")
                item.tag = i
                item.state = pinned == i ? .on : .off
                menu.addItem(item)
            }
        }
    }
}
