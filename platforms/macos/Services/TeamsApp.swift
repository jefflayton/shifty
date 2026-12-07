import AppKit
import ApplicationServices

/// Sets your Teams status the way you would: Teams' own commands, like
/// /away, typed into its search box. Needs Accessibility access, the same
/// as reading editor windows. Brings Teams forward for a moment, then goes
/// back to the app you were in.
///
/// It types only once Accessibility says Teams' search box has focus, and
/// checks again before pressing Return, so a command can't be sent as a
/// chat message.
@MainActor
enum TeamsApp {
  enum Failure: LocalizedError {
    case noAccess, notRunning, noSearchBox

    var errorDescription: String? {
      switch self {
      case .noAccess: "Shifty needs Accessibility access to use Teams."
      case .notRunning: "Teams isn't open."
      case .noSearchBox: "Couldn't find Teams' search box."
      }
    }
  }

  /// Runs Teams' status `command`, like "/away".
  static func run(_ command: String) async throws {
    guard AXIsProcessTrusted() else { throw Failure.noAccess }
    guard
      let teams = NSWorkspace.shared.runningApplications.first(where: {
        Meetings.teams.contains($0.bundleIdentifier ?? "")
      })
    else { throw Failure.notRunning }

    let before = NSWorkspace.shared.frontmostApplication
    defer {
      // Back to where you were.
      if let before, before.processIdentifier != teams.processIdentifier {
        _ = before.activate(options: [])
      }
    }

    teams.activate()
    for _ in 0..<20 where NSWorkspace.shared.frontmostApplication != teams {
      try await pause(0.1)
    }
    guard NSWorkspace.shared.frontmostApplication == teams else { throw Failure.notRunning }

    // ⌘E: Go to Search.
    press(Key.e, flags: .maskCommand)
    let element = AXUIElementCreateApplication(teams.processIdentifier)
    AXUIElementSetMessagingTimeout(element, 0.5)
    var found = false
    for _ in 0..<15 {
      try await pause(0.1)
      if isSearchFocused(element) {
        found = true
        break
      }
    }
    guard found else { throw Failure.noSearchBox }

    // Anything already in the box would run with the command.
    press(Key.a, flags: .maskCommand)
    press(Key.delete)
    for character in command {
      type(character)
      try await pause(0.03)
    }
    // Teams lists the command under the box; Return runs it.
    try await pause(0.8)
    guard isSearchFocused(element) else {
      press(Key.escape)
      throw Failure.noSearchBox
    }
    press(Key.returnKey)
    try await pause(0.5)
    press(Key.escape)
  }

  private enum Key {
    static let a: CGKeyCode = 0
    static let e: CGKeyCode = 14
    static let returnKey: CGKeyCode = 36
    static let delete: CGKeyCode = 51
    static let escape: CGKeyCode = 53
  }

  private static func pause(_ seconds: Double) async throws {
    try await Task.sleep(for: .seconds(seconds))
  }

  private static func press(_ key: CGKeyCode, flags: CGEventFlags = []) {
    for down in [true, false] {
      let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
      event?.flags = flags
      event?.post(tap: .cghidEventTap)
    }
  }

  private static func type(_ character: Character) {
    let units = Array(String(character).utf16)
    for down in [true, false] {
      let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
      event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
      event?.post(tap: .cghidEventTap)
    }
  }

  /// Whether what has focus in Teams is its search box.
  private static func isSearchFocused(_ app: AXUIElement) -> Bool {
    guard let focused = attribute(app, kAXFocusedUIElementAttribute),
      CFGetTypeID(focused) == AXUIElementGetTypeID()
    else { return false }
    let element = focused as! AXUIElement
    func text(_ name: String) -> String? { attribute(element, name) as? String }
    return TeamsSearchField.matches(
      role: text(kAXRoleAttribute), subrole: text(kAXSubroleAttribute),
      texts: [
        text(kAXTitleAttribute), text(kAXDescriptionAttribute), text(kAXHelpAttribute),
        text("AXPlaceholderValue"), text("AXIdentifier"),
      ])
  }

  private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
      return nil
    }
    return value
  }
}
