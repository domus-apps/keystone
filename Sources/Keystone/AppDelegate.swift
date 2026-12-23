import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private let engine = RemapEngine()
    private let switchKeyMonitor = SwitchKeyMonitor()
    private let physicalKeyMonitor = PhysicalKeyMonitor()
    private let holdForCapsMonitor = HoldForCapsMonitor()
    /* True while Caps Lock is on the press path with hold-for-Caps-Lock
       on: the hold monitor then has no tap of its own and is fed from
       PhysicalKeyMonitor. */
    private var holdFedByPhysicalKeys = false
    private let updater = UpdaterController()
    private var settingsWindowController: SettingsWindowController?
    private var onboardingController: OnboardingWindowController?
    private var toggleItem: NSMenuItem?
    private var signalSources: [DispatchSourceSignal] = []

    private static let onboardingCompletedKey = "onboarding.completed"

    func applicationDidFinishLaunching(_ notification: Notification) {
        /* A translocated launch relaunches itself from the real bundle —
           nothing else must start in this doomed instance. */
        if TranslocationHealer.healIfNeeded() { return }

        setUpMainMenu()
        updateStatusItemVisibility()

        /* Completion is only recorded when onboarding is finished properly,
           so an interrupted (or force-quit) run shows it again. */
        if !UserDefaults.standard.bool(forKey: Self.onboardingCompletedKey)
            || CommandLine.arguments.contains("--onboarding")
        {
            showOnboarding()
        }

        AppPreferences.migrateIfNeeded()
        switchKeyMonitor.onTap = { [weak self] key in
            self?.perform(AppPreferences.bindings[key]?.action)
        }
        physicalKeyMonitor.onPress = { [weak self] key in
            guard let self else { return }
            /* Remember the source before switching away from it. */
            if key == .capsLock, holdFedByPhysicalKeys {
                holdForCapsMonitor.pressed()
            }
            perform(AppPreferences.bindings[key]?.action)
        }
        physicalKeyMonitor.onRelease = { [weak self] key in
            guard let self, key == .capsLock, holdFedByPhysicalKeys else { return }
            holdForCapsMonitor.released()
        }
        syncMapping()
        engine.startWatching { [weak self] in
            /* A keyboard appeared or the machine woke: the mapping may have
               been dropped with the device — assert it again. */
            if AppPreferences.isRemapEnabled {
                self?.engine.apply(AppPreferences.mappings)
            }
        }
        NotificationCenter.default.addObserver(
            forName: AppPreferences.changed, object: nil, queue: .main
        ) { [weak self] _ in
            self?.updateStatusItemVisibility()
            self?.syncMapping()
        }
        /* Coming back from System Settings after granting Input Monitoring:
           re-sync so the tap-alone monitor starts without a relaunch.
           syncMapping is idempotent, so spurious activations cost nothing. */
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.syncMapping()
        }

        /* With the menu bar icon hidden, opening the app would otherwise
           show nothing at all. A launch at login or Sparkle's relaunch after
           an update stays quiet, and so does one that brought an unfinished
           onboarding back (one window at a time). A turn later, because
           activating from inside didFinishLaunching doesn't take (macOS
           27.2): the window would open behind the current app. */
        if CommandLine.arguments.contains("--settings")
            || (AppPreferences.isMenuBarIconHidden && !Self.launchedAtLogin
                && !UpdaterController.launchedByUpdate()
                && UserDefaults.standard.bool(forKey: Self.onboardingCompletedKey))
        {
            DispatchQueue.main.async { [weak self] in self?.openSettings() }
        }

        /* Route SIGTERM/SIGINT (pkill, logout edge cases, ctrl-C under
           `swift run`) through the normal termination path, so the
           clear-on-quit below runs for them too. Only SIGKILL and crashes
           escape it — the next launch, toggle, or reboot sweeps up. */
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
    }

    /* The remaps are active exactly while Keystone runs: quitting hands
       the keyboard back to stock macOS, so the app's presence is the whole
       story a user has to reason about. (Launch at login keeps it
       seamless across restarts.) */
    func applicationWillTerminate(_ notification: Notification) {
        engine.clear()
    }

    private func perform(_ action: AppPreferences.SwitchAction?) {
        switch action {
        case .toggle: InputSourceSwitcher.toggle()
        case .select(let sourceID): InputSourceSwitcher.select(id: sourceID)
        /* Native bindings are the system shortcut's business. */
        case .native, nil: break
        }
    }

    /* One place decides what the HID system, the monitors, and the menu
       should say, so the toggle, Settings, and the engine never drift. */
    private func syncMapping() {
        let enabled = AppPreferences.isRemapEnabled
        let bindings = enabled ? AppPreferences.bindings : [:]

        /* Every rerouted key — native or Keystone-triggered — goes into the
           one HID mapping list. */
        engine.apply(enabled ? AppPreferences.mappings : [])

        /* Two monitors serve the Keystone-path bindings: the event tap for
           modifiers that switch on a lone release, the HID monitor for keys
           rerouted to nothing that switch the instant they physically go
           down. */
        var releaseKeys: Set<KeyRemap.Key> = []
        var pressKeys: Set<KeyRemap.Key> = []
        for (key, binding) in bindings where binding.usesEventTap {
            switch binding.trigger {
            case .release: releaseKeys.insert(key)
            case .press: pressKeys.insert(key)
            case .remap: break
            }
        }
        if releaseKeys.isEmpty {
            switchKeyMonitor.stop()
        } else {
            switchKeyMonitor.releaseKeys = releaseKeys
            if !switchKeyMonitor.start() {
                NSLog("Keystone: event tap unavailable (Input Monitoring not granted?)")
            }
        }
        if pressKeys.isEmpty {
            physicalKeyMonitor.stop()
        } else {
            physicalKeyMonitor.watched = pressKeys
            if !physicalKeyMonitor.start() {
                NSLog("Keystone: HID monitor unavailable (Input Monitoring not granted?)")
            }
        }

        /* Hold-for-Caps-Lock only observes the rerouted Caps Lock: taps
           stay key-down instant; a hold toggles the real Caps Lock and hops
           the input source back to where the press started. On the native
           path it watches the function key with its own tap; on the press
           path the key produces no event, so PhysicalKeyMonitor feeds it. */
        holdFedByPhysicalKeys = false
        switch (AppPreferences.isHoldForCapsLockEnabled, bindings[.capsLock]?.trigger) {
        case (true, .remap(let destination)):
            holdForCapsMonitor.keyCode = destination.keyCode
            if !holdForCapsMonitor.start() {
                NSLog("Keystone: hold-for-Caps-Lock tap unavailable (Input Monitoring not granted?)")
            }
        case (true, .press):
            holdForCapsMonitor.keyCode = nil
            holdForCapsMonitor.stopTap()
            holdFedByPhysicalKeys = true
        default:
            holdForCapsMonitor.stop()
        }

        toggleItem?.state = enabled ? .on : .off
    }

    private func showOnboarding() {
        if onboardingController == nil {
            onboardingController = OnboardingWindowController { [weak self] in
                UserDefaults.standard.set(true, forKey: Self.onboardingCompletedKey)
                self?.onboardingController = nil
            }
            observeClose(of: onboardingController?.window)
        }
        comeForward()
        onboardingController?.window?.makeKeyAndOrderFront(nil)
    }

    /* Launching the app again while it's already running sends "reopen" to
       the live instance: surface Settings, menu bar icon or not (with the
       icon hidden it is the only way back into the UI, and
       updateActivationPolicy also puts the app in the Dock). An unfinished
       onboarding comes forward instead. */
    func applicationShouldHandleReopen(
        _ sender: NSApplication, hasVisibleWindows: Bool
    ) -> Bool {
        if onboardingController?.window?.isVisible == true {
            showOnboarding()
        } else {
            openSettings()
        }
        return false
    }

    /* Whether macOS started the app at login rather than someone opening
       it. A login item's launch event says so; for an app registered to
       launch at login, the time since the console login backs that up
       (login items started 75–80 s after it, measured 2026-10-18), since a
       hidden menu bar icon must not bring Settings up at every login.
       Unregistered, an early launch is someone opening it. */
    private static var launchedAtLogin: Bool {
        if let event = NSAppleEventManager.shared().currentAppleEvent,
            event.eventID == kAEOpenApplication,
            event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
                == keyAELaunchedAsLogInItem
        {
            return true
        }
        guard SMAppService.mainApp.status == .enabled else { return false }
        var loggedIn = 0
        setutxent()
        while let entry = getutxent() {
            var record = entry.pointee
            let line = withUnsafeBytes(of: &record.ut_line) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if record.ut_type == USER_PROCESS, line == "console" {
                loggedIn = max(loggedIn, record.ut_tv.tv_sec)
            }
        }
        endutxent()
        return Date().timeIntervalSince1970 - Double(loggedIn) < 5 * 60
    }

    /* An accessory app has no visible menu bar, but ⌘-key equivalents are
       still dispatched through the main menu — without one, ⌘W/⌘Q do
       nothing in the settings window. The menu also becomes visible for
       real whenever the app temporarily joins the Dock (regular policy). */
    private func setUpMainMenu() {
        let appMenu = NSMenu()
        let settingsItem = NSMenuItem(
            title: L("Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(updater.makeMenuItem())
        appMenu.addItem(.separator())
        appMenu.addItem(
            NSMenuItem(
                title: L("Quit Keystone"),
                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        let windowMenu = NSMenu(title: L("Window"))
        windowMenu.addItem(
            NSMenuItem(
                title: L("Close Window"),
                action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowMenu.addItem(
            NSMenuItem(
                title: L("Minimize"),
                action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))

        let mainMenu = NSMenu()
        for submenu in [appMenu, windowMenu] {
            let item = NSMenuItem()
            item.submenu = submenu
            mainMenu.addItem(item)
        }
        NSApp.mainMenu = mainMenu
    }

    private func updateStatusItemVisibility() {
        if AppPreferences.isMenuBarIconHidden {
            if let statusItem {
                NSStatusBar.system.removeStatusItem(statusItem)
            }
            statusItem = nil
            toggleItem = nil
        } else if statusItem == nil {
            setUpStatusItem()
        }
        updateActivationPolicy()
    }

    private var isSettingsWindowVisible: Bool {
        settingsWindowController?.window?.isVisible == true
    }

    /* Activation hand-back. An accessory app that activates itself to show
       a window stays the active app after that window closes — macOS never
       moves activation on window close — so a windowless Keystone would be left
       frontmost until the user clicked elsewhere. Anything keyed off the
       frontmost app then misbehaves (Atrium's Option+` lists the front app's
       windows and finds none; plain keys beep). Remember who was active
       before we came forward and give activation back once our last window
       is gone. */
    private var previouslyActiveApp: NSRunningApplication?

    private func comeForward() {
        if !NSApp.isActive,
            let front = NSWorkspace.shared.frontmostApplication,
            front.processIdentifier != ProcessInfo.processInfo.processIdentifier
        {
            previouslyActiveApp = front
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func handBackActivationIfWindowless() {
        guard NSApp.isActive, settingsWindowController?.window?.isVisible != true,
            onboardingController?.window?.isVisible != true
        else { return }
        let previous = previouslyActiveApp
        previouslyActiveApp = nil
        if let previous, !previous.isTerminated,
            previous.activate(from: .current, options: [])
        {
            return
        }
        /* No one to hand back to (quit meanwhile): hiding yields activation
           to whatever the system picks next. */
        NSApp.hide(nil)
    }

    private func observeClose(of window: NSWindow?) {
        guard let window else { return }
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            /* isVisible is still true inside willClose; re-evaluate (leave the Dock, hand
               activation back) on the next runloop cycle. */
            DispatchQueue.main.async {
                self?.updateActivationPolicy()
                self?.handBackActivationIfWindowless()
            }
        }
    }

    /* Dock presence: the app normally stays invisible (accessory policy),
       but while the menu bar icon is hidden AND Settings is open there would
       be no sign the app is running — so it joins the Dock for the duration
       and leaves again when the settings window closes. */
    private func updateActivationPolicy() {
        let wantsDock = AppPreferences.isMenuBarIconHidden && isSettingsWindowVisible
        let policy: NSApplication.ActivationPolicy = wantsDock ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        /* Flipping the policy can drop activation; keep Settings in front.
           Going back to accessory has to wait: macOS 27.2 (measured
           2026-09-18) leaves the window undraggable by its title bar until
           the app goes through a real activation, and the deactivation the
           flip causes lands asynchronously — re-activating right away (even
           on the next run-loop turn or on didResignActive, ~10 ms) is a
           no-op that leaves the window stuck; 50 ms was borderline, 0.2 s
           and up always worked. Going to regular has no such problem. */
        guard isSettingsWindowVisible else { return }
        if policy == .regular {
            NSApp.activate(ignoringOtherApps: true)
            settingsWindowController?.window?.makeKeyAndOrderFront(nil)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, isSettingsWindowVisible else { return }
                NSApp.activate(ignoringOtherApps: true)
                settingsWindowController?.window?.makeKeyAndOrderFront(nil)
            }
        }
    }

    private func setUpStatusItem() {
        /* A fixed length instead of squareLength: square items are as wide
           as the menu bar is tall, which pads a ~18pt symbol with a lot of
           dead space. 20pt hugs the icon while keeping its natural size —
           the same width every Domus app uses. */
        let item = NSStatusBar.system.statusItem(withLength: 20)
        item.button?.image = NSImage(
            systemSymbolName: "capslock", accessibilityDescription: "Keystone")

        let menu = NSMenu()
        let version =
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let about = NSMenuItem(title: "Keystone \(version)", action: nil, keyEquivalent: "")
        about.isEnabled = false
        menu.addItem(about)
        menu.addItem(.separator())
        let toggle = NSMenuItem(
            title: L("Remap Keys"), action: #selector(toggleRemap), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)
        toggleItem = toggle
        let settings = NSMenuItem(
            title: L("Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(updater.makeMenuItem())
        menu.addItem(makeWebsiteItem())
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(
            title: L("Quit Keystone"),
            action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
    }

    private func makeWebsiteItem() -> NSMenuItem {
        let item = NSMenuItem(
            title: L("Domus Website"), action: #selector(openWebsite), keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func openWebsite() {
        NSWorkspace.shared.open(websiteURL)
    }

    @objc private func toggleRemap() {
        AppPreferences.isRemapEnabled.toggle()
    }

    @objc private func openSettings() {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(updater: updater)
            observeClose(of: settingsWindowController?.window)
        }
        /* Accessory apps don't come forward on their own — activate first or
           the window opens behind the current app. */
        comeForward()
        settingsWindowController?.window?.makeKeyAndOrderFront(nil)
        updateActivationPolicy()
    }
}
