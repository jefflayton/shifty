import Foundation
import Observation

/// The focus, for the menu bar: what you mean to work on, in one step. It
/// goes on the project where you are (you can pick another) and puts the
/// timer there, and time on that project gets its note as the timesheet
/// label. Setting one is optional; without it nothing changes. Time on
/// other projects under the detour cutoff is a detour; longer is off
/// focus, and Shifty asks whether you've switched. A meeting pauses it, and
/// after one Shifty offers to go back. The CLI sees the same focus
/// (`shifty focus`).
@Observable final class FocusModel {
  /// Something to ask about the focus, in a banner.
  struct Prompt: Equatable {
    enum Kind: Equatable {
      /// Away from the focus's project at least the detour cutoff.
      case drifted
      /// A meeting just ended, and the timer isn't on the focus's project.
      case afterMeeting
    }

    var kind: Kind
    var focus: ShiftStore.Focus
    /// When you went away, or the meeting ended.
    var since: Date
  }

  /// The focus, if one is set, and what it adds up to.
  private(set) var current: ShiftStore.FocusRow?
  /// Today's focus so far.
  private(set) var today = ShiftStore.FocusDay()
  /// Focuses to go back to in one click.
  private(set) var recent: [ShiftStore.Focus] = []
  private(set) var prompt: Prompt?
  /// Moves on every change made here, for views that read the store
  /// themselves, like the Focus page.
  private(set) var revision = 0

  @ObservationIgnored let store: ShiftStore
  @ObservationIgnored let tracking: TrackingModel
  @ObservationIgnored let preferences: Preferences
  @ObservationIgnored let calendar: Calendar
  /// Runs when the prompt changes, for the banner.
  @ObservationIgnored var promptChanged: (() -> Void)?
  /// Runs after a change here, for the timesheet's Focus page.
  @ObservationIgnored var didChange: (() -> Void)?
  /// The project linked to where you are (your repo), if any.
  @ObservationIgnored var here: () -> ShiftStore.Target? = { nil }
  /// Whether you're on shift and not on a break, so a timer can start.
  @ObservationIgnored var onShift: () -> Bool = { false }
  /// The stretch away you said to leave be, by when it began.
  @ObservationIgnored private var keptSince: Date?
  /// When the last meeting ended, while its offer to go back stands.
  @ObservationIgnored private var meetingEnded: Date?
  @ObservationIgnored private var wasMeeting = false
  @ObservationIgnored private var loaded: Date?

  /// How often the counts are read again while nothing changes.
  static let refresh: TimeInterval = 15

  init(
    store: ShiftStore, tracking: TrackingModel, preferences: Preferences,
    calendar: Calendar = .current
  ) {
    self.store = store
    self.tracking = tracking
    self.preferences = preferences
    self.calendar = calendar
  }

  var isSet: Bool { current != nil }

  /// Reads the focus, today's sum, and what you could go back to.
  func reload(now: Date = Date()) {
    loaded = now
    do {
      let row = try store.currentFocus(now: now)
      if row != current {
        current = row
        revision += 1
      }
      let day = try store.focusDay(dayRange(now), now: now)
      if day != today { today = day }
      let back = try store.recentFocuses(limit: 3)
      if back != recent { recent = back }
    } catch {
      log("focus reload:", error)
    }
    check(now: now)
  }

  /// Called every few seconds: reads again now and then, and sees whether
  /// there's something to ask.
  func tick(now: Date = Date()) {
    if loaded.map({ now.timeIntervalSince($0) >= Self.refresh }) ?? true {
      reload(now: now)
    } else {
      check(now: now)
    }
  }

  /// Ends the focus where a break began after it was set, as switched,
  /// like Start Break does. `breaks` are the shift's, on the clock. Only
  /// writes when there's one to end.
  func endForBreaks(_ breaks: [(start: Date, end: Date)], now: Date = Date()) {
    guard let current,
      breaks.contains(where: { $0.start > current.focus.start && $0.start <= now })
    else { return }
    write(now) { try store.stopForBreaks(now: now) }
  }

  /// Sets the focus to `note`, on `project`; nil for where you are (see
  /// `suggestedProject`). One you had ends as switched. The timer goes to
  /// its project, and its time there is labeled with the note.
  func set(_ note: String, project: UUID?? = nil, now: Date = Date()) {
    let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !note.isEmpty else { return }
    let project = project ?? suggestedProject
    write(now) { _ = try store.startFocus(note: note, project: project, now: now) }
    track(project, now: now)
  }

  /// Puts the timer on the focus's project, so setting a focus is the one
  /// step: a timer on another project moves there, and with none running
  /// one starts while you're on shift. During a call the meeting decides,
  /// so nothing moves.
  private func track(_ project: UUID?, now: Date) {
    guard let project, tracking.call == nil else { return }
    if let running = tracking.running {
      guard !running.isMeeting, running.projectId != project else { return }
    } else if !onShift() {
      return
    }
    let place = here()
    tracking.choose(
      project: project, workspace: place?.project == project ? place?.workspace : nil, now: now)
    reload(now: now)
  }

  /// Sets an old focus again.
  func resume(_ focus: ShiftStore.Focus, now: Date = Date()) {
    set(focus.note, project: .some(focus.projectId), now: now)
  }

  /// Ends the focus as `outcome`, now or at `at` (not before it was set).
  func end(_ outcome: ShiftStore.Focus.Outcome, at: Date? = nil, now: Date = Date()) {
    let at = min(now, at ?? now)
    write(now) { _ = try store.endFocus(outcome, at: at) }
  }

  /// Forgets the focus, as if it was never set.
  func discard(now: Date = Date()) {
    guard let current else { return }
    write(now) { try store.deleteFocus(current.focus.id, now: now) }
  }

  /// Changes a focus's note, project, and how it ended (nil keeps it).
  func edit(
    _ focus: ShiftStore.Focus, note: String, project: UUID?,
    outcome: ShiftStore.Focus.Outcome? = nil, now: Date = Date()
  ) {
    let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !note.isEmpty else { return }
    write(now) {
      try store.editFocus(focus.id, note: note, project: project, outcome: outcome, now: now)
    }
  }

  /// Moves a focus's start and, for one that ended, its end (nil for one
  /// still going). False, with nothing changed, if it would end before it
  /// starts, start later than now, or run into another focus.
  @discardableResult
  func setTimes(_ focus: ShiftStore.Focus, start: Date, end: Date?, now: Date = Date()) -> Bool {
    var saved = false
    write(now) {
      try store.setFocusTimes(focus.id, start: start, end: end, now: now)
      saved = true
    }
    return saved
  }

  func delete(_ focus: ShiftStore.Focus, now: Date = Date()) {
    write(now) { try store.deleteFocus(focus.id, now: now) }
  }

  // MARK: Prompts

  /// Drifted: it's still the focus, leave it be until you're back on it.
  func keep() {
    if let prompt, prompt.kind == .drifted { keptSince = prompt.since }
    meetingEnded = nil
    show(nil)
  }

  /// Drifted: you finished it before you went away, or moved on then.
  func endFromPrompt(_ outcome: ShiftStore.Focus.Outcome, now: Date = Date()) {
    let at = prompt?.kind == .drifted ? prompt?.since : nil
    meetingEnded = nil
    show(nil)
    end(outcome, at: at, now: now)
  }

  /// After a meeting: track the focus's project again.
  func goBack(now: Date = Date()) {
    meetingEnded = nil
    show(nil)
    guard let focus = current?.focus else { return }
    tracking.choose(project: focus.projectId, workspace: nil, now: now)
    reload(now: now)
  }

  /// Sees whether there's something to ask, from what was last read.
  private func check(now: Date) {
    let running = tracking.running
    // In a call, work over it included: the meeting hasn't ended yet.
    let meeting = running?.callId != nil
    if wasMeeting && !meeting { meetingEnded = now }
    if meeting { meetingEnded = nil }
    wasMeeting = meeting
    show(
      Self.prompt(
        current, running: running, meetingEnded: meetingEnded, keptSince: keptSince,
        cutoff: preferences.focusDetour, nudge: preferences.focusNudge,
        backAfterMeeting: preferences.focusBackAfterMeeting, now: now))
  }

  /// What to ask, if anything. After a meeting, while the timer isn't on
  /// the focus's project, offer to go back, for as long as a detour lasts.
  /// Away from it longer than a detour, ask whether you've switched, unless
  /// you said to leave this stretch be.
  static func prompt(
    _ row: ShiftStore.FocusRow?, running: ShiftStore.Entry?, meetingEnded: Date?,
    keptSince: Date?, cutoff: TimeInterval, nudge: Bool, backAfterMeeting: Bool, now: Date
  ) -> Prompt? {
    guard let row else { return nil }
    let focus = row.focus
    let onFocus = focus.projectId == nil || running?.projectId == focus.projectId
    if backAfterMeeting, let ended = meetingEnded, focus.projectId != nil, !onFocus,
      !(running?.isMeeting ?? false), now.timeIntervalSince(ended) < cutoff
    {
      return Prompt(kind: .afterMeeting, focus: focus, since: ended)
    }
    // Only a timer running on another project is drifting; a stopped timer isn't.
    if nudge, let running, !running.isMeeting, !onFocus,
      let away = row.stats.awayStart, away != keptSince,
      now.timeIntervalSince(away) >= cutoff
    {
      return Prompt(kind: .drifted, focus: focus, since: away)
    }
    return nil
  }

  private func show(_ new: Prompt?) {
    guard new != prompt else { return }
    prompt = new
    promptChanged?()
  }

  // MARK: Reading

  /// The project a new focus goes on unless you pick one: the one linked
  /// to where you are, else the timer's.
  var suggestedProject: UUID? { here()?.project ?? runningProject }

  /// The project the timer's on, unless it's a meeting.
  var runningProject: UUID? {
    guard let running = tracking.running, !running.isMeeting else { return nil }
    return running.projectId
  }

  /// A day's focus, for the Focus page.
  func day(_ day: Date, now: Date = Date()) -> ShiftStore.FocusDay {
    do {
      return try store.focusDay(dayRange(day), now: now)
    } catch {
      log("focus day:", error)
      return ShiftStore.FocusDay()
    }
  }

  private func dayRange(_ date: Date) -> DateInterval {
    let start = calendar.startOfDay(for: date)
    return DateInterval(start: start, end: calendar.date(byAdding: .day, value: 1, to: start)!)
  }

  private func write(_ now: Date, _ body: () throws -> Void) {
    do {
      try body()
    } catch {
      log("focus:", error)
    }
    keptSince = nil
    revision += 1
    reload(now: now)
    didChange?()
  }
}

extension ShiftStore.FocusDay.Sum {
  /// "4h 10m of 5h on focus · 2 detours · 1h in meetings · 1 done", or nil
  /// with no focus set.
  var line: String? {
    guard focuses > 0 else { return nil }
    let s = stats
    var parts = [
      "\(TimesheetFormat.duration(TimeInterval(s.onSecs))) of \(TimesheetFormat.duration(TimeInterval(s.focusSecs))) on focus"
    ]
    if s.detours > 0 { parts.append("\(s.detours) \(s.detours == 1 ? "detour" : "detours")") }
    if s.offSecs > 0 { parts.append("\(TimesheetFormat.duration(TimeInterval(s.offSecs))) off focus") }
    if s.meetingSecs > 0 {
      parts.append("\(TimesheetFormat.duration(TimeInterval(s.meetingSecs))) in meetings")
    }
    if done > 0 { parts.append("\(done) done") }
    if switched > 0 { parts.append("\(switched) switched") }
    return parts.joined(separator: " · ")
  }
}

extension ShiftStore.FocusStats {
  /// "1h 20m on it · 1 detour · 15m off focus": since the focus was set.
  var line: String {
    var parts = ["\(TimesheetFormat.duration(TimeInterval(onSecs))) on it"]
    if detours > 0 { parts.append("\(detours) \(detours == 1 ? "detour" : "detours")") }
    if offSecs > 0 { parts.append("\(TimesheetFormat.duration(TimeInterval(offSecs))) off focus") }
    if meetingSecs > 0 {
      parts.append("\(TimesheetFormat.duration(TimeInterval(meetingSecs))) in meetings")
    }
    return parts.joined(separator: " · ")
  }
}
