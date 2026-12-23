import CoreGraphics
import Foundation
import Testing

@testable import Keystone

/* Drives the real monitor with events that are never posted, and records
   what it would have done to the keyboard. */
@MainActor
private final class Keyboard {
    private final class Record {
        var capsOn = false
        var capsWrites = 0
        var ledWrites = 0
        var sourceReturns = 0
    }

    private let record = Record()
    let monitor: HoldForCapsMonitor

    var capsOn: Bool { record.capsOn }
    var capsWrites: Int { record.capsWrites }
    var sourceReturns: Int { record.sourceReturns }

    func turnOffExternally() { record.capsOn = false }

    init(ledRefreshLimit: TimeInterval = 30) {
        let record = record
        monitor = HoldForCapsMonitor(
            effects: .init(
                targetForToggle: { !record.capsOn },
                apply: {
                    record.capsOn = $0
                    record.capsWrites += 1
                },
                setLEDs: { _ in record.ledWrites += 1 },
                selectSource: { _ in record.sourceReturns += 1 }),
            holdThreshold: 0.2, ledRefreshLimit: ledRefreshLimit)
    }

    func down(_ flags: CGEventFlags = [], key: KeyRemap.FunctionKey = .f19) {
        send(true, flags, key)
    }
    func up(_ flags: CGEventFlags = [], key: KeyRemap.FunctionKey = .f19) {
        send(false, flags, key)
    }

    private func send(_ down: Bool, _ flags: CGEventFlags, _ key: KeyRemap.FunctionKey) {
        let event = CGEvent(
            keyboardEventSource: nil, virtualKey: CGKeyCode(key.keyCode), keyDown: down)!
        event.flags = flags.union(.maskSecondaryFn)
        monitor.handle(type: down ? .keyDown : .keyUp, event: event)
    }

    func hold() async {
        down()
        await wait(0.5)
        up()
        await wait(0.4)
    }

    func wait(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    /// Whether anything is still writing to the LED.
    func ledIsBusy() async -> Bool {
        let before = record.ledWrites
        await wait(0.4)
        return record.ledWrites != before
    }
}

@MainActor @Test func aHoldTogglesCapsLockAndReturnsToTheSource() async {
    let keyboard = Keyboard()
    keyboard.down()
    await keyboard.wait(0.5)
    #expect(await keyboard.ledIsBusy())
    keyboard.up()
    await keyboard.wait(0.4)
    #expect(keyboard.capsOn)
    #expect(keyboard.sourceReturns == 1)
    #expect(await !keyboard.ledIsBusy())

    await keyboard.hold()
    #expect(!keyboard.capsOn)
}

@MainActor @Test(arguments: [
    CGEventFlags.maskShift, .maskCommand, .maskAlternate, .maskControl,
])
func aTapReleasedWithAModifierDownIsStillATap(modifier: CGEventFlags) async {
    let keyboard = Keyboard()
    keyboard.down()
    keyboard.up(modifier)
    await keyboard.wait(0.5)
    #expect(keyboard.sourceReturns == 0)
    #expect(await !keyboard.ledIsBusy())

    keyboard.down()
    keyboard.up()
    await keyboard.wait(0.4)
    #expect(!keyboard.capsOn)
}

@MainActor @Test func aHoldReleasedWithShiftDownStopsTheLED() async {
    let keyboard = Keyboard()
    keyboard.down()
    await keyboard.wait(0.5)
    keyboard.up(.maskShift)
    await keyboard.wait(0.4)
    #expect(keyboard.capsOn)
    #expect(await !keyboard.ledIsBusy())
}

@MainActor @Test func aTapWhileEngagedKeepsCapsLockOn() async {
    let keyboard = Keyboard()
    await keyboard.hold()
    keyboard.down()
    keyboard.up()
    await keyboard.wait(0.4)
    #expect(keyboard.capsOn)
}

@MainActor @Test func aLostKeyUpLeavesNoTimerBehindTheNextPress() async {
    let keyboard = Keyboard()
    keyboard.down()
    await keyboard.wait(0.5)
    /* No key-up. */
    await keyboard.hold()
    #expect(await !keyboard.ledIsBusy())
}

@MainActor @Test func theLEDRefreshGivesUpWhenNoKeyUpComes() async {
    let keyboard = Keyboard(ledRefreshLimit: 0.3)
    keyboard.down()
    await keyboard.wait(1)
    #expect(keyboard.capsOn)
    #expect(await !keyboard.ledIsBusy())
}

private enum AfterTimeout: CaseIterable {
    case lateRelease, nextTap, stop
}

@MainActor @Test(arguments: AfterTimeout.allCases)
private func aTimedOutHoldCannotOverrideAnExternalChange(_ next: AfterTimeout) async {
    let keyboard = Keyboard(ledRefreshLimit: 0.3)
    keyboard.down()
    await keyboard.wait(1)
    #expect(keyboard.capsOn)
    #expect(keyboard.capsWrites == 1)
    keyboard.turnOffExternally()
    switch next {
    case .lateRelease: keyboard.up()
    case .nextTap:
        keyboard.down()
        keyboard.up()
    case .stop: keyboard.monitor.stop()
    }
    await keyboard.wait(0.4)
    #expect(!keyboard.capsOn)
    #expect(keyboard.capsWrites == 1)
}

@MainActor @Test(arguments: [CGEventFlags.maskCommand, CGEventFlags()])
func anIgnoredShortcutDoesNotReassertCapsLock(releaseFlags: CGEventFlags) async {
    let keyboard = Keyboard()
    await keyboard.hold()
    keyboard.turnOffExternally()
    let writes = keyboard.capsWrites
    keyboard.down(.maskCommand)
    keyboard.up(releaseFlags)
    await keyboard.wait(0.4)
    #expect(!keyboard.capsOn)
    #expect(keyboard.capsWrites == writes)
}

@MainActor @Test func remappingMidTapCancelsOnlyTheOldKey() async {
    let keyboard = Keyboard()
    keyboard.down()
    keyboard.monitor.keyCode = KeyRemap.FunctionKey.f18.keyCode
    keyboard.up(key: .f19)
    await keyboard.wait(0.5)
    #expect(keyboard.sourceReturns == 0)
    #expect(await !keyboard.ledIsBusy())

    keyboard.down(key: .f18)
    keyboard.monitor.keyCode = KeyRemap.FunctionKey.f18.keyCode
    await keyboard.wait(0.5)
    keyboard.up(key: .f18)
    await keyboard.wait(0.4)
    #expect(keyboard.sourceReturns == 1)
    #expect(keyboard.capsOn)
}

@MainActor @Test func changingInputPathsCancelsAnUnfinishedTapInEitherDirection() async {
    let keyboard = Keyboard()
    keyboard.down()
    keyboard.monitor.keyCode = nil
    keyboard.monitor.stopTap()
    await keyboard.wait(0.5)
    #expect(keyboard.sourceReturns == 0)

    keyboard.monitor.pressed()
    keyboard.monitor.keyCode = KeyRemap.FunctionKey.f19.keyCode
    await keyboard.wait(0.5)
    #expect(keyboard.sourceReturns == 0)
    #expect(keyboard.capsWrites == 0)
    #expect(await !keyboard.ledIsBusy())
}

@MainActor @Test func remappingAnEngagedHoldCommitsItOnceAndStopsRefreshing() async {
    let keyboard = Keyboard()
    keyboard.down()
    await keyboard.wait(0.5)
    keyboard.monitor.keyCode = KeyRemap.FunctionKey.f18.keyCode
    keyboard.up(key: .f19)
    await keyboard.wait(0.4)
    #expect(keyboard.capsOn)
    #expect(keyboard.capsWrites == 1)
    #expect(await !keyboard.ledIsBusy())
}

@MainActor @Test func turningTheFeatureOffMidHoldStopsTheLED() async {
    let keyboard = Keyboard()
    keyboard.down()
    await keyboard.wait(0.5)
    keyboard.monitor.stop()
    await keyboard.wait(0.3)
    #expect(keyboard.capsOn)
    #expect(await !keyboard.ledIsBusy())
}

@MainActor @Test func stoppingTheTapAloneKeepsAPhysicallyFedHold() async {
    let keyboard = Keyboard()
    keyboard.monitor.keyCode = nil
    keyboard.monitor.pressed()
    keyboard.monitor.keyCode = nil
    keyboard.monitor.stopTap()
    await keyboard.wait(0.5)
    keyboard.monitor.released()
    await keyboard.wait(0.4)
    #expect(keyboard.capsOn)
}
