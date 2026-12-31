//
//  OpenSuperWhisperApp.swift
//  OpenSuperWhisper
//
//  Created by user on 05.02.2025.
//

import AVFoundation
import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers

@main
struct OpenSuperWhisperApp: App {
    nonisolated static let isRunningTests = NSClassFromString("XCTestCase") != nil

    @StateObject private var appState = AppState()
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            Group {
                if Self.isRunningTests {
                    EmptyView()
                } else if !appState.hasCompletedOnboarding {
                    OnboardingView()
                } else {
                    ContentView()
                }
            }
            .frame(minWidth: MainWindowPanes.minimum.width, idealWidth: MainWindowPanes.opening.width,
                   minHeight: MainWindowPanes.minimum.height)
            .environmentObject(appState)
            .workFlowControlColors()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(MainWindowPanes.opening)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .sidebar) {
                InspectorMenuItem()
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings...") {
                    if let delegate = NSApplication.shared.delegate as? AppDelegate {
                        delegate.showMainWindow()
                    }
                    SettingsRequest.open()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
        .handlesExternalEvents(matching: Set(arrayLiteral: "openMainWindow"))
    }

    init() {
        guard !Self.isRunningTests else { return }
        if !SingleInstance.shared.claim() { exit(0) }
        // Copies what the old app folders hold before anything reads History.
        _ = RecordingStore.shared
        _ = ShortcutManager.shared
        _ = MicrophoneRequests.shared
        _ = MicrophoneService.shared
    }
}

extension OpenSuperWhisperApp {
    static func startTranscriptionQueue() {
        Task { @MainActor in
            TranscriptionQueue.shared.startProcessingQueue()
            // Only dictations whose measurement was cut off by quitting.
            let store = RecordingStore.shared
            Task.detached(priority: .utility) {
                await store.measureInterruptedSpeechActivity()
            }
        }
    }
}

class AppState: ObservableObject {
    @Published var hasCompletedOnboarding: Bool {
        didSet {
            AppPreferences.shared.hasCompletedOnboarding = hasCompletedOnboarding
        }
    }

    init() {
        var onboarding = AppPreferences.shared.hasCompletedOnboarding
        #if DEBUG
        if let force = DevConfig.shared.forceShowOnboarding {
            onboarding = !force
        }
        #endif
        self.hasCompletedOnboarding = onboarding
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    private var statusItem: NSStatusItem?
    /// The status item's button. Tests set one of their own, so a test run
    /// adds nothing to the menu bar.
    var statusButton: NSButton?
    /// Fires when the meeting's time in the menu bar next changes.
    private var meetingMinuteTimer: Timer?
    private(set) var statusMenu: NSMenu?
    private let meeting: MeetingSessionController
    private var mainWindow: NSWindow?
    private var languageSubmenu: NSMenu?
    private var microphoneService = MicrophoneService.shared
    private var microphoneObserver: AnyCancellable?
    private var meetingObserver: AnyCancellable?
    private var recordingRetentionTimer: Timer?
    private var hideMainWindowAtLaunch = false
    private let now: () -> Date
    private let confirmsEndingMeeting: @MainActor (_ title: String) -> Bool
    private let finishQuitting: @MainActor () -> Void
    private let autoStore: AutoLearnedStore

    override convenience init() {
        self.init(meeting: .shared)
    }

    init(
        meeting: MeetingSessionController,
        now: @escaping () -> Date = Date.init,
        confirmsEndingMeeting: @escaping @MainActor (_ title: String) -> Bool = AppDelegate.askToEndMeeting,
        finishQuitting: @escaping @MainActor () -> Void = { NSApplication.shared.reply(toApplicationShouldTerminate: true) },
        autoStore: AutoLearnedStore = .shared
    ) {
        self.meeting = meeting
        self.autoStore = autoStore
        self.now = now
        self.confirmsEndingMeeting = confirmsEndingMeeting
        self.finishQuitting = finishQuitting
        super.init()
    }

    /// A recording meeting is not lost to a quit: the person is asked, and
    /// what was recorded is in History, under the meeting's name, before
    /// WorkFlow closes. The next launch transcribes it.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard meeting.isBusy else { return .terminateNow }
        if case .recording(let title) = meeting.state, !confirmsEndingMeeting(title) { return .terminateCancel }
        Task {
            await meeting.saveBeforeQuitting()
            finishQuitting()
        }
        return .terminateLater
    }

    /// What Auto learned is saved off the main thread; a dictation deleted
    /// just before quitting must not come back at the next launch.
    func applicationWillTerminate(_ notification: Notification) {
        autoStore.waitForWrites()
    }

    private static func askToEndMeeting(_ title: String) -> Bool {
        NSApplication.shared.activate(ignoringOtherApps: true)
        return endMeetingAlert(title).runModal() == .alertFirstButtonReturn
    }

    static func endMeetingAlert(_ title: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "End this meeting and quit \(AppIdentity.productName)?"
        alert.informativeText = "“\(title)” is still recording. What it recorded so far will be in History, and is transcribed when \(AppIdentity.productName) opens again."
        alert.addButton(withTitle: "End Meeting and Quit")
        alert.addButton(withTitle: "Keep Recording").keyEquivalent = "\u{1b}"
        return alert
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // The XCTest host renders views offscreen. Keeping it out of the Dock
        // stops a test run from taking focus away from the user's work.
        if OpenSuperWhisperApp.isRunningTests {
            NSApplication.shared.setActivationPolicy(.prohibited)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !OpenSuperWhisperApp.isRunningTests else { return }

        SingleInstance.shared.onSecondLaunch { [weak self] in self?.showMainWindow() }
        // Once per Mac, after the old apps' preferences are copied, so an
        // install that had Auto off starts with it on; turning it off later sticks.
        FilterAutoSettings.turnOnOnce()
        setupStatusBarItem()
        migrateLegacyCredentialsInBackground()
        FinishedFolderSession.shared.start()

        // Settings, page and meeting requests go to whichever main window
        // hears them first, so there is only one: a tab would be a second.
        NSWindow.allowsAutomaticWindowTabbing = false

        // The WindowGroup window usually does not exist yet at this point:
        // SwiftUI creates it after applicationDidFinishLaunching, so it is
        // adopted lazily from windowDidBecomeKey instead.
        if let window = Self.resolveMainWindow() {
            adoptMainWindow(window)
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(anyWindowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )

        // SwiftUI owns the WindowGroup window and can replace its delegate,
        // so windowWillClose on AppDelegate is not guaranteed to fire. The
        // notification is delivered regardless of who the delegate is.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(anyWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(cleanupModePreferenceChanged),
            name: .cleanupModeChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(languagePreferenceChanged),
            name: .appPreferencesLanguageChanged,
            object: nil
        )

        let prefs = AppPreferences.shared
        LaunchAtLoginManager.reconcile(enabled: prefs.launchAtLogin)
        if prefs.startHiddenInMenuBar && prefs.hasCompletedOnboarding && RecordingStore.shared.historyProblem == nil
            && RemovedAppRules.pending() == nil {
            hideMainWindowAtLaunch = true
            mainWindow?.orderOut(nil)
            NSApplication.shared.setActivationPolicy(.accessory)
        }

        OpenSuperWhisperApp.startTranscriptionQueue()
        observeMicrophoneChanges()
        observeMeetingChanges()
        
        IndicatorWindowManager.shared.warmUp()
        
        startRecordingRetentionSchedule()

        Task { @MainActor in
            await RecordingStore.shared.backfillMissingDurations()
            await RecordingCompaction.shared.start()
        }
        PerfSignpost.eventSinceProcessStart("launch_ready")
    }

    private func migrateLegacyCredentialsInBackground() {
        Task.detached(priority: .utility) {
            do {
                try LegacyCredentialMigration.run()
            } catch {
                print("WorkFlow could not migrate a legacy credential.")
            }
        }
    }

    private func startRecordingRetentionSchedule() {
        Task { @MainActor in await RecordingRecovery.recoverThenSweep() }

        let timer = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { _ in
            Task { @MainActor in await RecordingRecovery.recoverThenSweep() }
        }
        timer.tolerance = 60 * 60
        recordingRetentionTimer = timer
    }

    /// Brings the main window back when WorkFlow is opened from the Dock,
    /// Finder or Spotlight. Left to SwiftUI, a second window opens beside the
    /// closed one, which this delegate keeps alive and which still listens, so
    /// it would take the Settings and page requests meant for the second.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showMainWindow()
        return false
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        let url = URL(fileURLWithPath: filename)
        openURLs([url])
        return isAudioFile(url) || AgentFilterFile.isFilterFile(url)
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        let urls = filenames.map { URL(fileURLWithPath: $0) }
        sender.reply(toOpenOrPrint: urls.contains { isAudioFile($0) || AgentFilterFile.isFilterFile($0) } ? .success : .failure)
        openURLs(urls)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        openURLs(urls)
    }

    /// Filter files open New filter for review; the last one wins, as a
    /// second file opened later replaces the first. Every other file is
    /// queued for transcription.
    private func openURLs(_ urls: [URL]) {
        let filterFiles = urls.filter(AgentFilterFile.isFilterFile)
        queueAudioURLs(urls.filter { !AgentFilterFile.isFilterFile($0) })
        guard let last = filterFiles.last else { return }
        let opening = AgentFilterOpening.open(last)
        Task { @MainActor in
            showMainWindow()
            MainWindowRequest.review(opening)
        }
    }

    private func queueAudioURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }

        Task { @MainActor in
            showMainWindow()

            for url in urls {
                if isAudioFile(url) {
                    await TranscriptionQueue.shared.addFileToQueue(url: url)
                } else {
                    TranscriptionQueue.shared.importFailed(
                        ImportFailure(name: url.lastPathComponent, reason: ImportFailure.notAudio)
                    )
                }
            }
        }
    }

    private func isAudioFile(_ url: URL) -> Bool {
        if let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
            return contentType.conforms(to: .audio)
        }
        return UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) ?? false
    }
    
    // `@Published` sends a value before storing it. The menu reads the stored
    // one, so both observers wait for the next main-queue turn.

    func observeMicrophoneChanges() {
        microphoneObserver = microphoneService.$availableMicrophones
            .combineLatest(microphoneService.$currentMicrophone)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateStatusBarMenu()
            }
    }

    func observeMeetingChanges() {
        meetingObserver = meeting.$state
            .combineLatest(meeting.$issue, meeting.$startedAt)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateStatusBarMenu()
                self?.updateMeetingSign()
            }
    }

    private func updateMeetingSign() {
        meetingMinuteTimer?.invalidate()
        meetingMinuteTimer = nil
        // The time stays at 0:00 until the microphone delivers audio.
        let elapsed = meeting.isRecording ? meeting.startedAt.map { now().timeIntervalSince($0) } ?? 0 : nil
        if let statusButton {
            MeetingMenuBarSign.show(elapsed, on: statusButton)
        }
        statusItem?.length = elapsed == nil ? NSStatusItem.squareLength : NSStatusItem.variableLength
        guard let elapsed, meeting.startedAt != nil else { return }
        let timer = Timer(timeInterval: MeetingMenuBarSign.untilNextMinute(elapsed), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMeetingSign() }
        }
        // Common modes: the time also moves on while a menu is open.
        RunLoop.main.add(timer, forMode: .common)
        meetingMinuteTimer = timer
    }
    
    private func setupStatusBarItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        
        if let button = statusItem?.button {
            button.action = #selector(statusBarButtonClicked(_:))
            button.target = self
            statusButton = button
        }
        
        updateMeetingSign()
        updateStatusBarMenu()
    }
    
    private func updateStatusBarMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        
        menu.addItem(NSMenuItem(title: AppIdentity.productName, action: #selector(openApp), keyEquivalent: "o"))

        // Meetings are occasional: Start sits low in the menu, but a meeting
        // that is recording, saving, or failed comes first so it can be stopped
        // or explained.
        let meetingItem = NSMenuItem(
            title: Self.meetingMenuTitle(meeting),
            action: #selector(toggleMeeting),
            keyEquivalent: ""
        )
        meetingItem.target = self
        meetingItem.isEnabled = !meeting.isSaving
        let meetingNeedsAttention = meeting.isBusy || meeting.errorMessage != nil
        if meetingNeedsAttention {
            menu.addItem(meetingItem)
        }

        let cleanupModeItem = NSMenuItem(title: "Filter", action: nil, keyEquivalent: "")
        let cleanupModeMenu = NSMenu()
        DictationModeMenu.populate(
            cleanupModeMenu,
            filters: CustomCleanupFilterStore.load(),
            isAuto: FilterAutoSettings.isEnabled() && FilterAutoSettings.nextPick() == nil,
            selection: FilterAutoSettings.nextPick() ?? CustomCleanupFilterStore.currentSelection(),
            fallback: FilterAutoSettings.fallback(),
            target: self,
            select: #selector(selectCleanupMode(_:)),
            selectAuto: #selector(selectAutoFilter),
            manage: #selector(openFilters)
        )
        cleanupModeMenu.addItem(.separator())
        let learnItem = NSMenuItem(
            title: "Learn from Finished Writing…",
            action: #selector(openLearning),
            keyEquivalent: ""
        )
        learnItem.target = self
        learnItem.toolTip = "Teach a filter your style from writing you finished"
        cleanupModeMenu.addItem(learnItem)
        cleanupModeItem.submenu = cleanupModeMenu
        menu.addItem(cleanupModeItem)
        
        let transcriptionLanguageItem = NSMenuItem(title: "Language", action: nil, keyEquivalent: "")
        languageSubmenu = NSMenu()
        
        if let languageSubmenu {
            populateLanguageSubmenu(languageSubmenu)
        }
        
        transcriptionLanguageItem.submenu = languageSubmenu
        menu.addItem(transcriptionLanguageItem)
        
        menu.addItem(NSMenuItem.separator())
        
        let microphoneMenu = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        
        let microphones = microphoneService.availableMicrophones
        let currentMic = microphoneService.currentMicrophone
        
        if microphones.isEmpty {
            let noDeviceItem = NSMenuItem(title: "No microphones available", action: nil, keyEquivalent: "")
            noDeviceItem.isEnabled = false
            submenu.addItem(noDeviceItem)
        } else {
            let builtInMicrophones = microphones.filter { $0.isBuiltIn }
            let externalMicrophones = microphones.filter { !$0.isBuiltIn }
            
            for microphone in builtInMicrophones {
                let item = NSMenuItem(
                    title: microphone.displayName,
                    action: #selector(selectMicrophone(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = microphone
                
                if let current = currentMic, current.id == microphone.id {
                    item.state = .on
                }
                
                submenu.addItem(item)
            }
            
            if !builtInMicrophones.isEmpty && !externalMicrophones.isEmpty {
                submenu.addItem(NSMenuItem.separator())
            }
            
            for microphone in externalMicrophones {
                let item = NSMenuItem(
                    title: microphone.displayName,
                    action: #selector(selectMicrophone(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = microphone
                
                if let current = currentMic, current.id == microphone.id {
                    item.state = .on
                }
                
                submenu.addItem(item)
            }
        }
        
        microphoneMenu.submenu = submenu
        menu.addItem(microphoneMenu)

        if !meetingNeedsAttention {
            menu.addItem(NSMenuItem.separator())
            menu.addItem(meetingItem)
        }

        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q"))
        
        statusMenu = menu
        statusItem?.menu = menu
    }
    
    @objc private func selectMicrophone(_ sender: NSMenuItem) {
        guard let device = sender.representedObject as? MicrophoneService.AudioDevice else { return }
        microphoneService.selectMicrophone(device)
    }
    
    @objc private func statusBarButtonClicked(_ sender: Any) {
        statusItem?.button?.performClick(nil)
    }
    
    @objc private func openApp() {
        showMainWindow()
    }

    @objc private func openFilters() {
        showMainWindow()
        MainWindowRequest.open(.filters)
    }

    @objc private func openLearning() {
        showMainWindow()
        MainWindowRequest.open(.learn)
    }

    /// Idle reads as an action, the way the main window's More menu does.
    static func meetingMenuTitle(_ meeting: MeetingSessionController) -> String {
        meeting.state == .idle && meeting.errorMessage == nil ? "Start Meeting Recording…" : meeting.statusLabel
    }

    @objc private func toggleMeeting() {
        Self.performMeetingMenuItem(meeting, showMainWindow: showMainWindow)
    }

    /// Stops a recording meeting; otherwise opens Meetings with its name
    /// field focused, where Start meeting records.
    static func performMeetingMenuItem(_ meeting: MeetingSessionController, showMainWindow: () -> Void) {
        if meeting.isRecording {
            Task { await meeting.stop() }
        } else if !meeting.isBusy {
            showMainWindow()
            MainWindowRequest.startMeeting()
        }
    }

    @objc private func selectAutoFilter() {
        FilterAutoSettings.setEnabled(true)
        FilterAutoSettings.setNextPick(nil)
        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
    }

    @objc private func selectCleanupMode(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? String,
              let selection = CleanupFilterSelection(tag: tag) else { return }
        CustomCleanupFilterStore.select(selection)
        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
    }

    @objc private func cleanupModePreferenceChanged() {
        updateStatusBarMenu()
    }
    
    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
    
    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let languageCode = sender.representedObject as? String else { return }
        
        // Update preferences
        AppPreferences.shared.whisperLanguage = languageCode
        
        // Update menu item states
        if let submenu = sender.menu {
            for item in submenu.items {
                item.state = .off
            }
            sender.state = .on
        }
    }
    
    @objc private func languagePreferenceChanged() {
        updateLanguageMenuSelection()
    }
    
    private func updateLanguageMenuSelection() {
        guard let languageSubmenu = languageSubmenu else { return }
        populateLanguageSubmenu(languageSubmenu)
    }
    
    private func populateLanguageSubmenu(_ submenu: NSMenu) {
        submenu.removeAllItems()
        
        let supportedLanguages = LanguageUtil.supportedLanguages(
            fluidAudioModelVersion: AppPreferences.shared.fluidAudioModelVersion
        )
        let currentLanguage = AppPreferences.shared.whisperLanguage
        
        for languageCode in supportedLanguages {
            let languageName = LanguageUtil.languageNames[languageCode] ?? languageCode
            let languageItem = NSMenuItem(title: languageName, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            languageItem.target = self
            languageItem.representedObject = languageCode
            languageItem.state = (currentLanguage == languageCode) ? .on : .off
            submenu.addItem(languageItem)
        }
    }
    
    /// The WindowGroup window must be told apart from the other windows the
    /// app creates: the status item's NSStatusBarWindow, the borderless
    /// indicator NSPanel and SwiftUI sheet host windows.
    static func isMainAppWindow(_ window: NSWindow) -> Bool {
        !(window is NSPanel) && !window.isSheet && window.styleMask.contains(.titled)
    }

    private static func resolveMainWindow() -> NSWindow? {
        NSApplication.shared.windows.first(where: isMainAppWindow)
    }

    /// SwiftUI creates the WindowGroup window after applicationDidFinishLaunching
    /// and can recreate it later, so the reference is (re)captured whenever a
    /// main-type window becomes key.
    @objc private func anyWindowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              Self.isMainAppWindow(window),
              window !== mainWindow
        else { return }
        adoptMainWindow(window)
    }

    private func adoptMainWindow(_ window: NSWindow) {
        mainWindow = window
        window.delegate = self
        window.minSize = MainWindowPanes.minimum
        // SwiftUI restores a saved frame over defaultSize, so an install that
        // opened the narrower single-column window would keep it.
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: MainWindowPanes.savedFrameWidenedKey) {
            defaults.set(true, forKey: MainWindowPanes.savedFrameWidenedKey)
            if let visible = (window.screen ?? NSScreen.main)?.visibleFrame,
               let widened = MainWindowPanes.widenedFrame(window.frame, within: visible) {
                window.setFrame(widened, display: true)
            }
        }

        if hideMainWindowAtLaunch {
            hideMainWindowAtLaunch = false
            window.orderOut(nil)
            NSApplication.shared.setActivationPolicy(.accessory)
        }
    }

    @objc private func anyWindowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, Self.isMainAppWindow(closing) else { return }
        // Deferred so the check runs after the window has actually closed.
        DispatchQueue.main.async {
            let anyMainWindowVisible = NSApplication.shared.windows.contains {
                $0 !== closing && Self.isMainAppWindow($0) && $0.isVisible
            }
            if !anyMainWindowVisible {
                NSApplication.shared.setActivationPolicy(.accessory)
            }
        }
    }

    func showMainWindow() {
        NSApplication.shared.setActivationPolicy(.regular)

        if mainWindow == nil {
            mainWindow = Self.resolveMainWindow()
        }

        if mainWindow?.isVisible != true {
            PerfSignpost.begin(.historyOpen)
        }
        if let window = mainWindow {
            if !window.isVisible {
                window.makeKeyAndOrderFront(nil)
            }
            window.orderFrontRegardless()
            NSApplication.shared.activate(ignoringOtherApps: true)
        } else {
            let url = URL(string: "openSuperWhisper://openMainWindow")!
            // Without naming this app, macOS may hand the link to another
            // copy of WorkFlow, which would open only to ask this one again.
            NSWorkspace.shared.open([url], withApplicationAt: Bundle.main.bundleURL, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

extension AppDelegate: NSWindowDelegate {}

/// The menu bar's Filter menu: Auto, the built-in filters, and saved
/// filters, which stay flat while few and move into submenus by base mode
/// once the collection is large.
enum DictationModeMenu {
    static func populate(
        _ menu: NSMenu,
        filters: [CustomCleanupFilter],
        isAuto: Bool,
        selection: CleanupFilterSelection,
        fallback: CleanupFilterSelection,
        fallbackName: String? = nil,
        target: AnyObject,
        select: Selector,
        selectAuto: Selector,
        manage: Selector
    ) {
        func writingItem(_ title: String, selection item: CleanupFilterSelection, toolTip: String) -> NSMenuItem {
            let menuItem = NSMenuItem(title: title, action: select, keyEquivalent: "")
            menuItem.target = target
            menuItem.representedObject = item.tag
            menuItem.state = !isAuto && item == selection ? .on : .off
            menuItem.toolTip = toolTip
            return menuItem
        }
        let fallbackName: String = fallbackName ?? {
            switch fallback {
            case .builtIn(let mode): mode.displayName
            case .custom(let id): filters.first { $0.id == id }?.name ?? CleanupMode.everyday.displayName
            }
        }()
        let autoItem = NSMenuItem(title: WritingFilterPreferences.autoTitle, action: selectAuto, keyEquivalent: "")
        autoItem.target = target
        autoItem.state = isAuto ? .on : .off
        autoItem.toolTip = "Picks each dictation's filter from your rules and what it learned; otherwise \(fallbackName). A filter picked below is for the next dictation only."
        menu.addItem(autoItem)
        menu.addItem(.separator())
        for mode in CleanupMode.allCases {
            menu.addItem(writingItem(mode.displayName, selection: .builtIn(mode), toolTip: mode.description))
        }
        if !filters.isEmpty {
            menu.addItem(.separator())
            if FilterCollection.isLarge(filters) {
                for group in FilterCollection.grouped(filters) {
                    let groupItem = NSMenuItem(
                        title: "Based on \(group.mode.displayName) (\(group.filters.count))", action: nil, keyEquivalent: ""
                    )
                    let groupMenu = NSMenu()
                    groupMenu.autoenablesItems = false
                    for filter in group.filters {
                        groupMenu.addItem(writingItem(filter.name, selection: .custom(filter.id), toolTip: filter.summary))
                    }
                    groupItem.submenu = groupMenu
                    // The group holding the filter in use shows a dash.
                    groupItem.state = !isAuto && group.filters.contains { .custom($0.id) == selection } ? .mixed : .off
                    menu.addItem(groupItem)
                }
            } else {
                for filter in filters {
                    menu.addItem(writingItem(filter.name, selection: .custom(filter.id), toolTip: filter.summary))
                }
            }
        }
        menu.addItem(.separator())
        let manageItem = NSMenuItem(title: "Manage Filters…", action: manage, keyEquivalent: "")
        manageItem.target = target
        manageItem.toolTip = "See every filter, make a new one, and set up Auto"
        menu.addItem(manageItem)
    }
}
