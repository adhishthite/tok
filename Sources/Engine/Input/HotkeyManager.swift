// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation
import IOKit.hidsystem

// Tap and key state live on the hotkey thread. Main owns the run loop handle and callbacks.
final class HotkeyManager {
  enum KeyBinding {
    case rightOption, leftOption, rightControl, leftControl, rightCmd, leftCmd, fn
    case fKey(CGKeyCode)
    case custom(CGKeyCode)
    var code: CGKeyCode {
      switch self {
      case .rightOption: 61
      case .leftOption: 58
      case .rightControl: 62
      case .leftControl: 59
      case .rightCmd: 54
      case .leftCmd: 55
      case .fn: 63
      case .fKey(let code), .custom(let code): code
      }
    }
    static func from(string: String) -> KeyBinding {
      let key = string.lowercased()
      switch key {
      case "right_option", "right_alt", "roption": return .rightOption
      case "left_option", "left_alt", "loption": return .leftOption
      case "right_control", "right_ctrl", "rctrl": return .rightControl
      case "left_control", "left_ctrl", "lctrl": return .leftControl
      case "right_cmd", "right_command", "rcmd": return .rightCmd
      case "left_cmd", "left_command", "lcmd": return .leftCmd
      case "fn", "globe": return .fn
      default:
        let functionKeys: [CGKeyCode] = [0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A]
        if let index = functionKeys.indices.first(where: { "f\($0 + 13)" == key }) {
          return .fKey(functionKeys[index])
        }
        return UInt16(string).map(KeyBinding.custom) ?? .fn
      }
    }
    var name: String {
      switch self {
      case .rightOption: return "Right Option (⌥ Right)"
      case .leftOption: return "Left Option (⌥ Left)"
      case .rightControl: return "Right Control (⌃ Right)"
      case .leftControl: return "Left Control (⌃ Left)"
      case .rightCmd: return "Right Command (⌘ Right)"
      case .leftCmd: return "Left Command (⌘ Left)"
      case .fn: return "Fn / Globe (🌐)"
      case .fKey(let code): return "F-Key (keyCode: \(code))"
      case .custom(let code): return "Custom Key (keyCode: \(code))"
      }
    }
  }

  let binding: KeyBinding
  let mode: String
  private var isKeyDown = false
  private(set) var isPhysicallyHeld = false
  var lastStateChangeTime: CFAbsoluteTime = 0
  // A reset from main must never undo a newer physical press.
  private var pressSerial: UInt64 = 0
  private var primaryTap: HotkeyTap?
  private var secondaryTap: HotkeyTap?
  private var turnActive = false
  private var secondaryEnabled = false

  private var runLoop: CFRunLoop?
  private var stopped = false
  private var deliveredSerial: UInt64 = 0
  var makeTap: (CGEventMask, @escaping (CGEventType, CGEvent) -> Void) -> HotkeyTap? =
    SystemHotkeyTap.init
  var deliver: (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }
  var onKeyDown: (() -> Void)?
  var onKeyUp: ((TimeInterval) -> Void)?
  var onChord: (() -> Void)?
  var onCancelKey: (() -> Void)?
  var readKeyState: (CGKeyCode) -> Bool = { CGEventSource.keyState(.combinedSessionState, key: $0) }

  init(binding: KeyBinding, mode: String) {
    self.binding = binding
    self.mode = mode
    switch binding {
    case .fKey, .custom: detectsChords = false
    default: detectsChords = true
    }
  }
  let detectsChords: Bool
  private var chordLatched = false
  static let escapeKeyCode: CGKeyCode = 53
  private static func bit(_ type: CGEventType) -> CGEventMask {
    CGEventMask(1) << CGEventMask(type.rawValue)
  }
  var eventMask: CGEventMask {
    detectsChords ? Self.bit(.flagsChanged) : Self.bit(.keyDown) | Self.bit(.keyUp)
  }
  var secondaryEventMask: CGEventMask? { detectsChords ? Self.bit(.keyDown) : nil }

  func start() -> Bool {
    guard runLoop == nil, !stopped else { return false }
    let ready = DispatchSemaphore(value: 0)
    let thread = Thread { [self] in
      guard installTaps() else {
        ready.signal()
        return
      }
      var context = CFRunLoopSourceContext()
      let keepAlive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context)
      CFRunLoopAddSource(CFRunLoopGetCurrent(), keepAlive, .commonModes)
      runLoop = CFRunLoopGetCurrent()
      ready.signal()
      CFRunLoopRun()
    }
    thread.name = "com.adhishthite.tok.hotkey"
    thread.qualityOfService = .userInteractive
    thread.start()
    ready.wait()
    return runLoop != nil
  }
  private func installTaps() -> Bool {
    let handler = { [unowned self] in self.handleCGEvent(type: $0, event: $1) }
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
  private func perform(_ action: @escaping () -> Void) {
    guard let runLoop else {
      if !stopped { action() }
      return
    }
    CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, action)
    CFRunLoopWakeUp(runLoop)
  }
  func setTurnActive(_ active: Bool) {
    perform { [self] in
      turnActive = active
      updateSecondaryTap()
    }
  }
  private func updateSecondaryTap() {
    // Chords can arrive before main confirms the turn.
    let wanted = turnActive || isPhysicallyHeld
    guard let secondaryTap, wanted != secondaryEnabled else { return }
    secondaryEnabled = wanted
    secondaryTap.setEnabled(wanted)
  }
  private func notify(_ callback: @escaping (HotkeyManager) -> Void) {
    let serial = pressSerial
    deliver { [self] in
      guard !stopped else { return }
      deliveredSerial = serial
      callback(self)
    }
  }

  func handleCGEvent(type: CGEventType, event: CGEvent) {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      primaryTap?.setEnabled(true)
      if secondaryEnabled { secondaryTap?.setEnabled(true) }
      return
    }
    guard event.getIntegerValueField(.eventSourceUserData) != TextInjector.syntheticEventMarker
    else { return }
    let eventTime = Double(event.timestamp) / 1_000_000_000
    let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
    let flags = event.flags
    if type == .keyDown, keyCode == Self.escapeKeyCode {
      if isPhysicallyHeld { chordLatched = true }
      if mode == "toggle" { isKeyDown = false }
      notify { $0.onCancelKey?() }
      return
    }
    if type == .keyDown, detectsChords, isPhysicallyHeld, keyCode != binding.code {
      guard !chordLatched else { return }
      chordLatched = true
      notify { $0.onChord?() }
      return
    }
    guard keyCode == binding.code else { return }
    if !detectsChords {
      guard type == .keyDown || type == .keyUp else { return }
      return updateKeyState(pressed: type == .keyDown, eventTime: eventTime)
    }
    guard type == .flagsChanged else { return }
    func side(_ family: CGEventFlags, _ own: Int32, _ other: Int32) -> Bool {
      guard flags.contains(family) else { return false }
      if flags.rawValue & UInt64(own | other) == 0 { return readKeyState(keyCode) }
      return flags.rawValue & UInt64(own) != 0
    }
    let pressed: Bool
    switch binding {
    case .rightOption: pressed = side(.maskAlternate, NX_DEVICERALTKEYMASK, NX_DEVICELALTKEYMASK)
    case .leftOption: pressed = side(.maskAlternate, NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK)
    case .rightControl: pressed = side(.maskControl, NX_DEVICERCTLKEYMASK, NX_DEVICELCTLKEYMASK)
    case .leftControl: pressed = side(.maskControl, NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK)
    case .rightCmd: pressed = side(.maskCommand, NX_DEVICERCMDKEYMASK, NX_DEVICELCMDKEYMASK)
    case .leftCmd: pressed = side(.maskCommand, NX_DEVICELCMDKEYMASK, NX_DEVICERCMDKEYMASK)
    case .fn: pressed = flags.contains(.maskSecondaryFn)
    case .fKey, .custom: return
    }
    updateKeyState(pressed: pressed, eventTime: eventTime)
  }

  func updateKeyState(pressed: Bool, eventTime: TimeInterval) {
    let wasHeld = isPhysicallyHeld
    isPhysicallyHeld = pressed
    updateSecondaryTap()
    let chorded = chordLatched
    if !pressed { chordLatched = false }
    // Debounce presses only. A fast release must still stop the microphone.
    let toggle = mode == "toggle"
    guard toggle ? pressed && !wasHeld : pressed != isKeyDown else { return }
    let now = ProcessInfo.processInfo.systemUptime
    if pressed {
      guard now - lastStateChangeTime > 0.08 else { return }
      pressSerial &+= 1
    }
    lastStateChangeTime = now
    isKeyDown.toggle()
    if isKeyDown {
      notify { $0.onKeyDown?() }
    } else if toggle || !chorded {
      notify { $0.onKeyUp?(eventTime) }
    }
  }
  func resetToggle() {
    guard mode == "toggle" else { return }
    let serial = deliveredSerial
    perform { [self] in
      if pressSerial == serial { isKeyDown = false }
    }
  }

  func stop() {
    if runLoop != nil {
      perform { [self] in
        primaryTap?.invalidate()
        secondaryTap?.invalidate()
        CFRunLoopStop(CFRunLoopGetCurrent())
        primaryTap = nil
        secondaryTap = nil
      }
    }
    stopped = true
    runLoop = nil
  }
}

public enum ShortcutSupport {
  public static func keyCode(for name: String) -> UInt16 {
    HotkeyManager.KeyBinding.from(string: name).code
  }
}

protocol HotkeyTap: AnyObject {
  func setEnabled(_ enabled: Bool)
  func invalidate()
}

/// A session event tap on the run loop of the thread that creates it. Starts disabled.
/// Invalidate it on that thread before releasing it: the tap holds an unretained pointer here.
final class SystemHotkeyTap: HotkeyTap {
  private let handler: (CGEventType, CGEvent) -> Void
  private var port: CFMachPort?
  private var source: CFRunLoopSource?
  init?(mask: CGEventMask, handler: @escaping (CGEventType, CGEvent) -> Void) {
    self.handler = handler
    guard
      let port = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
        eventsOfInterest: mask,
        callback: { _, type, event, context in
          if let context {
            Unmanaged<SystemHotkeyTap>.fromOpaque(context).takeUnretainedValue()
              .handler(type, event)
          }
          return Unmanaged.passUnretained(event)
        },
        userInfo: Unmanaged.passUnretained(self).toOpaque())
    else { return nil }
    self.port = port
    CGEvent.tapEnable(tap: port, enable: false)
    source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
  }
  func setEnabled(_ enabled: Bool) {
    guard let port else { return }
    CGEvent.tapEnable(tap: port, enable: enabled)
  }
  func invalidate() {
    setEnabled(false)
    if let port { CFMachPortInvalidate(port) }
    if let source { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes) }
    source = nil
    port = nil
  }
}
