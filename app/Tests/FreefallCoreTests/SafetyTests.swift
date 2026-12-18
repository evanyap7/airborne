import Foundation
import Testing
@testable import FreefallCore

@Suite struct SafetyTests {
    @Test func sessionClockPlacesHostTimesOnItsOwnClock() throws {
        // ScreenCaptureKit's displayTime is in host ticks; the brain compares
        // it with a command's `at`, which is this clock.
        let start = DispatchTime.now().uptimeNanoseconds
        let clock = SessionClock(startNanos: start)
        #expect(clock.at(uptimeNanos: start + 1_500_000_000) == 1.5)
        #expect(clock.at(uptimeNanos: start - 1) == nil)
        let before = clock.now()
        let captured = try #require(clock.at(hostTicks: mach_absolute_time()))
        let after = clock.now()
        #expect(captured >= before - 0.001 && captured <= after + 0.001)
    }

    @Test func escapeTwiceWithinOneSecond() {
        var k = KillSwitch()
        let first = k.onEscape(at: 1.0)
        let second = k.onEscape(at: 1.8)
        #expect(!first)
        #expect(second)
        #expect(k.stopped)
        var k2 = KillSwitch()
        let a = k2.onEscape(at: 1.0)
        let b = k2.onEscape(at: 2.5)
        #expect(!a && !b)
        #expect(!k2.stopped)
    }

    /// Feed a sequence of inputs, return the decisions.
    func run(_ a: inout InputArbiter, _ events: [(ObservedInput, Bool)]) -> [InputArbiter.Decision] {
        events.map { a.observe($0.0, agentBusy: $0.1) }
    }

    @Test func arbiterIgnoresOwnTaggedEvents() {
        var a = InputArbiter()
        let d = run(&a, [(ObservedInput(kind: .mouseDown, userData: Freefall.eventTag, time: 1), true)])
        #expect(d == [.ignore])
        #expect(a.lastUserInput == nil)
    }

    @Test func arbiterInterruptsOnUserInputOnlyWhenBusy() {
        var a = InputArbiter()
        let d = run(&a, [
            (ObservedInput(kind: .keyDown, keyCode: 0, time: 1), false),
            (ObservedInput(kind: .keyDown, keyCode: 0, time: 2), true),
            (ObservedInput(kind: .mouseDown, time: 3), true),
            (ObservedInput(kind: .scroll, time: 4), true),
            (ObservedInput(kind: .keyUp, keyCode: 0, time: 5), true),
        ])
        #expect(d == [.ignore, .interrupt, .interrupt, .interrupt, .ignore])
        #expect(a.idleFor(now: 6) == 1)
    }

    // Karabiner-Elements posts untagged flagsChanged events that repeat the
    // current modifier state when the frontmost app changes (#371).
    @Test func flagsChangedWithoutAStateChangeDoesNotInterrupt() {
        let shift: UInt64 = 0x20000
        var a = InputArbiter()
        let d = run(&a, [
            (ObservedInput(kind: .flagsChanged, time: 1, flags: 0), true),
            (ObservedInput(kind: .flagsChanged, time: 1.1, flags: 0), true),
            (ObservedInput(kind: .flagsChanged, time: 2, flags: shift), false),
            (ObservedInput(kind: .flagsChanged, time: 3, flags: shift), true),
        ])
        #expect(d == [.ignore, .ignore, .ignore, .ignore])
        #expect(a.idleFor(now: 3) == 1)
        // A real key still takes over after the noise.
        #expect(a.observe(ObservedInput(kind: .keyDown, keyCode: 0, time: 4), agentBusy: true) == .interrupt)
    }

    @Test func realModifierPressOrReleaseStillTakesOver() {
        let shift: UInt64 = 0x20000, command: UInt64 = 0x100000
        var a = InputArbiter()
        let d = run(&a, [
            (ObservedInput(kind: .flagsChanged, time: 1, flags: shift), true),          // press shift
            (ObservedInput(kind: .flagsChanged, time: 2, flags: shift | command), true), // add command while holding shift
            (ObservedInput(kind: .flagsChanged, time: 3, flags: shift), true),          // release command
            (ObservedInput(kind: .flagsChanged, time: 4, flags: 0), true),              // release shift
        ])
        #expect(d == [.interrupt, .interrupt, .interrupt, .interrupt])
    }

    @Test func modifierHeldBeforeTheRunThenReleasedTakesOver() {
        let option: UInt64 = 0x80000
        var a = InputArbiter()
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 1, flags: option), agentBusy: false) == .ignore)
        // A remapper repeating the held state mid-run is not a takeover.
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 2, flags: option), agentBusy: true) == .ignore)
        // Letting go of the key is.
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 3, flags: 0), agentBusy: true) == .interrupt)
    }

    @Test func ownTaggedModifierEventsDoNotMoveTheKnownState() {
        let command: UInt64 = 0x100000
        var a = InputArbiter()
        #expect(a.observe(ObservedInput(kind: .flagsChanged, userData: Freefall.eventTag, time: 1, flags: command), agentBusy: true) == .ignore)
        #expect(a.lastFlags == 0)
        // An untagged event that repeats the state before ours is still no change.
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 2, flags: 0), agentBusy: true) == .ignore)
        // The user pressing command is a change.
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 3, flags: command), agentBusy: true) == .interrupt)
    }

    // Push to talk while a task runs is talking to it (a correction, a yes),
    // not taking over: its own keys never interrupt. Anything else still does.
    @Test func thePushToTalkShortcutDoesNotTakeOver() {
        let control: UInt64 = 0x40000, shift: UInt64 = 0x20000, capsLock: UInt64 = 0x10000
        var a = InputArbiter()
        a.ownChords = [InputArbiter.OwnChord(Shortcut.defaultTalk)]
        let d = run(&a, [
            (ObservedInput(kind: .flagsChanged, time: 1, flags: control), true),   // press ⌃
            (ObservedInput(kind: .keyDown, keyCode: 49, time: 1.1), true),        // Space
            (ObservedInput(kind: .keyUp, keyCode: 49, time: 3), true),
            (ObservedInput(kind: .flagsChanged, time: 3.1, flags: 0), true),      // let go of ⌃
        ])
        #expect(d == [.ignore, .ignore, .ignore, .ignore])
        // With caps lock on, the same.
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 4, flags: capsLock), agentBusy: true) == .interrupt)
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 5, flags: capsLock | control), agentBusy: true) == .ignore)
        #expect(a.observe(ObservedInput(kind: .keyDown, keyCode: 49, time: 5.1), agentBusy: true) == .ignore)
        // Another key with ⌃, Space with other modifiers, or another modifier: a takeover.
        #expect(a.observe(ObservedInput(kind: .keyDown, keyCode: 8, time: 6), agentBusy: true) == .interrupt)
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 7, flags: capsLock | control | shift), agentBusy: true) == .interrupt)
        #expect(a.observe(ObservedInput(kind: .keyDown, keyCode: 49, time: 7.1), agentBusy: true) == .interrupt)
        // Esc twice still stops everything.
        #expect(a.observe(ObservedInput(kind: .keyDown, keyCode: 53, time: 8), agentBusy: true) == .interrupt)
        #expect(a.observe(ObservedInput(kind: .keyDown, keyCode: 53, time: 8.2), agentBusy: true) == .killAll)
    }

    @Test func withoutOwnShortcutsTheTalkKeysStillTakeOver() {
        var a = InputArbiter()
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 1, flags: 0x40000), agentBusy: true) == .interrupt)
    }

    // Typing a correction into Airborne's own box is not taking over the app
    // it works in; a mouse move or click there still follows the usual rules.
    @Test func keysTypedToAirborneItselfDoNotTakeOver() {
        var a = InputArbiter()
        #expect(a.observe(ObservedInput(kind: .keyDown, keyCode: 0, time: 1), agentBusy: true, keysToSelf: true) == .ignore)
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 1.1, flags: 0x20000), agentBusy: true, keysToSelf: true) == .ignore)
        #expect(a.observe(ObservedInput(kind: .mouseDown, time: 2), agentBusy: true, keysToSelf: true) == .interrupt)
        #expect(a.observe(ObservedInput(kind: .keyDown, keyCode: 0, time: 3), agentBusy: true) == .interrupt)
        #expect(a.observe(ObservedInput(kind: .keyDown, keyCode: 53, time: 4), agentBusy: true, keysToSelf: true) == .interrupt)
    }

    @Test func shortcutEventFlagsReadBackAsTheSameModifiers() {
        for s in [Shortcut.defaultTalk, Shortcut.defaultOpen, Shortcut(keyCode: 49, modifiers: [.control, .shift]), Shortcut(keyCode: 40, modifiers: [.option, .cmd])] {
            #expect(Shortcut.modifiers(fromFlags: s.eventFlags) == s.modifiers)
        }
    }

    @Test func flagsChangedWithoutKnownStateStillInterrupts() {
        var a = InputArbiter()
        #expect(a.observe(ObservedInput(kind: .flagsChanged, time: 1), agentBusy: true) == .interrupt)
    }

    @Test func smallMouseJitterDoesNotInterrupt() {
        var a = InputArbiter()
        let d = run(&a, [
            (ObservedInput(kind: .mouseMove, time: 1.0), true),
            (ObservedInput(kind: .mouseMove, time: 1.5), true),
            (ObservedInput(kind: .mouseMove, time: 1.55), true),
            (ObservedInput(kind: .mouseMove, time: 1.6), true),
        ])
        #expect(d == [.ignore, .ignore, .ignore, .interrupt])
    }

    @Test func escapeTwiceKillsEvenWhenIdle() {
        var a = InputArbiter()
        let esc = Keys.escapeKeyCode
        let d = run(&a, [
            (ObservedInput(kind: .keyDown, keyCode: esc, time: 1.0), false),
            (ObservedInput(kind: .keyDown, keyCode: esc, time: 1.4), false),
        ])
        #expect(d == [.ignore, .killAll])
    }

    @Test func staleTargets() {
        var h = FrameHistory(staleMs: 1500)
        h.record(seq: 1, ts: 0.0, changedRect: nil)
        h.record(seq: 2, ts: 1.0, changedRect: [0, 0, 100, 100])
        // young command: never stale
        #expect(!h.isStale(seq: 1, now: 1.0))
        // old, and the screen changed since: stale
        #expect(h.isStale(seq: 1, now: 2.0))
        // old, but the change is far from the target: still fresh
        #expect(!h.isStale(seq: 1, now: 2.0, point: (900, 700)))
        #expect(h.isStale(seq: 1, now: 2.0, point: (120, 120)))
        // newest frame, nothing changed since
        #expect(!h.isStale(seq: 2, now: 9.0))
        // unknown seq or none: keep
        #expect(!h.isStale(seq: 99, now: 9.0))
        #expect(!h.isStale(seq: nil, now: 9.0))
    }

    @Test func heartbeatsNeverMakeACommandStale() {
        var h = FrameHistory(staleMs: 1500)
        h.record(seq: 1, ts: 0.0, changedRect: [0, 0, 872, 576])
        h.record(seq: 2, ts: 1.0, changedRect: [])  // heartbeat: same picture
        h.record(seq: 3, ts: 2.0, changedRect: [])
        #expect(!h.isStale(seq: 1, now: 3.0, point: (100, 100)))
        h.record(seq: 4, ts: 2.5, changedRect: nil)  // unknown region still counts
        #expect(h.isStale(seq: 1, now: 3.0, point: (100, 100)))
    }
}
