import AppKit
import Carbon.HIToolbox
import Combine
import KeycapKit
import PictKit

/// Coordinates hotkey input, the app list, and the overlay window.
///
/// Two trigger modes:
/// - **Event-tap mode** (preferred): real ⌘+Tab is intercepted; the overlay shows
///   while Command is held and commits on release — matching the native feel.
/// - **Fallback mode**: an alternate Carbon hotkey advances the selection and
///   auto-commits after a short delay (used when Accessibility is denied).
///
/// A *session* begins on the first cycle and ends on commit/cancel. The overlay
/// is shown after `showDelayMs` (so a quick tap-and-release doesn't flash the UI),
/// or immediately once the user cycles a second time.
final class SwitcherController {

    private let preferences: Preferences
    private let provider: AppListProvider
    private let overlay: OverlayWindowController
    private let eventTap: EventTapMonitor
    private let isAccessibilityTrusted: () -> Bool
    /// Four-char signature `'ZAPH'`, matching Zap's Carbon hotkey constant.
    private static let hotkeySignature: OSType = 0x5A_41_50_48
    private let forwardHotkey = CarbonHotkey(identifier: 1, signature: SwitcherController.hotkeySignature)
    private let reverseHotkey = CarbonHotkey(identifier: 2, signature: SwitcherController.hotkeySignature)

    private var apps: [AppInfo] = []
    private var selectedIndex = 0 {
        didSet {
            guard selectedIndex != oldValue else { return }
            // A lookup for the previous selection must not land on this one.
            windowListLookup.invalidate()
        }
    }
    private var isSessionActive = false
    private var usesEventTap = false
    private var isPaused = false
    private var inputHealthTimer: Timer?
    private static let inputHealthCheckInterval: TimeInterval = 2

    /// Reports the live trigger mode to the Settings UI.
    let inputMode = InputModeReporter()
    private var cancellables: Set<AnyCancellable> = []

    private var windows: [WindowInfo] = []
    private var windowSelectedIndex: Int?

    /// Coordinates off-main window-list enumeration and rejects results that
    /// belong to an earlier selection or session (see `WindowListLookup`).
    private let windowListLookup = WindowListLookup()

    /// The display chosen when the session began. Resolved once (from the pointer
    /// location) so the per-display scoped app list and the panel are guaranteed to
    /// agree on which screen the session is for, even though the panel is presented a
    /// moment later (after `showDelayMs`).
    private var sessionScreen: NSScreen?

    /// The current type-to-search query. Typing letters/digits jumps the highlight
    /// to the best-matching app; a leading digit with an empty query instead jumps
    /// straight to that app and commits (number-key shortcut). Reset on commit,
    /// cancel, explicit Tab/arrow navigation, and Escape — which clears the query
    /// first and only cancels the session once it's empty.
    private var typeBuffer = ""

    /// A Q/H press being disambiguated between its two meanings: a quick *tap*
    /// types the letter into the search query, while a *hold* (key still down
    /// after `shortcutHoldDelay`) undoes the tentatively-typed letter and
    /// quits/hides the app that was highlighted when the key went down. Resolved
    /// by the timer (hold), the key-up (tap), or any other input (tap).
    private var pendingShortcut: PendingShortcut?

    private struct PendingShortcut {
        let key: ShortcutKey
        /// The query to restore when the press turns out to be a hold.
        let bufferBefore: String
        /// The highlighted app at key-down, by pid — indices can shift while the
        /// timer runs — so the shortcut targets what the user saw, not whatever
        /// the tentative letter jumped the highlight to.
        let selectedPIDBefore: pid_t?
        let timer: Timer
    }

    /// How long Q/H must stay down to act as quit/hide rather than type. Driven
    /// by a timer plus the key-up event — not key auto-repeat — so the hold works
    /// even when the user has disabled key repeat.
    private let shortcutHoldDelay: TimeInterval = 0.5

    /// Captures window previews off the hot path. A monotonically-increasing
    /// generation token lets late async captures bail when the window list has
    /// since changed or closed.
    private let thumbnails = WindowThumbnailProvider()
    private var windowsGeneration = 0
    private var thumbnailBatch: Task<Void, Never>?

    /// Short-lived cache of the scoped-display pid sets, so a ⌘-Tab burst doesn't
    /// re-run the system-wide window queries on every press (see `DisplayPIDCache`).
    private var displayPIDCache = DisplayPIDCache()

    private var showTimer: Timer?
    private var autoCommitTimer: Timer?
    private var dwellTimer: Timer?

    /// Safety net for a session the event stream stranded — see
    /// `endStrandedSessionIfNeeded()`. Runs only while an event-tap session is up.
    private var strandedSessionTimer: Timer?

    /// How often to check that a live event-tap session still has ⌘ held. Slow
    /// enough to be free, quick enough that a stranded session can't lock the
    /// keyboard for more than a moment.
    private let strandedSessionCheckInterval: TimeInterval = 0.4

    /// How many consecutive ⌘-is-up readings confirm a stranded session.
    private static let strandedSessionConfirmations = 2

    /// Consecutive ⌘-is-up readings so far. Reset whenever ⌘ is seen held
    /// again, and at the start and end of every session.
    private var commandUpObservations = 0

    /// Auto-commit delay used only in fallback mode.
    private let autoCommitInterval: TimeInterval = 0.8

    /// Apps we asked to quit and are still verifying, keyed by process id. The
    /// app stays in `apps` (shown dimmed, skipped by the selection) until we know
    /// whether it terminated — then it's dropped — or refused, then restored.
    private var pendingQuits: [pid_t: PendingQuit] = [:]

    /// The subset of `apps` currently shown dimmed as pending-quit. Mirrors
    /// `pendingQuits.keys` but kept as a `Set` for cheap membership checks on the
    /// selection hot path; pushed to the overlay so it can dim those icons.
    private var quittingPIDs: Set<pid_t> = []

    /// How long to wait after asking an app to quit before deciding it refused.
    /// Long enough that a normal (even slow) quit completes first, short enough
    /// that a stuck app un-dims while the user may still be holding ⌘.
    private let quitVerificationDelay: TimeInterval = 2

    /// An app the user asked to quit that we're verifying.
    private struct PendingQuit {
        let runningApp: NSRunningApplication
        let timer: Timer
    }

    /// Whether the switcher is currently driven by the real ⌘+Tab event tap.
    var isUsingEventTap: Bool { usesEventTap }

    /// - Parameters:
    ///   - eventTap: The ⌘+Tab tap. Tests pass one built on a fake connection.
    ///   - isAccessibilityTrusted: Whether Accessibility access is granted, so
    ///     tests can drive the event-tap path without a real grant.
    init(preferences: Preferences, iconResolver: IconResolver? = nil,
         eventTap: EventTapMonitor = EventTapMonitor(),
         isAccessibilityTrusted: @escaping () -> Bool = { AccessibilityAuthorizer.isTrusted }) {
        self.preferences = preferences
        self.eventTap = eventTap
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.provider = AppListProvider(preferences: preferences, iconResolver: iconResolver)
        self.overlay = OverlayWindowController(preferences: preferences)
        wireEventTap()
        overlay.onPick = { [weak self] index in self?.pick(index) }
        overlay.onHoverApp = { [weak self] index in self?.hoverApp(index) }
        overlay.onPickWindow = { [weak self] index in self?.pickWindow(index) }
        overlay.onHoverWindow = { [weak self] index in self?.hoverWindow(index) }
        // A click outside the panel dismisses the session (when the user enables it).
        overlay.onClickOutside = { [weak self] in self?.cancel() }
        overlay.onDropFiles = { [weak self] index, urls in self?.openFiles(urls, withAppAt: index) }

        // Reconfigure live if the user toggles the alternate-hotkey preference.
        // `@Published` emits from `willSet`, while the preference still holds
        // the old value, and `applyInputMode` reads the preference, so hop to
        // the main queue and apply once the store has landed. The main queue,
        // unlike `RunLoop.main`, also drains while AppKit tracks the mouse.
        preferences.$useAlternateHotkey
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyInputMode() }
            .store(in: &cancellables)

        // Free cached previews when the user turns the feature off.
        preferences.$showWindowPreviews
            .dropFirst()
            .removeDuplicates()
            .filter { !$0 }
            .sink { [weak self] _ in
                guard let self else { return }
                self.invalidateThumbnailBatch()
                Task { [thumbnails = self.thumbnails] in await thumbnails.clear() }
            }
            .store(in: &cancellables)
    }

    // MARK: Lifecycle

    /// Starts input monitoring, choosing event-tap or fallback mode.
    func start() {
        applyInputMode()
        inputHealthTimer?.invalidate()
        inputHealthTimer = BackgroundPoll.schedule(every: Self.inputHealthCheckInterval) { [weak self] in
            self?.refreshInputModeIfNeeded()
        }
    }

    deinit {
        inputHealthTimer?.invalidate()
        thumbnailBatch?.cancel()
    }

    private func refreshInputModeIfNeeded() {
        guard !isPaused, !preferences.useAlternateHotkey else { return }
        guard Self.shouldRefreshInputMode(isPaused: isPaused,
                                           useAlternateHotkey: preferences.useAlternateHotkey,
                                           accessibilityTrusted: isAccessibilityTrusted(),
                                           usesEventTap: usesEventTap,
                                           tapReady: usesEventTap && eventTap.isReady,
                                           isSessionActive: isSessionActive)
        else { return }

        // A missing key-up must not leave a session alive across replacement.
        cancel()
        applyInputMode()
    }

    /// Retry failed setup after access becomes available without overriding a
    /// deliberate pause or alternate trigger. Healthy hooks are left untouched.
    static func shouldRefreshInputMode(isPaused: Bool, useAlternateHotkey: Bool,
                                       accessibilityTrusted: Bool, usesEventTap: Bool,
                                       tapReady: Bool, isSessionActive: Bool) -> Bool {
        guard !isPaused, !useAlternateHotkey else { return false }
        if usesEventTap { return !accessibilityTrusted || !tapReady }
        return accessibilityTrusted && !isSessionActive
    }

    /// (Re)configures the active trigger based on permission state and the
    /// `useAlternateHotkey` preference. Safe to call repeatedly.
    private func applyInputMode() {
        guard !isPaused else { return }

        // Tear down whatever is currently installed so we start clean.
        eventTap.setEnabled(false)
        forwardHotkey.unregister()
        reverseHotkey.unregister()
        usesEventTap = false

        // The preference forces the ⌥+Tab fallback even when ⌘+Tab is available.
        let forceFallback = preferences.useAlternateHotkey

        if !forceFallback && isAccessibilityTrusted() {
            usesEventTap = eventTap.start()
            if usesEventTap {
                eventTap.setEnabled(true)
                inputMode.update(.eventTap)
                return
            }
        }

        eventTap.stop()
        // Fall back to the Carbon hotkey.
        let registered = startFallback()
        inputMode.update(registered ? .fallback : .unavailable)
    }

    func pause() {
        isPaused = true
        eventTap.setEnabled(false)
        forwardHotkey.unregister()
        reverseHotkey.unregister()
        cancel()
        inputMode.update(.paused)
    }

    func resume() {
        isPaused = false
        // Re-evaluate from scratch: if Accessibility was granted while paused (or
        // since launch), this promotes us from fallback to the real event tap.
        applyInputMode()
    }

    // MARK: Wiring

    private func wireEventTap() {
        eventTap.isSwitching = { [weak self] in self?.isSessionActive ?? false }
        eventTap.onCycle = { [weak self] forward in self?.cycle(forward: forward) }
        eventTap.onCommit = { [weak self] in self?.commit() }
        eventTap.onEscape = { [weak self] in self?.handleEscape() }
        eventTap.onShortcutKey = { [weak self] key, character, isRepeat in
            self?.handleShortcutKey(key, character: character, isRepeat: isRepeat)
        }
        eventTap.onShortcutKeyUp = { [weak self] key in self?.handleShortcutKeyUp(key) }
        eventTap.onNavigateWindows = { [weak self] direction in self?.navigateWindows(direction) }
        eventTap.onType = { [weak self] character in self?.handleTypedCharacter(character) }
        eventTap.onDeleteBackward = { [weak self] in self?.handleTypeBackspace() }
        eventTap.onToggleHelp = { [weak self] in self?.toggleHelp() }
        // Hop off the tap callback before reconciling: the tap was disabled
        // because a callback ran long, so the recovery — which can run a full
        // commit, overlay teardown included — must not happen inside the next one.
        eventTap.onTapReEnabled = { [weak self] in
            // A release during the outage must not turn a tap into a hold.
            self?.cancelPendingShortcut()
            DispatchQueue.main.async { self?.endStrandedSessionIfNeeded() }
        }
    }

    // MARK: Stranded-session recovery

    /// Commits a session whose ⌘ key-up went missing.
    ///
    /// The only thing that ends an event-tap session is the `flagsChanged` event
    /// reporting Command released. The system disables a tap whose callback ran
    /// long (`kCGEventTapDisabledByTimeout`) and *drops* everything sent while it
    /// was off — so that one event can be lost. The session would then stay live
    /// forever: the panel stuck on screen and, worse, every unrecognised key
    /// swallowed while `isSessionActive` is true, which reads as a dead keyboard
    /// in every app. So don't trust the event stream: ask the system for the
    /// modifier state that's actually held.
    private func endStrandedSessionIfNeeded() {
        guard Self.shouldEndStrandedSession(isSessionActive: isSessionActive,
                                            usesEventTap: usesEventTap,
                                            commandDown: Self.isCommandHeld())
        else {
            commandUpObservations = 0
            return
        }
        // Require the observation to persist across two checks. A stranded
        // session is a *sustained* state, so waiting one more tick costs the
        // recovery ~0.4s and buys immunity to a single odd modifier reading (the
        // legitimate key-up never waits on this — it commits from the event).
        commandUpObservations += 1
        guard commandUpObservations >= Self.strandedSessionConfirmations else { return }
        NSLog("Zap: switch session outlived its ⌘ hold (missed key-up); committing")
        commit()
    }

    /// Pure rule for the recovery above: only an event-tap session can be
    /// stranded this way (the Carbon fallback has no ⌘ to watch and auto-commits
    /// on its own timer), and only once Command is no longer physically held.
    static func shouldEndStrandedSession(isSessionActive: Bool, usesEventTap: Bool,
                                         commandDown: Bool) -> Bool {
        isSessionActive && usesEventTap && !commandDown
    }

    /// The modifier state currently held on the keyboard, read from the system
    /// rather than from the (possibly interrupted) tap event stream.
    ///
    /// Best-effort, and used *only* as the safety net's input: the tap's
    /// `flagsChanged` events remain the authoritative commit trigger. Input that
    /// doesn't travel the normal HID path (synthesized events, some remapping
    /// tools) can make the two disagree, which is why the caller demands a
    /// sustained reading rather than acting on one.
    private static func isCommandHeld() -> Bool {
        NSEvent.modifierFlags.contains(.command)
    }

    /// Starts the watchdog for a freshly-begun event-tap session.
    private func startStrandedSessionWatchdog() {
        strandedSessionTimer?.invalidate()
        commandUpObservations = 0
        guard usesEventTap else { return }
        strandedSessionTimer = Self.scheduleTimer(withTimeInterval: strandedSessionCheckInterval,
                                                  repeats: true) { [weak self] _ in
            self?.endStrandedSessionIfNeeded()
        }
    }

    @discardableResult
    private func startFallback() -> Bool {
        // ⌥+Tab forward, ⌥+Shift+Tab reverse.
        let option = UInt32(optionKey)
        let shift = UInt32(shiftKey)
        forwardHotkey.onPressed = { [weak self] in self?.fallbackCycle(forward: true) }
        reverseHotkey.onPressed = { [weak self] in self?.fallbackCycle(forward: false) }
        let forwardResult = forwardHotkey.register(keyCode: KeyCode.Carbon.tab, modifiers: option)
        let reverseResult = reverseHotkey.register(keyCode: KeyCode.Carbon.tab, modifiers: option | shift)
        let forwardOK = forwardResult.isRegistered
        let reverseOK = reverseResult.isRegistered
        if !(forwardOK && reverseOK) {
            let forwardWhy = forwardResult.failureDescription ?? "registered"
            let reverseWhy = reverseResult.failureDescription ?? "registered"
            NSLog("Zap: alternate hotkey registration failed (forward: \(forwardWhy), reverse: \(reverseWhy))")
        }
        // Forward cycling is the essential capability; treat that as "fallback active".
        return forwardOK
    }

    // MARK: Cycling

    private func cycle(forward: Bool) {
        guard !isPaused else { return }
        if isSessionActive {
            advanceSelection(forward: forward)
        } else {
            beginSession(forward: forward)
        }
    }

    private func fallbackCycle(forward: Bool) {
        cycle(forward: forward)
        // Without modifier-release detection, commit after a brief pause.
        scheduleAutoCommit()
    }

    private func beginSession(forward: Bool) {
        // Resolve the display now and reuse it for presentation, so the (possibly
        // per-display scoped) list matches the screen the panel will appear on.
        let screen = targetScreen()
        sessionScreen = screen
        apps = appList(for: screen)
        guard !apps.isEmpty else { return }
        typeBuffer = ""

        // Pre-select the previous app so a single press toggles the two
        // most-recent apps, like the native switcher. Normally that's index 1,
        // but if the frontmost app was excluded (and thus filtered out), index 0
        // already *is* the previous visible app — selecting index 1 would skip it.
        let defaultIndex = defaultSelection(forward: forward, apps: apps,
                                            frontmostAppKey: provider.frontmostAppKey())
        // Pending-quit state outlives the session that requested it (the app is
        // still dimmed and unselectable), so a fresh session must not open with
        // the highlight on an app the commit would refuse anyway.
        selectedIndex = Self.sessionOpeningSelection(defaultIndex: defaultIndex,
                                                     apps: apps,
                                                     quittingPIDs: quittingPIDs,
                                                     forward: forward)
        isSessionActive = true
        startStrandedSessionWatchdog()

        let delay = max(0, preferences.showDelayMs / 1000)
        if delay == 0 {
            presentOverlay()
        } else {
            showTimer = Self.scheduleTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                self?.presentOverlay()
            }
        }
    }

    /// Pure helper computing the initial highlighted index for a new session.
    ///
    /// Forward: highlight the previous app (index 1) so a tap toggles the two
    /// MRU apps — but if the frontmost app didn't survive filtering (it's
    /// excluded), index 0 is already the previous app, so highlight it instead.
    /// Reverse: highlight the least-recently-used app (last index).
    ///
    /// The frontmost app is named by its MRU key, not its bundle identifier —
    /// an identifier would mistake one Chrome wrapper for another and tap-toggle
    /// into the app the user is already in (see `AppInfo.mruKey`).
    ///
    /// A `nil` frontmost means Zap *itself* is frontmost, and that covers two
    /// situations a tap should treat differently — which is what
    /// `zapIsShowingAWindow` distinguishes:
    ///
    /// - **A window of Zap's is on screen** (Settings). The user really is in Zap,
    ///   and Zap keeps itself out of its own list, so index 0 *is* the app a tap
    ///   should reach — highlighting index 1 would skip past the most recent app.
    /// - **Nothing of Zap's is on screen.** Activation is left over from a closed
    ///   Settings window or a dismissed update alert. The MRU list skips Zap's own
    ///   activations, so index 0 is the app the user is looking at and believes
    ///   they are in; committing it would re-commit the current app and read as a
    ///   dead switcher. Highlight index 1, exactly as when the frontmost app
    ///   survives: committing it is a real switch, which also hands Zap's lingering
    ///   activation over and cures the state.
    static func defaultSelection(forward: Bool, apps: [AppInfo], frontmostAppKey: String?,
                                 zapIsShowingAWindow: Bool = false) -> Int {
        guard !apps.isEmpty else { return 0 }
        guard forward else { return apps.count - 1 }
        guard apps.count > 1 else { return 0 }
        guard let frontmostAppKey else { return zapIsShowingAWindow ? 0 : 1 }
        return apps.first?.mruKey == frontmostAppKey ? 1 : 0
    }

    private func defaultSelection(forward: Bool, apps: [AppInfo], frontmostAppKey: String?) -> Int {
        Self.defaultSelection(forward: forward, apps: apps, frontmostAppKey: frontmostAppKey,
                              zapIsShowingAWindow: Self.zapIsShowingAWindow())
    }

    /// Whether a window of Zap's own is on screen, for `defaultSelection`.
    ///
    /// Two signals, one per window Zap can put up.
    ///
    /// - **Settings.** This used to read `NSApp.activationPolicy() == .regular`,
    ///   which worked only because opening Settings switched the whole process to
    ///   `.regular`. Zap now stays `.accessory` for its entire lifetime — that policy
    ///   churn was the root cause this file's retry machinery was compensating for —
    ///   so the policy no longer says anything, and a check on it would answer
    ///   "nothing on screen" while Settings is in front.
    ///
    ///   The window itself is the signal instead. The old comment rejected
    ///   `NSApp.windows` outright, because it also carries the status item's window
    ///   and the overlay panel; the objection is to the *unfiltered* list. Level
    ///   separates them exactly: Settings is Zap's only `.normal`-level window, the
    ///   overlay is `.popUpMenu` (`OverlayWindowController`), and a status item's
    ///   window sits above both. `isVisible` is false for a miniaturised window,
    ///   which is the right answer — a minimised Settings is not a destination, and
    ///   `SettingsWindowController` ends its activation handoff at that point too.
    ///
    /// - **An update alert.** It runs modal, and `modalWindow` tracks it for as long
    ///   as `runModal` is running. The switcher can genuinely reach this: the event
    ///   tap is registered on `.commonModes`, and AppKit counts the modal-panel mode
    ///   among those, so ⌘-Tab is still intercepted while an alert is up. `runModal`
    ///   blocking the main thread does not make the alert unreachable.
    private static func zapIsShowingAWindow() -> Bool {
        if NSApp.modalWindow != nil { return true }
        return NSApp.windows.contains { $0.isVisible && $0.level == .normal }
    }

    private func advanceSelection(forward: Bool) {
        // Explicit Tab/arrow navigation ends any in-progress type-to-search.
        cancelPendingShortcut()
        clearTypeBuffer()
        guard let next = nextSelectableIndex(from: selectedIndex, forward: forward) else { return }
        selectedIndex = next

        if overlay.isVisible {
            overlay.updateSelection(selectedIndex)
            restartDwell()
        } else {
            // User is actively cycling — show the overlay now instead of waiting.
            presentOverlay()
        }
    }

    /// The next index in `direction` that isn't a dimmed pending-quit app, so the
    /// highlight skips over apps on their way out. Wraps around; returns `nil`
    /// only when there's no selectable app (empty, or every app is quitting).
    /// Pure, extracted for unit testing.
    static func nextSelectableIndex(in apps: [AppInfo], skipping quittingPIDs: Set<pid_t>,
                                    from index: Int, forward: Bool) -> Int? {
        guard !apps.isEmpty else { return nil }
        let count = apps.count
        let step = forward ? 1 : -1
        for offset in 1...count {
            let candidate = ((index + step * offset) % count + count) % count
            if !quittingPIDs.contains(apps[candidate].processIdentifier) {
                return candidate
            }
        }
        return nil
    }

    private func nextSelectableIndex(from index: Int, forward: Bool) -> Int? {
        Self.nextSelectableIndex(in: apps, skipping: quittingPIDs, from: index, forward: forward)
    }

    /// The index a fresh session opens on: normally the pre-selected one, but
    /// moved in the session's open direction off an app that is still pending quit
    /// (which outlives the session that requested it) to the next choosable app.
    /// Falls back to the default when nothing is choosable; `commit` already
    /// refuses to activate a quitting app, so the rule stays total. Pure,
    /// extracted for unit testing.
    static func sessionOpeningSelection(defaultIndex: Int, apps: [AppInfo],
                                        quittingPIDs: Set<pid_t>,
                                        forward: Bool) -> Int {
        guard apps.indices.contains(defaultIndex),
              quittingPIDs.contains(apps[defaultIndex].processIdentifier),
              let next = nextSelectableIndex(in: apps, skipping: quittingPIDs,
                                             from: defaultIndex, forward: forward)
        else { return defaultIndex }
        return next
    }

    private func presentOverlay() {
        showTimer?.invalidate()
        showTimer = nil
        guard isSessionActive, !apps.isEmpty, let screen = sessionScreen ?? targetScreen() else { return }
        overlay.show(apps: apps, selectedIndex: selectedIndex, on: screen)
        // `show` clears the dim state; re-apply it in case a quit was requested
        // before the overlay first appeared.
        if !quittingPIDs.isEmpty {
            overlay.setQuitting(quittingPIDs, selectedIndex: selectedIndex)
        }
        restartDwell()
    }

    // MARK: Type-to-search / number jump

    /// Handles a printable character typed mid-session. A leading digit with an
    /// empty query is a number-key shortcut (jump straight to that app and
    /// commit) — unless a visible app name starts with that digit, in which case
    /// the digit is ordinary search text (see `numberJumpIndex(for:)`).
    /// Otherwise the character extends the type-to-search query and the highlight
    /// jumps to the best match.
    private func handleTypedCharacter(_ character: Character) {
        guard isSessionActive else { return }
        // A new character resolves any armed Q/H press as a tap (key rollover).
        cancelPendingShortcut()

        if let target = Self.numberJumpIndex(for: character, currentQuery: typeBuffer,
                                             names: apps.map(\.name)) {
            pick(target)
            return
        }

        // Only letters, digits, and spaces extend the search query; ignore other
        // punctuation/symbols so a stray key doesn't pollute the query.
        guard character.isLetter || character.isNumber || character == " " else { return }
        typeBuffer.append(character)
        applyTypeQuery()
    }

    /// Removes the last character from the type-to-search query (Backspace).
    private func handleTypeBackspace() {
        cancelPendingShortcut()
        guard isSessionActive, !typeBuffer.isEmpty else { return }
        typeBuffer.removeLast()
        applyTypeQuery()
    }

    /// Jumps the highlight to the best matching app (leaving the selection put when
    /// nothing matches, so the user can see and correct the query) and shows the
    /// query badge. The badge is pushed *last* — after any `presentOverlay()`, whose
    /// `show()` resets the model — so a query typed during the show-delay survives.
    private func applyTypeQuery() {
        let match = Self.selectableMatch(query: typeBuffer, apps: apps,
                                         quittingPIDs: quittingPIDs)
        if let index = match {
            selectedIndex = index
            windowSelectedIndex = nil
            if overlay.isVisible {
                overlay.updateSelection(index)
                restartDwell()
            }
        }
        // Force the overlay up (past any show-delay) so the query badge is visible.
        if !typeBuffer.isEmpty, !overlay.isVisible {
            presentOverlay()
        }
        // Tell the badge whether the query landed anywhere. Without it, a typo
        // just makes the highlight stop responding — which, with every keystroke
        // swallowed mid-session, reads as the switcher having frozen.
        overlay.setTypeQuery(typeBuffer, matched: match != nil)
    }

    /// Shows or hides the key-hints footer, forcing the panel up first so the
    /// hints are visible even during the show delay. The overlay owns the state,
    /// so there's nothing here to keep in sync with it.
    private func toggleHelp() {
        guard isSessionActive else { return }
        let shows = !overlay.showsHelp
        if shows, !overlay.isVisible { presentOverlay() }
        // Pushed after any `presentOverlay()`, whose `show()` resets the state.
        overlay.setShowsHelp(shows)
    }

    /// Clears any in-progress type-to-search query and hides its badge.
    private func clearTypeBuffer() {
        guard !typeBuffer.isEmpty else { return }
        typeBuffer = ""
        overlay.setTypeQuery("")
    }

    /// Pure rule for the number-key shortcut: the (zero-based) index a leading
    /// digit jumps to and commits — like clicking that app — or `nil` when the
    /// digit is ordinary search text.
    ///
    /// Search wins over the jump. A digit is only a jump when no *visible* app
    /// name starts with it: "1Password" (and "3CX", "4K Video Downloader", …)
    /// must be reachable by typing its name, and a leading digit that committed a
    /// switch to whatever app happened to sit at that index was a destructive
    /// surprise, not a shortcut. The jump also no-ops (into search) when the
    /// digit names no existing position, so a stray key can never select an
    /// unintended app. Extracted for unit testing.
    static func numberJumpIndex(for character: Character, currentQuery: String,
                                names: [String]) -> Int? {
        guard currentQuery.isEmpty,
              let digit = character.wholeNumberValue, (1...9).contains(digit)
        else { return nil }

        let needle = String(digit)
        guard !names.contains(where: { $0.hasPrefix(needle) }) else { return nil }

        let index = digit - 1
        return names.indices.contains(index) ? index : nil
    }

    /// The app the query should jump to: the best match among apps that can
    /// actually be chosen — a dimmed pending-quit app is skipped (the highlight
    /// may not land on it) — or `nil` when nothing selectable matches, which is
    /// what makes the query badge report the miss. Returned index refers to
    /// `apps`. Pure, extracted for unit testing.
    static func selectableMatch(query: String, apps: [AppInfo],
                                quittingPIDs: Set<pid_t>) -> Int? {
        let candidates = apps.enumerated()
            .filter { !quittingPIDs.contains($0.element.processIdentifier) }
        // A closure, not `\.element.name`: key paths through tuple elements are
        // not accepted by every Swift toolchain, and CI must not hinge on that.
        guard let match = bestMatchIndex(query: query,
                                         names: candidates.map { $0.element.name })
        else { return nil }
        return candidates[match].offset
    }

    /// Pure incremental-search rule: the index of the best app matching `query`,
    /// or `nil` if none match. Preference order, each taking the earliest (most
    /// recently used) candidate: a name that *starts with* the query, then a name
    /// with a *word* starting with the query ("co" → "Visual Studio **Co**de"),
    /// then any *substring* match, and finally an in-order *subsequence* of the
    /// name's characters ("vsc" → "**V**isual **S**tudio **C**ode", "ppt" →
    /// "Microsoft **P**ower**P**oin**t**) — how people type when they're in a
    /// hurry, and safe as the last tier because an exact-ish match always wins.
    /// Case-insensitive. Extracted for unit testing.
    static func bestMatchIndex(query: String, names: [String]) -> Int? {
        let needle = query.lowercased()
        guard !needle.isEmpty else { return nil }

        var wordPrefix: Int?
        var substring: Int?
        var subsequence: Int?
        for (index, name) in names.enumerated() {
            let haystack = name.lowercased()
            if haystack.hasPrefix(needle) {
                return index   // best possible match; earliest one wins
            }
            if wordPrefix == nil, hasWordPrefix(haystack, needle) { wordPrefix = index }
            if substring == nil, haystack.contains(needle) { substring = index }
            // Only worth looking once no substring match has been found and no
            // earlier name already qualified: a higher tier always outranks it.
            if substring == nil, subsequence == nil, isSubsequence(needle, of: haystack) {
                subsequence = index
            }
        }
        return wordPrefix ?? substring ?? subsequence
    }

    /// Whether every character of `needle` appears in `haystack` in order (not
    /// necessarily adjacently) — both already lowercased. An empty needle never
    /// gets here (`bestMatchIndex` returns early), so this always requires at
    /// least one character to land.
    static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var remaining = Substring(needle)
        for character in haystack {
            guard let next = remaining.first else { break }
            if character == next { remaining = remaining.dropFirst() }
        }
        return remaining.isEmpty
    }

    /// Whether any whitespace/punctuation-delimited word in `haystack` starts with
    /// `needle` (both already lowercased).
    private static func hasWordPrefix(_ haystack: String, _ needle: String) -> Bool {
        let separators = CharacterSet.whitespaces.union(.punctuationCharacters)
        return haystack
            .components(separatedBy: separators)
            .contains { $0.hasPrefix(needle) }
    }

    // MARK: Dual-purpose action keys (Q / H / W)

    /// How a dual-purpose action key behaves in the current context.
    enum ShortcutKeyRouting: Equatable {
        /// Perform the shortcut immediately (native switcher behavior).
        case act
        /// The key is an ordinary search letter.
        case type
        /// Type the letter, but holding the key past `shortcutHoldDelay` turns
        /// the press into the shortcut instead.
        case typeAndArmHold
    }

    /// Pure routing rule, extracted for unit testing. With a window-list row
    /// focused the keys keep their native shortcut meaning — the user is
    /// navigating windows, not searching. On the app row, W is just a letter
    /// (close-window needs a focused window), while Q and H type immediately but
    /// arm a hold, so "QuickTime" or "Hammerspoon" are searchable by name and a
    /// *held* ⌘Q/⌘H still quits/hides.
    static func shortcutRouting(for key: ShortcutKey, windowFocused: Bool) -> ShortcutKeyRouting {
        if windowFocused { return .act }
        return key == .closeWindow ? .type : .typeAndArmHold
    }

    private func handleShortcutKey(_ key: ShortcutKey, character: Character?, isRepeat: Bool) {
        guard isSessionActive else { return }
        switch Self.shortcutRouting(for: key, windowFocused: windowSelectedIndex != nil) {
        case .act:
            switch key {
            case .closeWindow:
                // Fires on auto-repeat too, so holding ⌘W closes window after window.
                closeFocusedWindow()
            case .quit:
                if !isRepeat { quitSelected() }
            case .hide:
                if !isRepeat { hideSelected() }
            }
        case .type:
            // Auto-repeat extends the query, exactly like any other letter.
            if let character { handleTypedCharacter(character) }
        case .typeAndArmHold:
            guard !isRepeat else { return }     // repeats just mean "still holding"
            guard let character else {
                // The key types nothing on this layout — no ambiguity to resolve.
                if key == .quit { quitSelected() } else { hideSelected() }
                return
            }
            let bufferBefore = typeBuffer
            let pidBefore = apps.indices.contains(selectedIndex)
                ? apps[selectedIndex].processIdentifier : nil
            handleTypedCharacter(character)     // tentative; undone if this becomes a hold
            // A key that types a digit can jump-and-commit, ending the session;
            // never arm a hold that would outlive it.
            guard isSessionActive else { return }
            let timer = Self.scheduleTimer(withTimeInterval: shortcutHoldDelay,
                                           repeats: false) { [weak self] _ in
                self?.fireHeldShortcut()
            }
            pendingShortcut = PendingShortcut(key: key, bufferBefore: bufferBefore,
                                              selectedPIDBefore: pidBefore, timer: timer)
        }
    }

    /// Key released before the hold delay: the press resolves as a tap, and the
    /// tentatively-typed letter stands.
    private func handleShortcutKeyUp(_ key: ShortcutKey) {
        guard pendingShortcut?.key == key else { return }
        cancelPendingShortcut()
    }

    /// The armed Q/H press turned out to be a hold: undo the tentatively-typed
    /// letter — restoring the query and the selection it had moved — then perform
    /// the shortcut on the app that was highlighted when the key went down.
    private func fireHeldShortcut() {
        guard let pending = pendingShortcut else { return }
        pendingShortcut = nil
        guard isSessionActive else { return }

        typeBuffer = pending.bufferBefore
        if let pid = pending.selectedPIDBefore,
           let index = apps.firstIndex(where: { $0.processIdentifier == pid }),
           !quittingPIDs.contains(pid), selectedIndex != index {
            selectedIndex = index
            // Even an ignored shortcut (such as quitting Finder) must discard
            // the tentative selection’s windows and restore the original dwell.
            restartDwell()
        }
        overlay.setTypeQuery(typeBuffer)
        if overlay.isVisible { overlay.updateSelection(selectedIndex) }

        switch pending.key {
        case .quit: quitSelected()
        case .hide: hideSelected()
        case .closeWindow: break    // never armed: W is a plain letter on the app row
        }
    }

    private func cancelPendingShortcut() {
        pendingShortcut?.timer.invalidate()
        pendingShortcut = nil
    }

    /// Escape undoes one layer per press, like Spotlight: an in-progress search
    /// query first, then a focused window, then the session itself.
    private func handleEscape() {
        cancelPendingShortcut()
        switch Self.escapeStep(hasQuery: !typeBuffer.isEmpty,
                               windowFocused: windowSelectedIndex != nil) {
        case .clearQuery:
            clearTypeBuffer()
        case .unfocusWindow:
            windowSelectedIndex = nil
            overlay.navigateWindowSelection(nil)
        case .cancelSession:
            cancel()
        }
    }

    /// What one Esc press undoes.
    enum EscapeStep: Equatable {
        case clearQuery
        /// Back from a focused window to the app row, keeping the list open.
        case unfocusWindow
        case cancelSession
    }

    /// Pure rule, extracted for unit testing: Esc peels off the innermost layer
    /// first (query, then window focus, then the session), so backing out of a
    /// window doesn't throw the whole switch away.
    static func escapeStep(hasQuery: Bool, windowFocused: Bool) -> EscapeStep {
        if hasQuery { return .clearQuery }
        if windowFocused { return .unfocusWindow }
        return .cancelSession
    }

    // MARK: Commit / cancel

    private func commit() {
        // Never activate an app that's on its way out (selection normally skips
        // these, but guard in case it's the last one standing).
        let targetApp: AppInfo? = {
            guard isSessionActive, apps.indices.contains(selectedIndex) else { return nil }
            let app = apps[selectedIndex]
            return quittingPIDs.contains(app.processIdentifier) ? nil : app
        }()
        let targetWindow: WindowInfo? = {
            guard let index = windowSelectedIndex, windows.indices.contains(index) else { return nil }
            return windows[index]
        }()
        // Count a switch only when we're actually activating something (not a
        // cancel, and not a commit that lands on a quitting app).
        if targetApp != nil {
            preferences.recordSwitch()
        }
        endSession()
        if let targetWindow, let targetApp {
            DispatchQueue.main.async { [provider] in
                // The app may have quit while the switcher was visible.
                // Resolve the captured identity immediately before raising.
                guard let owner = provider.runningApplication(for: targetApp) else { return }
                WindowEnumerator.raise(targetWindow, in: owner)
            }
        } else if let targetApp {
            DispatchQueue.main.async { [weak self] in
                self?.activate(targetApp)
            }
        }
    }

    private func cancel() {
        endSession()
    }

    /// Handles a click on an app icon: select it and switch immediately.
    private func pick(_ index: Int) {
        guard isSessionActive, apps.indices.contains(index) else { return }
        // Ignore clicks on a dimmed app that's quitting.
        guard !quittingPIDs.contains(apps[index].processIdentifier) else { return }
        selectedIndex = index
        windowSelectedIndex = nil
        commit()
    }

    /// Handles files dropped on an app icon: open them with that app (activating it),
    /// then dismiss — like dropping onto an app in the Dock.
    private func openFiles(_ urls: [URL], withAppAt index: Int) {
        guard isSessionActive, apps.indices.contains(index) else { return }
        let target = apps[index]
        // Don't hand files to an app that's on its way out.
        guard !quittingPIDs.contains(target.processIdentifier) else { return }
        endSession()

        guard !urls.isEmpty,
              let runningApp = provider.runningApplication(for: target),
              let appURL = runningApp.bundleURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: configuration) { _, error in
            if let error {
                // `%ld`, not `%d`: Swift's `Int` is 64-bit on every Apple platform,
                // and `%d` is a C `int`.
                NSLog("Zap: failed to open %ld file(s) with %@: %@", urls.count,
                      target.bundleIdentifier, error.localizedDescription)
            }
        }
    }

    private func endSession() {
        showTimer?.invalidate(); showTimer = nil
        autoCommitTimer?.invalidate(); autoCommitTimer = nil
        dwellTimer?.invalidate(); dwellTimer = nil
        strandedSessionTimer?.invalidate(); strandedSessionTimer = nil
        commandUpObservations = 0
        cancelPendingShortcut()
        isSessionActive = false
        typeBuffer = ""
        // `quittingPIDs` and `pendingQuits` are deliberately *not* cleared here:
        // a quit request is about the app, not the session. Its icon stays
        // dimmed and skipped by the selection into the next session until
        // `verifyQuit` resolves it (then drops it or restores it). Clearing them
        // used to redraw the app undimmed and selectable mid-quit.
        windowListLookup.invalidate()
        windows = []
        windowSelectedIndex = nil
        invalidateThumbnailBatch()
        sessionScreen = nil
        overlay.hide()
    }

    private func quitSelected() {
        guard isSessionActive, apps.indices.contains(selectedIndex) else { return }
        let victim = apps[selectedIndex]

        // The Finder can't meaningfully be quit — it relaunches immediately — so
        // leave it in place rather than terminating it and dropping it.
        guard victim.bundleIdentifier != "com.apple.finder" else { return }

        let pid = victim.processIdentifier
        guard !quittingPIDs.contains(pid) else { return }     // already on its way out

        // `terminate()` only *requests* a polite quit (so the app can prompt about
        // unsaved changes); it can keep running. Resolve the live process first so
        // we can later check whether it actually went away.
        guard let runningApp = provider.runningApplication(for: victim) else { return }
        runningApp.terminate()
        quittingPIDs.insert(pid)
        scheduleQuitVerification(for: runningApp)

        // Don't yank the app out yet — dim it and jump the highlight to the next
        // live app. The icon is removed (or restored) once `verifyQuit` knows
        // whether the quit took. A commit while it's dimmed won't re-activate it.
        if let next = nextSelectableIndex(from: selectedIndex, forward: true) {
            selectedIndex = next
        }
        windows = []
        windowSelectedIndex = nil
        invalidateThumbnailBatch()
        overlay.setQuitting(quittingPIDs, selectedIndex: selectedIndex)
        overlay.clearWindows()
        restartDwell()
    }

    /// Hides the highlighted app (⌘H), or un-hides it when it's already hidden —
    /// matching the native switcher. The session stays up so the user can keep
    /// cycling; the dwell restarts because hiding closes the app's visible windows.
    private func hideSelected() {
        guard isSessionActive, apps.indices.contains(selectedIndex) else { return }
        let target = apps[selectedIndex]
        // Don't toggle an app that's on its way out.
        guard !quittingPIDs.contains(target.processIdentifier) else { return }
        guard let runningApp = provider.runningApplication(for: target) else { return }
        // Decide the intended state up front: `isHidden` is KVO-updated
        // asynchronously, so re-reading it right after the call would still
        // report the old value.
        let willHide = !runningApp.isHidden
        if willHide {
            runningApp.hide()
        } else {
            runningApp.unhide()
        }
        // Mark the row immediately, so ⌘H visibly does something instead of the
        // app appearing to be unchanged (the list is a session snapshot).
        setHidden(willHide, at: selectedIndex)
        restartDwell()
    }

    /// Updates the cached hidden state of the app at `index` and re-renders the
    /// row. Cheap: the row's geometry is unchanged, so the panel isn't re-laid-out.
    private func setHidden(_ hidden: Bool, at index: Int) {
        guard apps.indices.contains(index), apps[index].isHidden != hidden else { return }
        let app = apps[index]
        apps[index] = AppInfo(bundleIdentifier: app.bundleIdentifier,
                              name: app.name,
                              processIdentifier: app.processIdentifier,
                              icon: app.icon,
                              isHidden: hidden,
                              bundleURL: app.bundleURL)
        overlay.refreshApps(apps)
    }

    /// Starts the one-shot timer that checks whether `runningApp` actually quit.
    private func scheduleQuitVerification(for runningApp: NSRunningApplication) {
        let pid = runningApp.processIdentifier
        pendingQuits[pid]?.timer.invalidate()
        let timer = Self.scheduleTimer(withTimeInterval: quitVerificationDelay, repeats: false) { [weak self] _ in
            self?.verifyQuit(pid: pid)
        }
        pendingQuits[pid] = PendingQuit(runningApp: runningApp, timer: timer)
    }

    /// Resolves a pending quit: if the app terminated, drop its (dimmed) icon for
    /// good; if it refused — typically a save/confirm dialog keeps it alive —
    /// restore it to full opacity so it can be chosen again.
    private func verifyQuit(pid: pid_t) {
        guard let pending = pendingQuits.removeValue(forKey: pid) else { return }
        let terminated = pending.runningApp.isTerminated
        quittingPIDs.remove(pid)

        // With no session on screen there's nothing to update — the next list the
        // switcher builds reflects reality (terminated apps gone, survivors back).
        guard isSessionActive else { return }

        if terminated {
            removeApp(pid: pid)
        } else {
            overlay.setQuitting(quittingPIDs, selectedIndex: selectedIndex)
        }
    }

    /// Drops a confirmed-quit app from the list, keeping the selection stable, and
    /// re-lays-out the (now narrower) panel.
    private func removeApp(pid: pid_t) {
        guard let index = apps.firstIndex(where: { $0.processIdentifier == pid }) else { return }
        let previousSelection = apps.indices.contains(selectedIndex) ? apps[selectedIndex] : nil
        apps.remove(at: index)
        guard !apps.isEmpty else {
            cancel()
            return
        }
        if let previousSelection, let newIndex = apps.firstIndex(of: previousSelection) {
            selectedIndex = newIndex
        } else {
            selectedIndex = min(selectedIndex, apps.count - 1)
        }
        windows = []
        windowSelectedIndex = nil
        invalidateThumbnailBatch()
        overlay.updateApps(apps, selectedIndex: selectedIndex, quitting: quittingPIDs)
        restartDwell()
    }

    // MARK: Hover

    /// Moves the selection to the hovered app and restarts the dwell timer so its
    /// windows reveal after the configured delay.
    private func hoverApp(_ index: Int) {
        guard isSessionActive, apps.indices.contains(index), index != selectedIndex else { return }
        // Don't let the pointer land the highlight on a dimmed, quitting app.
        guard !quittingPIDs.contains(apps[index].processIdentifier) else { return }
        selectedIndex = index
        overlay.updateHover(index)
        restartDwell()
    }

    private func hoverWindow(_ index: Int) {
        guard windows.indices.contains(index) else { return }
        windowSelectedIndex = index
        overlay.updateWindowSelection(index)
    }

    // MARK: Window list

    /// (Re)starts the dwell timer that reveals the selected app's windows. Clears
    /// any currently-shown window list first.
    private func restartDwell() {
        dwellTimer?.invalidate(); dwellTimer = nil
        clearWindows()
        guard
            preferences.showWindowList,
            isAccessibilityTrusted(),
            overlay.isVisible
        else { return }

        let interval = max(0.1, preferences.windowDwellMs / 1000)
        dwellTimer = Self.scheduleTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            // A spent one-shot timer is still non-nil; clear it so a non-nil
            // `dwellTimer` keeps meaning "the dwell hasn't looked yet", which
            // is what stops ↓ from repeating the lookup.
            self?.dwellTimer = nil
            self?.startWindowLookup(reason: .dwell)
        }
    }

    private func clearWindows() {
        // A lookup for the selection being left must not land on the new one.
        windowListLookup.invalidate()
        guard !windows.isEmpty else { return }
        windows = []
        windowSelectedIndex = nil
        invalidateThumbnailBatch()
        overlay.clearWindows()
    }

    /// Starts an off-main lookup of the selected app's windows. The result is
    /// applied only if the selection and session are unchanged when it lands;
    /// it is shown when it has at least two windows worth choosing between.
    private func startWindowLookup(reason: WindowListLookup.Reason) {
        guard isSessionActive, overlay.isVisible, apps.indices.contains(selectedIndex) else { return }
        // The selection can rest on a quitting app only when it's the last one
        // left; don't reveal windows for an app that's on its way out.
        guard !quittingPIDs.contains(apps[selectedIndex].processIdentifier) else { return }
        let pid = apps[selectedIndex].processIdentifier
        windowListLookup.start(pid: pid,
                               includeFullScreenWindows: preferences.includeFullScreenWindows,
                               reason: reason) { [weak self] result in
            self?.applyWindowLookup(result)
        }
    }

    private func applyWindowLookup(_ result: WindowListLookup.Result) {
        guard isSessionActive, overlay.isVisible, apps.indices.contains(selectedIndex),
              apps[selectedIndex].processIdentifier == result.pid
        else { return }
        windows = result.windows
        windowSelectedIndex = nil
        overlay.setWindows(result.windows, selected: nil)
        if result.focusFirst {
            windowSelectedIndex = 0
            overlay.navigateWindowSelection(0)
        }
        loadThumbnails()
    }

    /// How many window captures may run at once: enough to overlap the
    /// per-capture latency, few enough not to hammer the compositor.
    private static let thumbnailCaptureConcurrency = 3

    /// Kicks off asynchronous preview capture for the visible windows when the
    /// feature is enabled and Screen Recording is granted. Captures run a few at
    /// a time, the selected window's capture starting first (so the tile under
    /// the highlight usually fills in first); each is applied on the main actor
    /// and discarded if the window list changed meanwhile.
    private func loadThumbnails() {
        invalidateThumbnailBatch()
        guard preferences.showWindowPreviews, ScreenRecordingAuthorizer.isGranted else { return }

        let generation = windowsGeneration
        // Minimized/off-screen windows have no backing store to capture.
        let selectedID = windowSelectedIndex
            .flatMap { windows.indices.contains($0) ? windows[$0].cgWindowID : nil }
        let ids = Self.captureOrder(windows.compactMap { $0.isMinimized ? nil : $0.cgWindowID },
                                    selectedID: selectedID)
        guard !ids.isEmpty else { return }

        let capturePixels = WindowPreviewMetrics.capturePixelDimension(backingScale: previewBackingScale())
        thumbnailBatch = Task { [weak self, thumbnails = thumbnails] in
            await withTaskGroup(of: Void.self) { group in
                // Keep at most `thumbnailCaptureConcurrency` captures in flight:
                // start a new one as each finishes, so one slow window can't
                // stall the ones behind it (a fixed batch would wait for its
                // slowest member before starting the next).
                var next = ids.startIndex
                func spawnNext() {
                    guard !Task.isCancelled, next < ids.endIndex else { return }
                    let id = ids[next]
                    next += 1
                    _ = group.addTaskUnlessCancelled {
                        guard let image = await thumbnails.thumbnail(for: id, maxDimension: capturePixels),
                              !Task.isCancelled else { return }
                        await self?.applyWindowThumbnail(image, for: id, generation: generation)
                    }
                }
                for _ in 0..<Self.thumbnailCaptureConcurrency { spawnNext() }
                while !group.isEmpty {
                    _ = await group.next()
                    spawnNext()
                }
            }
        }
    }

    /// Also invalidates results that were already queued for delivery.
    private func invalidateThumbnailBatch() {
        windowsGeneration &+= 1
        thumbnailBatch?.cancel()
        thumbnailBatch = nil
    }

    /// The pixel density previews are drawn at: the session's screen, or the
    /// densest connected screen when the panel is mirrored onto all of them (one
    /// capture serves every mirror). Defaults to Retina when nothing is known.
    private func previewBackingScale() -> CGFloat {
        let screens = preferences.showOnAllScreens ? NSScreen.screens : [sessionScreen].compactMap { $0 }
        return screens.map(\.backingScaleFactor).max() ?? 2
    }

    /// Pure capture order for a preview batch: the selected window first (the
    /// tile the user is looking at fills in first), every other window in list
    /// order. Extracted for unit testing.
    static func captureOrder(_ ids: [CGWindowID], selectedID: CGWindowID?) -> [CGWindowID] {
        guard let selectedID, ids.contains(selectedID) else { return ids }
        return [selectedID] + ids.filter { $0 != selectedID }
    }

    @MainActor
    private func applyWindowThumbnail(_ image: NSImage, for windowID: CGWindowID, generation: Int) {
        guard windowsGeneration == generation else { return }
        overlay.setWindowThumbnail(image, for: windowID)
    }

    /// Moves through the revealed windows with the arrow keys. The list is a
    /// single column; the preview grid has several, so navigation is grid-aware
    /// (Up/Down move a row, Left/Right a column). Up from the top row returns focus
    /// to the app row, matching the list behavior.
    private func navigateWindows(_ direction: WindowNavDirection) {
        // Arrow keys are explicit navigation: they resolve an armed Q/H as a tap.
        cancelPendingShortcut()
        // While the app row is focused (no window highlighted), ←/→ move the app
        // selection itself, matching the native switcher's arrow-key behavior.
        if windowSelectedIndex == nil, direction == .left || direction == .right {
            advanceSelection(forward: direction == .right)
            return
        }
        if windowSelectedIndex == nil, direction == .down {
            switch windowListLookup.downAction(
                windowsShown: !windows.isEmpty,
                dwellPending: !overlay.isVisible || dwellTimer != nil,
                enabled: preferences.showWindowList
            ) {
            case .start:
                revealWindowsNow()
            case .adoptPending:
                windowListLookup.adoptPendingForImmediateReveal()
            case .none:
                break
            }
        }
        guard !windows.isEmpty else { return }
        let columns = preferences.showWindowPreviews ? max(1, overlay.windowGridColumns) : 1
        let next = Self.nextWindowSelection(from: windowSelectedIndex, direction: direction,
                                            count: windows.count, columns: columns)
        guard next != windowSelectedIndex else { return }
        windowSelectedIndex = next
        overlay.navigateWindowSelection(next)
    }

    /// Shows the selected app's windows now, presenting the panel first if the
    /// show delay is still running. The caller's ↓ then focuses the first one.
    private func revealWindowsNow() {
        guard AccessibilityAuthorizer.isTrusted else { return }
        if !overlay.isVisible { presentOverlay() }
        // `presentOverlay` starts a dwell timer, which would reveal the list
        // again later and drop the focus this ↓ is about to set.
        dwellTimer?.invalidate()
        dwellTimer = nil
        startWindowLookup(reason: .immediateReveal)
    }

    /// Pure next-selection rule for arrow-key navigation over `count` windows laid
    /// out row-major in `columns` columns. `nil` means the app row (above the grid)
    /// is focused. A single column reproduces the old list behavior exactly.
    static func nextWindowSelection(from current: Int?, direction: WindowNavDirection,
                                    count: Int, columns: Int) -> Int? {
        guard count > 0 else { return nil }
        let cols = max(1, columns)

        guard let cur = current else {
            // Focus is on the app row; only Down drops into the grid (first cell).
            return direction == .down ? 0 : nil
        }

        let row = cur / cols
        let col = cur % cols
        switch direction {
        case .down:
            // No row below ⇒ stay; otherwise the cell directly below, clamped onto a
            // short last row.
            guard (row + 1) * cols < count else { return cur }
            return min((row + 1) * cols + col, count - 1)
        case .up:
            // From the top row, hand focus back to the app row.
            return row == 0 ? nil : (row - 1) * cols + col
        case .left:
            return col == 0 ? cur : cur - 1
        case .right:
            let target = cur + 1
            return (col + 1 < cols && target < count) ? target : cur
        }
    }

    /// Handles a click on a window row: select it and switch immediately.
    private func pickWindow(_ index: Int) {
        guard isSessionActive, windows.indices.contains(index) else { return }
        windowSelectedIndex = index
        commit()
    }

    /// Closes the focused window (⌘W in the window list) and keeps the list in
    /// sync, advancing the highlight to the next remaining window.
    private func closeFocusedWindow() {
        guard
            isSessionActive,
            let index = windowSelectedIndex,
            windows.indices.contains(index)
        else { return }

        // Only drop the row if the close actually succeeded; otherwise the window
        // (no close button, denied AX action, …) would vanish from the overlay
        // while staying open on screen.
        guard WindowEnumerator.close(windows[index]) else { return }
        windows.remove(at: index)

        if windows.isEmpty {
            invalidateThumbnailBatch()
            windowSelectedIndex = nil
            overlay.clearWindows()
        } else {
            windowSelectedIndex = min(index, windows.count - 1)
            // `setWindows` resets the thumbnail map, so re-request previews for the
            // remaining windows; the provider's cache makes this nearly free.
            overlay.setWindows(windows, selected: windowSelectedIndex)
            loadThumbnails()
        }
    }

    private func scheduleAutoCommit() {
        autoCommitTimer?.invalidate()
        autoCommitTimer = Self.scheduleTimer(withTimeInterval: autoCommitInterval, repeats: false) { [weak self] _ in
            self?.commit()
        }
    }

    // MARK: Helpers

    private func activate(_ info: AppInfo) {
        guard let app = provider.runningApplication(for: info) else {
            NSLog("Zap: could not resolve running app for %@", info.bundleIdentifier)
            return
        }
        // A hidden app (⌘H) won't reappear from `activate` alone — its windows
        // stay hidden — so explicitly unhide it first.
        if app.isHidden {
            app.unhide()
        }
        // `.activateAllWindows` raises every window of the app, not just its main
        // one — so switching to the already-frontmost app still brings all of its
        // windows forward (matching the native switcher). `WindowEnumerator.activate`
        // yields activation cooperatively so the switch works even after Zap has
        // been the active app (e.g. once Settings has been opened).
        if !WindowEnumerator.activate(app, allWindows: true) {
            NSLog("Zap: failed to activate %@", info.bundleIdentifier)
        }
    }

    private func targetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private static func scheduleTimer(withTimeInterval interval: TimeInterval,
                                      repeats: Bool,
                                      block: @escaping (Timer) -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats, block: block)
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// The scope mode in effect for `screen`. Per-display scoping is a multi-display
    /// feature: it's suppressed unless at least two displays are connected (with one
    /// display there's no "other screen" to separate apps onto, and the Settings tab
    /// that controls it is hidden — so leaving it active would strand the setting out
    /// of reach). It's also suppressed while "show on all displays" mirroring is on,
    /// which shares one panel across screens. The stored mode persists in both cases
    /// and resumes once the condition holds again.
    private func scopeMode(for screen: NSScreen?) -> ScreenScopeMode {
        guard let screen, let id = ScreenIdentity.persistentID(for: screen) else { return .off }
        return Self.effectiveScopeMode(stored: preferences.screenScopeMode(forID: id),
                                       mirroring: preferences.showOnAllScreens,
                                       displayCount: NSScreen.screens.count)
    }

    /// Pure rule for the mode that actually applies, given the stored per-display
    /// mode, whether mirroring is on, and how many displays are connected. Scoping
    /// only takes effect with 2+ displays and mirroring off. Extracted for testing.
    static func effectiveScopeMode(stored: ScreenScopeMode, mirroring: Bool,
                                   displayCount: Int) -> ScreenScopeMode {
        guard !mirroring, displayCount >= 2 else { return .off }
        return stored
    }

    /// Builds the app list for `screen`, applying its scope mode. A scoped display
    /// that ends up with no qualifying apps (e.g. a bare secondary display) falls back
    /// to the full list, so ⌘-Tab is never a dead key there.
    private func appList(for screen: NSScreen?) -> [AppInfo] {
        dispatchPrecondition(condition: .onQueue(.main))   // `displayPIDCache` is not synchronized
        let mode = scopeMode(for: screen)
        // A missing persistent id is not a new downgrade path: `scopeMode(for:)`
        // already answers `.off` in that case, so the full list below was the
        // behavior before the cache existed too (and ⌘-Tab is never a dead key).
        guard mode.isScoped, let screen,
              let displayID = ScreenIdentity.persistentID(for: screen) else {
            return provider.currentApps(mode: .off, pidsOnScreen: [])
        }
        // The scoped list's pid set is the expensive part of building the list
        // (a system-wide Quartz window-list copy plus two SkyLight Space queries,
        // synchronous on the main thread). A ⌘-Tab burst lands here every press,
        // so the last answer is reused while it is younger than the cache TTL.
        let pids = displayPIDCache.pids(for: displayID,
                                        now: Date.timeIntervalSinceReferenceDate) {
            ScreenWindowScoper.pidsOwningWindows(
                onDisplay: screen,
                includingFullScreenFromOtherSpaces: preferences.scopeIncludesFullScreenAppsFromOtherSpaces)
        }
        let scoped = provider.currentApps(mode: mode, pidsOnScreen: pids)
        return scoped.isEmpty ? provider.currentApps(mode: .off, pidsOnScreen: []) : scoped
    }
}
