import AppKit
import XCTest
@testable import Zap

/// Key-state bookkeeping and re-enable rules in `EventTapMonitor`, driven
/// through the tap callback with synthesized events. A wrong answer here
/// leaks into every app on the Mac: a swallowed key-up leaves a key "stuck"
/// down, and a tap that switches itself back on swallows ⌘-Tab while paused.
final class EventTapKeyStateTests: XCTestCase {
    private final class Connection: EventTapConnection {
        var isValid = true
        var isEnabled = false
        let registeredEvents: CGEventMask? = EventTapMonitor.requiredEvents

        func setEnabled(_ enabled: Bool) { isEnabled = enabled }
        func invalidate() {
            isValid = false
            isEnabled = false
        }
    }

    private static let qKeyCode: CGKeyCode = 12   // types "q" on US, matched by character anyway

    private var connection: Connection!
    private var monitor: EventTapMonitor!
    private var callback: CGEventTapCallBack!
    private var refcon: UnsafeMutableRawPointer!
    private var switching = false

    override func setUp() {
        super.setUp()
        let connection = Connection()
        self.connection = connection
        monitor = EventTapMonitor(makeConnection: { [unowned self] _, callback, refcon in
            self.callback = callback
            self.refcon = refcon
            return connection
        })
        monitor.isSwitching = { [unowned self] in self.switching }
        XCTAssertTrue(monitor.start())
    }

    override func tearDown() {
        monitor.stop()
        monitor = nil
        super.tearDown()
    }

    // MARK: Held action keys

    /// A Q pressed and released mid-session never reaches the app at all.
    func testAReleaseDuringItsSessionIsConsumed() {
        switching = true
        XCTAssertFalse(reachesApps(.keyDown, qKey(down: true, flags: .maskCommand)))
        XCTAssertFalse(reachesApps(.keyUp, qKey(down: false)))
    }

    /// The pairing rule the bookkeeping exists for: a Q pressed mid-session was
    /// swallowed, so its release is swallowed too, even after the session ended.
    func testAReleaseOutlivingItsSessionIsStillConsumed() {
        switching = true
        XCTAssertFalse(reachesApps(.keyDown, qKey(down: true, flags: .maskCommand)))
        switching = false

        XCTAssertFalse(reachesApps(.keyUp, qKey(down: false)))
    }

    /// The release of a swallowed press can bypass the tap (it was timed out
    /// or rebuilt meanwhile). The next Q typed into another app reaches that
    /// app, so its release must reach it too, or the app sees Q held forever.
    func testAPressTheAppSeesGetsItsReleaseEvenAfterALostOne() {
        switching = true
        XCTAssertFalse(reachesApps(.keyDown, qKey(down: true, flags: .maskCommand)))
        switching = false
        // Q's release never came through the tap.

        XCTAssertTrue(reachesApps(.keyDown, qKey(down: true)))
        XCTAssertTrue(reachesApps(.keyUp, qKey(down: false)),
                        "the app saw this press, so it must see the release")
    }

    /// While the tap is off (Pause Zap), releases go straight to apps and never
    /// clear the record, so a press-then-pause must not swallow a later release.
    func testDisablingTheTapForgetsHeldKeys() {
        switching = true
        XCTAssertFalse(reachesApps(.keyDown, qKey(down: true, flags: .maskCommand)))
        switching = false

        monitor.setEnabled(false)
        // Q released while paused, then pressed again, also while paused.
        monitor.setEnabled(true)

        XCTAssertTrue(reachesApps(.keyUp, qKey(down: false)))
    }

    // MARK: Re-enabling after the system disables the tap

    func testSystemOutageForgetsAReleaseThatMayBelongToAnotherApp() {
        for reason: CGEventType in [.tapDisabledByTimeout, .tapDisabledByUserInput] {
            for sessionStillOpen in [false, true] {
                switching = true
                XCTAssertFalse(reachesApps(.keyDown, qKey(down: true, flags: .maskCommand)))
                // The original Q was released during the outage. A different
                // press reached the front app before Zap recovered.
                reachesApps(reason, CGEvent(source: nil)!)
                switching = sessionStillOpen
                XCTAssertTrue(reachesApps(.keyUp, qKey(down: false)))
            }
        }
    }

    func testOutageDoesNotForwardOrRearmARepeatingShortcut() {
        switching = true
        var shortcuts = 0
        monitor.onShortcutKey = { _, _, _ in shortcuts += 1 }
        XCTAssertFalse(reachesApps(.keyDown, qKey(down: true, flags: .maskCommand)))
        reachesApps(.tapDisabledByTimeout, CGEvent(source: nil)!)

        let repeating = qKey(down: true, flags: .maskCommand)
        repeating.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        XCTAssertFalse(reachesApps(.keyDown, repeating))
        XCTAssertEqual(shortcuts, 1)
        XCTAssertTrue(reachesApps(.keyUp, qKey(down: false)))
    }

    func testSessionStillConsumesPressesItHandlesAfterAnOutage() {
        switching = true
        reachesApps(.tapDisabledByTimeout, CGEvent(source: nil)!)
        XCTAssertFalse(reachesApps(.keyDown, qKey(down: true, flags: .maskCommand)))
        XCTAssertFalse(reachesApps(.keyUp, qKey(down: false)))
    }

    func testASystemDisableReEnablesAnActiveTap() {
        connection.isEnabled = false   // what macOS does on a slow callback

        reachesApps(.tapDisabledByTimeout, CGEvent(source: nil)!)

        XCTAssertTrue(connection.isEnabled)
    }

    /// A disable notification already queued when the user paused Zap must not
    /// switch the tap back on: ⌘-Tab would then be swallowed with no switcher.
    func testASystemDisableLeavesADeliberatelyDisabledTapOff() {
        var reEnableReports = 0
        monitor.onTapReEnabled = { reEnableReports += 1 }
        monitor.setEnabled(false)

        reachesApps(.tapDisabledByTimeout, CGEvent(source: nil)!)
        reachesApps(.tapDisabledByUserInput, CGEvent(source: nil)!)

        XCTAssertFalse(connection.isEnabled)
        XCTAssertEqual(reEnableReports, 0)
    }

    // MARK: Helpers

    /// Feeds `event` to the tap and reports whether it passes on to apps
    /// (`false`: the tap consumed it). Answers a Bool rather than the
    /// unretained event, which would outlive the temporary it points at.
    // MARK: Keys typed with Shift

    /// ⌘ is always down while the switcher is up, and an event then carries "/" for ⇧⌘/ on
    /// a US keyboard. So "?" has to be looked up.
    func testQuestionMarkTogglesTheHints() throws {
        let question = try XCTUnwrap(keyCode { $1 == "?" }, "this layout has no ? on Shift")
        var toggles = 0
        var typed = ""
        monitor.onToggleHelp = { toggles += 1 }
        monitor.onType = { typed.append($0) }
        switching = true

        XCTAssertFalse(reachesApps(.keyDown, key(question, flags: [.maskCommand, .maskShift])))
        XCTAssertEqual(toggles, 1)
        XCTAssertEqual(typed, "")

        XCTAssertFalse(reachesApps(.keyDown, key(question, flags: .maskCommand)))
        XCTAssertEqual(toggles, 1, "without Shift the same key types something else")
    }

    /// ⇧1 types "!" on most keyboards, so it must not switch to the first app.
    func testShiftTurnsADigitIntoItsSymbol() throws {
        guard let digit = keyCode(where: { $0.first?.isNumber == true && $1.first?.isNumber == false }) else {
            throw XCTSkip("this layout types its digits with Shift")
        }
        var typed: [Character] = []
        monitor.onType = { typed.append($0) }
        switching = true

        reachesApps(.keyDown, key(digit, flags: [.maskCommand, .maskShift]))
        XCTAssertFalse(typed.contains(where: \.isNumber), "\(typed)")

        typed = []
        reachesApps(.keyDown, key(digit, flags: .maskCommand))
        XCTAssertEqual(typed.count, 1)
        XCTAssertTrue(typed.contains(where: \.isNumber), "\(typed)")
    }

    /// The first key of this Mac's layout whose plain and shifted characters match.
    private func keyCode(where matches: (_ plain: String, _ shifted: String) -> Bool) -> CGKeyCode? {
        (0...50).first { code in
            let event = NSEvent(cgEvent: key(code))
            return matches(event?.characters(byApplyingModifiers: []) ?? "",
                           event?.characters(byApplyingModifiers: .shift) ?? "")
        }
    }

    private func key(_ code: CGKeyCode, flags: CGEventFlags = []) -> CGEvent {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
        event.flags = flags
        return event
    }

    @discardableResult
    private func reachesApps(_ type: CGEventType, _ event: CGEvent) -> Bool {
        withExtendedLifetime(event) {
            callback(OpaquePointer(bitPattern: 1)!, type, event, refcon) != nil
        }
    }

    private func qKey(down: Bool, flags: CGEventFlags = []) -> CGEvent {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: Self.qKeyCode, keyDown: down)!
        event.flags = flags
        let text = Array("q".utf16)
        event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text)
        return event
    }
}
