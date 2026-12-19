// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import AppKit
import AudioToolbox
import Carbon
import CoreAudio
import Foundation
import IOKit
import IOKit.hidsystem
import Network
import SQLite3

/// Watches the dictation shortcut from its own run loop thread, so a keystroke anywhere on the
/// Mac never waits for Tok's main thread, and a busy main thread never delays the keystroke.
///
/// Threads: key and tap state belong to the hotkey thread. `start`, `stop`, `resetToggle`, and
/// `setTurnActive` are called on main and reach that state through the thread's run loop. The
/// callbacks are delivered on main. No lock is involved, so none is ever held across a tap call.
final class HotkeyManager {

  let binding: KeyBinding
  let mode: String
  // Hotkey thread only.
  private var isKeyDown: Bool = false
  private var physicalKeyDown = false
  var lastStateChangeTime: CFAbsoluteTime = 0
  /// Counts the presses acted on, so a reset decided for one press never undoes a later one.
  private var pressSerial: UInt64 = 0
  private var primaryTap: HotkeyTap?
  private var secondaryTap: HotkeyTap?
  private var turnActive = false
  private var secondaryEnabled = false

  // Main thread only.
  private var runLoop: CFRunLoop?
  private var stopped = false
  private var deliveredSerial: UInt64 = 0

  // Set before start(). The first two are replaced by tests, which must neither install a real
  // tap nor wait for main.
  var makeTap: (CGEventMask, @escaping (CGEventType, CGEvent) -> Void) -> HotkeyTap? = {
    SystemHotkeyTap(mask: $0, handler: $1)
  }
  var deliver: (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }
  var onKeyDown: (() -> Void)?
  /// Receives the uptime of the physical release, from the event itself.
  var onKeyUp: ((TimeInterval) -> Void)?
  // Another key was pressed while the shortcut was held: Fn plus Delete, Fn plus arrow.
  // Fires once per hold; the release that follows delivers no onKeyUp (audit F10).
  var onChord: (() -> Void)?
  // Escape was pressed. Observed, never swallowed: the tap is listen-only, so the
  // destination app receives the same Escape (audit F11).
  var onCancelKey: (() -> Void)?
  var readKeyState: (CGKeyCode) -> Bool = {
    CGEventSource.keyState(.combinedSessionState, key: $0)
  }

  init(binding: KeyBinding, mode: String) {
    self.binding = binding
    self.mode = mode
    // A modifier binding reports itself through flagsChanged only, so chord and Escape
    // detection are what put key-downs in its mask. An F-key or custom binding already
    // subscribes to key-downs, so nothing widens for it.
    switch binding {
    case .fKey, .custom: detectsChords = false
    default: detectsChords = true
    }
  }

  // Chord detection ("another key pressed while the shortcut is held") and Escape need
  // key-downs, which a modifier binding does not report. They come from a second tap that
  // exists for exactly those bindings and listens only while a turn needs it.
  let detectsChords: Bool

  // Set when a chord fired during the current hold, cleared when the hold ends.
  private var chordLatched = false

  static let escapeKeyCode: CGKeyCode = 53

  /// True while the shortcut key is physically down. Deliberately not the toggle mode's
  /// armed state: a toggle turn is dictated hands-free, and typing during it (Cmd plus Tab,
  /// say) is not a chord against a key nobody is holding.
  var isPhysicallyHeld: Bool { physicalKeyDown }

  /// The key code the binding itself reports, so the shortcut's own events are never read
  /// as a chord against it.
  private var bindingKeyCode: CGKeyCode {
    switch binding {
    case .rightOption: return 61
    case .leftOption: return 58
    case .rightControl: return 62
    case .leftControl: return 59
    case .rightCmd: return 54
    case .leftCmd: return 55
    case .fn: return 63
    case .fKey(let code), .custom(let code): return code
    }
  }

  private static func bit(_ type: CGEventType) -> CGEventMask {
    CGEventMask(1) << CGEventMask(type.rawValue)
  }

  /// Only the events the binding itself needs (audit F12). A modifier is reported through
  /// flagsChanged; an F-key or custom key needs keyDown and keyUp. A listen-only tap is woken
  /// for every event it subscribes to, so a modifier binding sleeps through ordinary typing.
  var eventMask: CGEventMask {
    detectsChords ? Self.bit(.flagsChanged) : Self.bit(.keyDown) | Self.bit(.keyUp)
  }

  /// What the second tap listens to, or nil for a binding whose own tap already reports
  /// key-downs.
  var secondaryEventMask: CGEventMask? { detectsChords ? Self.bit(.keyDown) : nil }

  /// Main thread. Installs the taps on a new thread and returns once they are listening, or
  /// false when macOS refused them.
  func start() -> Bool {
    guard runLoop == nil, !stopped else { return false }
    let ready = DispatchSemaphore(value: 0)
    var startedLoop: CFRunLoop?
    // The thread holds the manager until its run loop ends, so an event that is already being
    // handled when stop() is called still has an owner.
    let thread = Thread { [self] in
      guard installTaps() else {
        ready.signal()
        return
      }
      // Keeps the run loop alive whatever happens to the taps' own sources.
      var context = CFRunLoopSourceContext()
      let keepAlive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context)
      CFRunLoopAddSource(CFRunLoopGetCurrent(), keepAlive, .commonModes)
      startedLoop = CFRunLoopGetCurrent()
      ready.signal()
      CFRunLoopRun()
    }
    thread.name = "com.adhishthite.tok.hotkey"
    thread.qualityOfService = .userInteractive
    thread.start()
    ready.wait()
    runLoop = startedLoop
    return runLoop != nil
  }

  /// Hotkey thread.
  private func installTaps() -> Bool {
    let handler: (CGEventType, CGEvent) -> Void = { [unowned self] type, event in
      handleCGEvent(type: type, event: event)
    }
    guard let primary = makeTap(eventMask, handler) else { return false }
    if let mask = secondaryEventMask {
      guard let secondary = makeTap(mask, handler) else {
        primary.invalidate()
        return false
      }
      secondaryTap = secondary
    }
    primaryTap = primary
    primary.setEnabled(true)
    return true
  }

  /// Runs `action` on the hotkey thread, after everything main asked for before it. Before
  /// start() there is no such thread and no tap, so it runs in place.
  private func perform(_ action: @escaping () -> Void) {
    guard let runLoop else {
      if !stopped { action() }
      return
    }
    CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, action)
    CFRunLoopWakeUp(runLoop)
  }

  /// Main thread. Whether a turn is anywhere between its press and its result. While one is,
  /// Escape must be heard, so a modifier binding's second tap stays on.
  func setTurnActive(_ active: Bool) {
    perform { [self] in
      turnActive = active
      updateSecondaryTap()
    }
  }

  /// Hotkey thread. The physical hold counts too: the second key of a chord can follow the
  /// press faster than main can answer it.
  private func updateSecondaryTap() {
    let wanted = turnActive || physicalKeyDown
    guard let secondaryTap, wanted != secondaryEnabled else { return }
    secondaryEnabled = wanted
    secondaryTap.setEnabled(wanted)
  }

  /// Hotkey thread. Hands an event to main, unless the manager was stopped in the meantime.
  private func notify(_ callback: @escaping (HotkeyManager) -> Void) {
    let serial = pressSerial
    deliver { [self] in
      guard !stopped else { return }
      deliveredSerial = serial
      callback(self)
    }
  }

  /// Hotkey thread.
  func handleCGEvent(type: CGEventType, event: CGEvent) {
    // macOS turned a tap off after a timeout. The same notice follows our own switching of the
    // second tap, so each tap goes back to the state it is meant to be in, not simply to on.
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      primaryTap?.setEnabled(true)
      if secondaryEnabled { secondaryTap?.setEnabled(true) }
      return
    }
    // Tok's own paste is not the user typing.
    guard event.getIntegerValueField(.eventSourceUserData) != TextInjector.syntheticEventMarker
    else { return }
    let eventTime = Double(event.timestamp) / 1_000_000_000
    let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
    let flags = event.flags

    if type == .keyDown, keyCode == Self.escapeKeyCode {
      // Escape during a hold also ends that hold: the engine abandons the turn, so the
      // release must not run the finish pipeline either.
      if isPhysicallyHeld { chordLatched = true }
      // A toggle turn ends here as well. Waiting for main to say so would let a quick next
      // press read as the second press of the turn that was just cancelled.
      if mode == "toggle" { isKeyDown = false }
      notify { $0.onCancelKey?() }
      return
    }

    // A second key pressed while the shortcut is held is a system chord (Fn plus Delete,
    // Fn plus Home), not a dictation. Only the binding's own key is exempt.
    if type == .keyDown, detectsChords, isPhysicallyHeld, keyCode != bindingKeyCode {
      guard !chordLatched else { return }
      chordLatched = true
      notify { $0.onChord?() }
      return
    }

    switch binding {
    case .rightOption:
      if type == .flagsChanged && keyCode == 61 {
        let isPressed = modifierPressed(
          keyCode, flags, family: .maskAlternate,
          own: NX_DEVICERALTKEYMASK, other: NX_DEVICELALTKEYMASK)
        updateKeyState(pressed: isPressed, eventTime: eventTime)
      }
    case .leftOption:
      if type == .flagsChanged && keyCode == 58 {
        let isPressed = modifierPressed(
          keyCode, flags, family: .maskAlternate,
          own: NX_DEVICELALTKEYMASK, other: NX_DEVICERALTKEYMASK)
        updateKeyState(pressed: isPressed, eventTime: eventTime)
      }
    case .rightControl:
      if type == .flagsChanged && keyCode == 62 {
        let isPressed = modifierPressed(
          keyCode, flags, family: .maskControl,
          own: NX_DEVICERCTLKEYMASK, other: NX_DEVICELCTLKEYMASK)
        updateKeyState(pressed: isPressed, eventTime: eventTime)
      }
    case .leftControl:
      if type == .flagsChanged && keyCode == 59 {
        let isPressed = modifierPressed(
          keyCode, flags, family: .maskControl,
          own: NX_DEVICELCTLKEYMASK, other: NX_DEVICERCTLKEYMASK)
        updateKeyState(pressed: isPressed, eventTime: eventTime)
      }
    case .rightCmd:
      if type == .flagsChanged && keyCode == 54 {
        let isPressed = modifierPressed(
          keyCode, flags, family: .maskCommand,
          own: NX_DEVICERCMDKEYMASK, other: NX_DEVICELCMDKEYMASK)
        updateKeyState(pressed: isPressed, eventTime: eventTime)
      }
    case .leftCmd:
      if type == .flagsChanged && keyCode == 55 {
        let isPressed = modifierPressed(
          keyCode, flags, family: .maskCommand,
          own: NX_DEVICELCMDKEYMASK, other: NX_DEVICERCMDKEYMASK)
        updateKeyState(pressed: isPressed, eventTime: eventTime)
      }
    case .fn:
      if type == .flagsChanged && keyCode == 63 {
        let isPressed = flags.contains(.maskSecondaryFn)
        updateKeyState(pressed: isPressed, eventTime: eventTime)
      }
    case .fKey(let targetCode), .custom(let targetCode):
      if keyCode == targetCode {
        if type == .keyDown {
          updateKeyState(pressed: true, eventTime: eventTime)
        } else if type == .keyUp {
          updateKeyState(pressed: false, eventTime: eventTime)
        }
      }
    }
  }

  private func modifierPressed(
    _ code: CGKeyCode, _ flags: CGEventFlags, family: CGEventFlags, own: Int32, other: Int32
  ) -> Bool {
    guard flags.contains(family) else { return false }
    // Aggregate flags stay set while either side is down. Prefer the event's
    // side-specific state; query the individual key for events that omit it.
    if flags.rawValue & UInt64(own | other) != 0 {
      return flags.rawValue & UInt64(own) != 0
    }
    return readKeyState(code)
  }

  /// Hotkey thread.
  func updateKeyState(pressed: Bool, eventTime: TimeInterval) {
    let now = ProcessInfo.processInfo.systemUptime
    let wasPhysicallyDown = physicalKeyDown
    // Physical state is tracked in both modes: chord detection asks whether the shortcut
    // is held, and only the toggle branch below reads the press edge.
    physicalKeyDown = pressed
    updateSecondaryTap()
    // The latch lives for one hold. Read it before the release clears it.
    let chorded = chordLatched
    if !pressed { chordLatched = false }

    if mode == "toggle" {
      let pressEdge = pressed && !wasPhysicallyDown
      guard pressEdge else { return }
      // Both toggle transitions fire on a press edge, so the 80ms debounce applies to both.
      guard (now - lastStateChangeTime) > 0.08 else { return }  // 80ms debounce
      if pressed && !isKeyDown {
        isKeyDown = true
        lastStateChangeTime = now
        pressSerial &+= 1
        notify { $0.onKeyDown?() }
      } else if pressed && isKeyDown {
        isKeyDown = false
        lastStateChangeTime = now
        pressSerial &+= 1
        notify { $0.onKeyUp?(eventTime) }
      }
    } else {
      // Push-to-Talk (Hold): debounce only the press edge. A release must never be
      // swallowed - dropping it would leave isKeyDown stuck true (mic stuck recording)
      // after a press+release faster than the debounce window.
      if pressed && !isKeyDown {
        guard (now - lastStateChangeTime) > 0.08 else { return }  // 80ms debounce
        isKeyDown = true
        lastStateChangeTime = now
        pressSerial &+= 1
        notify { $0.onKeyDown?() }
      } else if !pressed && isKeyDown {
        isKeyDown = false
        lastStateChangeTime = now
        // The chord already abandoned this hold's capture; running the pipeline on its
        // release would finish a turn the user never dictated (audit F10).
        guard !chorded else { return }
        notify { $0.onKeyUp?(eventTime) }
      }
    }
  }

  /// Main thread. A refused start or an external completion must reset toggle intent, not
  /// physical state. It applies to the press main last heard about: one that landed since then
  /// was already read as the start or the finish it was meant to be.
  func resetToggle() {
    guard mode == "toggle" else { return }
    let serial = deliveredSerial
    perform { [self] in
      if pressSerial == serial { isKeyDown = false }
    }
  }

  /// Main thread. No callback runs after this returns. The taps come down on their own thread.
  func stop() {
    if runLoop != nil {
      perform { [self] in
        primaryTap?.invalidate()
        secondaryTap?.invalidate()
        primaryTap = nil
        secondaryTap = nil
        CFRunLoopStop(CFRunLoopGetCurrent())
      }
    }
    stopped = true
    runLoop = nil
  }
}
