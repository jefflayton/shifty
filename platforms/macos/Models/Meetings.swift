import Foundation

/// Microsoft Teams, as auto-switch sees it: a call is on while Teams has
/// the microphone, and what Teams shows (its windows' titles, the pages
/// inside them) and the Calendar event at the time name the meeting, so a
/// project's keyword in one says which project the meeting is for.
enum Meetings {
  /// New Teams, then classic. Their helper processes' ids start with these.
  static let teams = ["com.microsoft.teams2", "com.microsoft.teams"]

  /// Whether `bundle` is Teams or one of its helpers.
  static func isTeams(_ bundle: String?) -> Bool {
    guard let bundle else { return false }
    return teams.contains { bundle == $0 || bundle.hasPrefix($0 + ".") }
  }

  /// Whether a process at `path` is part of Teams, for audio that names no
  /// bundle.
  static func isTeams(path: String) -> Bool {
    path.contains("/Microsoft Teams.app/") || path.contains("/Microsoft Teams classic.app/")
  }

  /// Parts of a Teams title that are Teams' own, not a meeting's or a
  /// chat's name: its sections and views. Lowercased.
  static let teamsParts: Set<String> = [
    "activity", "chat", "chats", "teams", "calendar", "calls", "call", "files", "apps", "onedrive",
    "communities", "copilot", "people", "meeting", "meetings", "meeting chat", "meet",
    "compact view", "meeting compact view", "compact meeting view", "meeting view",
    "meeting controls", "call controls", "new chat", "home", "search", "settings",
  ]

  /// What a Teams title calls the meeting or chat: its parts ("a | b")
  /// without Teams' own, which are its name, its sections and views, your
  /// email address and the organization named just before it, and a
  /// call's clock. "Shifty sync | Microsoft Teams" reads "Shifty sync",
  /// "Chat | Bo Lee | Ace | jeff@ace.com | Microsoft Teams" reads "Bo Lee";
  /// nil if nothing's left.
  static func name(fromTitle title: String) -> String? {
    var parts = title.components(separatedBy: "|")
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    // Your address, and the organization ahead of it.
    if let at = parts.firstIndex(where: isEmail) {
      parts.remove(at: at)
      if at > 1 { parts.remove(at: at - 1) }
    }
    parts = parts.filter { part in
      let lower = part.lowercased()
      return !part.isEmpty && !lower.hasPrefix("microsoft teams") && !teamsParts.contains(lower)
        && !isEmail(part) && !isClock(part)
    }
    return parts.isEmpty ? nil : parts.joined(separator: " | ")
  }

  private static func isEmail(_ part: String) -> Bool {
    part.contains("@") && part.contains(".") && !part.contains(" ")
  }

  /// A call's running time, like "12:04" or "1:02:33".
  static func isClock(_ part: String) -> Bool {
    let pieces = part.split(separator: ":", omittingEmptySubsequences: false)
    return (2...3).contains(pieces.count)
      && pieces.allSatisfy { !$0.isEmpty && $0.count <= 2 && $0.allSatisfy(\.isNumber) }
  }

  /// Who a call is with, when Teams says it's a call: "Call with Bo Lee"
  /// reads "Bo Lee". Nil for anything else.
  static func callee(_ name: String) -> String? {
    for prefix in ["call with ", "calling "] where name.lowercased().hasPrefix(prefix) {
      let rest = name.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
      return rest.isEmpty ? nil : rest
    }
    return nil
  }

  /// What a call is logged as. `scheduled` is the Calendar event going on
  /// when the call began, if any; it names a meeting outright. `texts` is
  /// what Teams showed, in the order to look in (see `ordered`); the first
  /// that names something wins. A call Teams says is a call ("Call with
  /// Bo Lee"), or anything Teams names while Calendar (`calendarChecked`)
  /// has no event for it, is "Call with" whoever Teams named. Nil if
  /// nothing names it, for `AutoSwitchModel.untitled`.
  static func label(scheduled: String?, texts: [String], calendarChecked: Bool) -> String? {
    if let scheduled = scheduled?.trimmingCharacters(in: .whitespacesAndNewlines),
      !scheduled.isEmpty
    {
      return scheduled
    }
    let names = texts.compactMap(name(fromTitle:))
    if let callee = names.lazy.compactMap(callee).first { return "Call with " + callee }
    guard let name = names.first else { return nil }
    return calendarChecked ? "Call with " + name : name
  }

  /// A Calendar event, as far as naming a call goes.
  struct Event: Equatable {
    var title: String
    var start: Date
    var end: Date
    var allDay = false
    /// You said you won't go.
    var declined = false
    /// Its invite carries a Teams link.
    var teams = false
  }

  /// How early you might join a meeting.
  static let early: TimeInterval = 15 * 60

  /// The event a call that began `at` is for: one going on then, or
  /// starting within `early`, not all day and not declined. One with a
  /// Teams link wins, then the one starting nearest the call.
  static func scheduled(_ events: [Event], at start: Date) -> Event? {
    events
      .filter {
        !$0.allDay && !$0.declined && !$0.title.isEmpty
          && $0.start.addingTimeInterval(-early) <= start && start < $0.end
      }
      .min { a, b in
        if a.teams != b.teams { return a.teams }
        return abs(a.start.timeIntervalSince(start)) < abs(b.start.timeIntervalSince(start))
      }
  }

  /// Teams' window titles in the order to look for a keyword in: windows
  /// that weren't open before the call (the meeting's own, most likely)
  /// first, then the rest, like the main window showing a chat.
  static func ordered(_ titles: [String], before: Set<String>) -> [String] {
    ordered(titles) { before.contains($0) }
  }

  /// `items` with the ones `wasOpen` says were there before the call last.
  static func ordered<T>(_ items: [T], wasOpen: (T) -> Bool) -> [T] {
    items.filter { !wasOpen($0) } + items.filter(wasOpen)
  }
}
