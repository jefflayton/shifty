import AppKit
import ApplicationServices
import CoreAudio

/// Watches for a Microsoft Teams call and tells `AutoSwitchModel` when
/// it's on, what it's called and which project it's for. A call is on
/// while a Teams process takes sound from a microphone, which Core Audio
/// says without any permission. Its name comes from the Calendar event
/// going on when it began, if you let Shifty read Calendar, else from what
/// Teams shows: its windows' titles and, since new Teams often titles them
/// just "Microsoft Teams", the titles and headings of the pages inside
/// them. Which project comes from a keyword in any of these, even with
/// Teams behind other windows; reading Teams needs the Accessibility
/// permission auto-switch already asks for. Without it, a call is seen but
/// names no project, so it goes on the running timer's. A call lasts until
/// Teams has let go of the microphone for `grace`, in case muting or
/// changing devices lets go of it for a moment.
@MainActor
final class MeetingWatcher {
  private let store: ShiftStore
  private let model: AutoSwitchModel
  /// Teams' windows at the last look, and the ones open when the call
  /// began.
  private var windows: [AXUIElement] = []
  private var before: [AXUIElement] = []
  private var inCall = false
  /// When Teams last had the microphone.
  private var heard: Date?
  static let grace: TimeInterval = 60
  /// When the call began, and the Calendar event then: looked up then,
  /// and again each `calendarEvery` while there's none, for a meeting
  /// joined early. `checked` once Calendar could be read.
  private var callStart: Date?
  private var scheduled: String?
  private var calendarChecked = false
  private var calendarLooked: Date?
  static let calendarEvery: TimeInterval = 60
  /// What the pages inside Teams' windows showed at the last look, and
  /// when: walking them is slow, so it's done each `contentEvery`, or
  /// when the windows change, and not once Calendar has named the call.
  private var content: [String] = []
  private var contentLooked: Date?
  private var contentWindows = 0
  static let contentEvery: TimeInterval = 15
  /// What was last logged, so a call's are logged once, to check what
  /// Teams puts in them.
  private var logged: [String] = []

  init(store: ShiftStore, model: AutoSwitchModel) {
    self.store = store
    self.model = model
  }

  /// Looks again, now.
  func check(now: Date = Date()) {
    let prefs = model.preferences
    guard prefs.autoSwitch, prefs.meetingSwitch,
      let teams = NSWorkspace.shared.runningApplications.first(where: {
        Meetings.teams.contains($0.bundleIdentifier ?? "")
      })
    else {
      windows = []
      return endCall(now: now)
    }
    let current = Self.windows(teams)
    if Self.teamsHasMicrophone() { heard = now }
    let calling = heard.map { now.timeIntervalSince($0) < Self.grace } ?? false
    if calling && !inCall {
      before = windows
      callStart = now
    }
    inCall = calling
    windows = current
    guard calling else { return endCall(now: now) }

    // The call's own windows first.
    let ordered = Meetings.ordered(current) { window in before.contains { CFEqual($0, window) } }
    lookInCalendar(now: now, enabled: prefs.meetingCalendar)
    lookInside(ordered, now: now)
    let titles = ordered.compactMap(Self.title)
    let texts = titles + content
    let shown = (scheduled.map { [$0] } ?? []) + texts
    if shown != logged {
      log("meeting: calendar:", scheduled ?? "-", "Teams windows:", titles, "inside:", content)
      logged = shown
    }
    // For the Meetings page: what a keyword could match in this call.
    if !shown.isEmpty, shown != model.callTitles { model.callTitles = shown }
    var seen = AutoSwitchModel.MeetingSeen(
      title: Meetings.label(scheduled: scheduled, texts: texts, calendarChecked: calendarChecked),
      target: nil)
    for text in shown {
      let place: ShiftStore.Place
      do {
        place = try store.place(dir: nil, app: nil, title: text)
      } catch {
        log("meeting place:", error)
        break
      }
      guard place.via == .keyword, let target = place.target else { continue }
      seen.target = target
      break
    }
    model.observeMeeting(seen, now: now)
  }

  /// No call, or no longer: forget this one's and tell the model.
  private func endCall(now: Date) {
    inCall = false
    callStart = nil
    scheduled = nil
    calendarChecked = false
    calendarLooked = nil
    content = []
    contentLooked = nil
    contentWindows = 0
    let ended = heard
    heard = nil
    model.observeMeeting(nil, ended: ended, now: now)
  }

  /// Finds the Calendar event the call is for, unless it has one already
  /// or looked a moment ago.
  private func lookInCalendar(now: Date, enabled: Bool) {
    guard enabled else {
      scheduled = nil
      calendarChecked = false
      return
    }
    guard scheduled == nil, let callStart,
      calendarLooked.map({ now.timeIntervalSince($0) >= Self.calendarEvery }) ?? true
    else { return }
    calendarLooked = now
    guard let events = CalendarLookup.shared.events(around: callStart) else {
      calendarChecked = false
      return
    }
    calendarChecked = true
    scheduled = Meetings.scheduled(events, at: callStart)?.title
  }

  /// Reads the pages inside Teams' windows, unless it did a moment ago and
  /// no window has come or gone since. The first few windows only, the
  /// call's first.
  private func lookInside(_ windows: [AXUIElement], now: Date) {
    guard scheduled == nil else { return }
    let stale = contentLooked.map { now.timeIntervalSince($0) >= Self.contentEvery } ?? true
    guard stale || windows.count != contentWindows else { return }
    contentLooked = now
    contentWindows = windows.count
    var texts: [String] = []
    for window in windows.prefix(2) {
      for text in Self.contentTexts(window) where !texts.contains(text) { texts.append(text) }
    }
    content = texts
  }

  /// The app's windows, front to back, if Shifty may read them.
  static func windows(_ app: NSRunningApplication) -> [AXUIElement] {
    guard FocusWatcher.canReadWindows else { return [] }
    let element = AXUIElementCreateApplication(app.processIdentifier)
    // A busy Teams mustn't hold up the menu bar.
    AXUIElementSetMessagingTimeout(element, 0.25)
    var value: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
      let windows = value as? [AXUIElement]
    else { return [] }
    return windows
  }

  /// A window's title, if it has one.
  static func title(_ window: AXUIElement) -> String? {
    var title: CFTypeRef?
    guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title) == .success,
      let text = title as? String, !text.isEmpty
    else { return nil }
    return text
  }

  /// The titles of the web pages in a window and of the headings on them,
  /// where Teams names the meeting or call when the window's own title
  /// doesn't. Looks at `limit` elements at most, nearest the top first.
  static func contentTexts(_ window: AXUIElement, limit: Int = 400) -> [String] {
    let names =
      [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXChildrenAttribute]
      as CFArray
    var texts: [String] = []
    var queue = [window]
    var next = 0
    while next < queue.count, next < limit {
      let element = queue[next]
      next += 1
      AXUIElementSetMessagingTimeout(element, 0.25)
      var values: CFArray?
      guard
        AXUIElementCopyMultipleAttributeValues(
          element, names, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
        let list = values as? [Any], list.count == 4
      else { continue }
      let role = list[0] as? String
      let children = list[3] as? [AXUIElement] ?? []
      if role == "AXWebArea" || role == "AXHeading" {
        var found = [list[1] as? String, list[2] as? String].compactMap { $0 }
        // A heading's words are often its text's, not its own.
        if role == "AXHeading", found.allSatisfy(\.isEmpty), let first = children.first {
          found = [value(first)].compactMap { $0 }
        }
        for text in found {
          let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
          if !text.isEmpty, !texts.contains(text) { texts.append(text) }
        }
      }
      if queue.count < limit * 4 {
        queue.append(contentsOf: children)
      }
    }
    return texts
  }

  private static func value(_ element: AXUIElement) -> String? {
    AXUIElementSetMessagingTimeout(element, 0.25)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success
    else { return nil }
    return value as? String
  }

  // MARK: The microphone

  /// Whether a Teams process (the app or a helper) is taking sound from a
  /// microphone, from Core Audio's list of processes using audio.
  static func teamsHasMicrophone() -> Bool {
    for process in audioProcesses() where uint32(process, kAudioProcessPropertyIsRunningInput) == 1 {
      if Meetings.isTeams(string(process, kAudioProcessPropertyBundleID)) { return true }
      if let pid = pid(process), let path = FocusWatcher.executablePath(pid),
        Meetings.isTeams(path: path)
      {
        return true
      }
    }
    return false
  }

  private static func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
  }

  private static func audioProcesses() -> [AudioObjectID] {
    var address = property(kAudioHardwarePropertyProcessObjectList)
    let system = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else {
      return []
    }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else {
      return []
    }
    return ids
  }

  private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector)
    -> UInt32?
  {
    var address = property(selector)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else {
      return nil
    }
    return value
  }

  private static func pid(_ object: AudioObjectID) -> Int32? {
    var address = property(kAudioProcessPropertyPID)
    var value: pid_t = 0
    var size = UInt32(MemoryLayout<pid_t>.size)
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
      value > 0
    else { return nil }
    return value
  }

  private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector)
    -> String?
  {
    var address = property(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
      let value
    else { return nil }
    return value.takeRetainedValue() as String
  }
}
