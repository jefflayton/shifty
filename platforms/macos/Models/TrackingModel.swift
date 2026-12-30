import Foundation
import Observation

/// The running timer, for the menu bar: what it's for, and picking a
/// project to track. The TUI and CLI start and stop the same timer.
@Observable final class TrackingModel: ProjectNames {
  /// The running entry, if any.
  private(set) var running: ShiftStore.Entry?
  private(set) var projects: [ShiftStore.Project] = []
  private(set) var workspaces: [ShiftStore.Workspace] = []
  private(set) var organizations: [ShiftStore.Organization] = []
  /// The meeting the running entry is part of, by its first entry: the
  /// running meeting's, or the one work runs over as a layer.
  private(set) var call: ShiftStore.Entry?
  /// Open tickets, last worked on first.
  private(set) var tickets: [ShiftStore.Ticket] = []
  /// The last few completed tickets, newest first, to reopen.
  private(set) var doneTickets: [ShiftStore.Ticket] = []
  /// Why the last ticket you set or completed didn't take, for the menu.
  private(set) var ticketError: String?
  /// Today's focus so far: time on tickets, switches, the longest stretch.
  private(set) var today = ShiftStore.FocusDay()

  @ObservationIgnored let store: ShiftStore
  /// Whether work picked now goes over the running meeting as a layer: a
  /// call is on and layering is turned on. Set by auto-switch, which sees
  /// the call.
  @ObservationIgnored var layersOn: () -> Bool = { false }
  /// Runs after a change here: starting a timer ends a break, which the
  /// shift needs to pick up.
  @ObservationIgnored var didChange: (() -> Void)?
  /// Runs after you set a ticket by hand: auto-switch then leaves the
  /// ticket in view alone until you move to another.
  @ObservationIgnored var didSetTicket: (() -> Void)?

  init(store: ShiftStore) {
    self.store = store
  }

  func reload(now: Date = Date()) {
    do {
      let sheet = try store.timesheet(DateInterval(start: now, duration: 1))
      let fresh = sheet.entries.first { $0.end == nil }
      if fresh != running { running = fresh }
      if sheet.projects != projects { projects = sheet.projects }
      if sheet.workspaces != workspaces { workspaces = sheet.workspaces }
      if sheet.organizations != organizations { organizations = sheet.organizations }
      let first = try callEntry(of: fresh, in: sheet, now: now)
      if first != call { call = first }
      let all = try store.tickets(done: Self.doneShown, now: now)
      let open = all.filter { !$0.isDone }
      if open != tickets { tickets = open }
      let done = all.filter(\.isDone)
      if done != doneTickets { doneTickets = done }
      refreshToday(now: now)
    } catch {
      log("tracking reload:", error)
    }
  }

  /// Works out today's focus again, as the running work adds to it.
  func refreshToday(now: Date = Date()) {
    let midnight = Calendar.current.startOfDay(for: now)
    guard let week = try? store.weekFocus(from: midnight, organization: nil, now: now),
      let fresh = week.days.first
    else { return }
    if fresh != today { today = fresh }
  }

  /// The first entry of the meeting `entry` is part of: in `sheet` when
  /// it's the running one, else looked up over the day before.
  private func callEntry(
    of entry: ShiftStore.Entry?, in sheet: ShiftStore.Timesheet, now: Date
  ) throws -> ShiftStore.Entry? {
    guard let entry, let id = entry.callId else { return nil }
    if let found = sheet.entries.first(where: { $0.id == id }) { return found }
    let day = DateInterval(start: entry.start.addingTimeInterval(-24 * 3600), end: max(now, entry.start))
    return try store.timesheet(day).entries.first { $0.id == id }
  }

  /// Stops the timer where a planned break (like a class) began, once one
  /// has, as Start Break does. `breaks` are the shift's, on the clock. Only
  /// writes when there's something to stop.
  func stopForBreaks(_ breaks: [(start: Date, end: Date)], now: Date = Date()) {
    guard let running,
      breaks.contains(where: { $0.start > running.start && $0.start <= now })
    else { return }
    do {
      if try store.stopForBreaks(now: now) {
        reload(now: now)
        didChange?()
      }
    } catch {
      log("stop for breaks:", error)
    }
  }

  func project(_ id: UUID) -> ShiftStore.Project? { projects.first { $0.id == id } }
  func rank(of project: UUID) -> Int? { projects.rank(of: project) }

  /// Whether time on `project` is personal: its organization has no shift.
  /// Unassigned time is work.
  func isPersonal(_ project: UUID?) -> Bool {
    guard let project, let org = self.project(project)?.organizationId else { return false }
    return organizations.first { $0.id == org }?.tracking == .auto
  }

  func workspaces(of project: UUID) -> [ShiftStore.Workspace] {
    workspaces.filter { $0.projectId == project }
  }

  /// `project / workspace`, `project`, or nil for unassigned time.
  func label(project: UUID?, workspace: UUID?) -> String? {
    guard let project else { return nil }
    let name = self.project(project)?.name ?? "Archived project"
    guard let workspace, let ws = workspaces.first(where: { $0.id == workspace }) else {
      return name
    }
    return "\(name) / \(ws.name)"
  }

  /// Tracks `project` (and `workspace`) from now on. A running timer with
  /// no project gets this one, time so far included; one for another
  /// project, or a meeting, stops, so its time stays where it was, and a
  /// new one starts.
  func choose(project: UUID?, workspace: UUID?, now: Date = Date()) {
    reload(now: now)
    // The meeting's own project while you work over it: back in the
    // meeting.
    if let call, running?.isLayered == true, project != nil, project == call.projectId {
      _ = rejoin(since: now, now: now)
      return
    }
    // Another project during a call you're working through: a layer over
    // the meeting, so it still shows as attended.
    if let call, let project, project != call.projectId, layersOn(), !call.isFocusMeeting {
      if running?.isLayered == true && runningTarget == ShiftStore.Target(project: project, workspace: workspace) {
        return
      }
      _ = layer(.init(project: project, workspace: workspace), since: now, now: now)
      return
    }
    if let running {
      // Picking a meeting's own project goes back to work on it.
      if running.projectId == project && running.workspaceId == workspace && !running.isMeeting {
        return
      }
      if running.projectId == nil {
        write {
          try store.editEntry(
            running.id, project: project, workspace: workspace, start: running.start, end: nil,
            note: running.note)
        }
        return
      }
    }
    write { try store.startEntry(project: project, workspace: workspace, now: now) }
  }

  /// The running entry's project, or nil if nothing runs or it has none.
  var runningTarget: ShiftStore.Target? {
    running?.projectId.map { ShiftStore.Target(project: $0, workspace: running?.workspaceId) }
  }

  /// Moves the running timer to `target` from `since` (clamped to after it
  /// started, and not past `now`): the running entry ends there and a new
  /// one starts, labeled with `ticket` if there is one. An unassigned timer
  /// gets the project instead, all of it, and the ticket if it has no
  /// label. Returns what puts it back, or nil if nothing changed.
  func switchTo(
    _ target: ShiftStore.Target, since: Date, ticket: String? = nil, now: Date = Date()
  ) -> (() -> Void)? {
    reload(now: now)
    guard let old = running, runningTarget != target else { return nil }
    if old.projectId == nil {
      let done: Void? = write {
        try store.editEntry(
          old.id, project: target.project, workspace: target.workspace, start: old.start,
          end: nil, note: old.note)
        if let ticket { try store.labelRunning(ticket: ticket, at: old.start, now: now) }
      }
      guard done != nil else { return nil }
      return { [weak self] in
        self?.write {
          try self?.store.editEntry(
            old.id, project: nil, workspace: nil, start: old.start, end: nil, note: old.note)
        }
      }
    }
    let at = min(now, max(since, old.start.addingTimeInterval(1)))
    guard
      let new = write({
        try store.startEntry(
          project: target.project, workspace: target.workspace, ticket: ticket, at: at)
      })
    else { return nil }
    return { [weak self] in
      self?.write {
        guard let self else { return }
        try self.store.deleteEntry(new)
        try self.store.editEntry(
          old.id, project: old.projectId, workspace: old.workspaceId, start: old.start, end: nil,
          note: old.note)
      }
    }
  }

  /// Starts a timer for `target` from `since` (not past `now`) when none
  /// runs, labeled with `ticket` if there is one. Returns what takes it
  /// back, or nil if one was running.
  func start(
    _ target: ShiftStore.Target, since: Date, ticket: String? = nil, now: Date = Date()
  ) -> (() -> Void)? {
    reload(now: now)
    guard running == nil,
      let new = write({
        try store.startEntry(
          project: target.project, workspace: target.workspace, ticket: ticket,
          at: min(since, now))
      })
    else { return nil }
    return { [weak self] in self?.write { try self?.store.deleteEntry(new) } }
  }

  /// Labels the running work with `ticket` from `since` (clamped to after
  /// it started, and not past `now`), as when you moved to that ticket's
  /// Rex tab or session: it splits there, so the time before keeps its
  /// label. A typed label and a meeting's title stay. Returns whether the
  /// label changed.
  @discardableResult
  func label(ticket: String, since: Date, now: Date = Date()) -> Bool {
    reload(now: now)
    guard let old = running, !old.isMeeting, old.ticket != ticket else { return false }
    let at = min(now, max(since, old.start))
    guard let changed = write({ try store.labelRunning(ticket: ticket, at: at, now: now) }) else {
      return false
    }
    return changed
  }

  /// How many completed tickets the menu offers to reopen.
  static let doneShown = 5

  /// The ticket labeling the running work, if one is: its label still
  /// reads as the ticket that filled it.
  var runningTicket: String? {
    guard let running, !running.isMeeting, let ticket = running.ticket,
      running.note == ticket
    else { return nil }
    return ticket
  }

  /// The open ticket `number`, with its time, if it's on the list.
  func ticket(_ number: String) -> ShiftStore.Ticket? {
    tickets.first { $0.number == number }
  }

  /// Sets the ticket you're on, typed in the menu bar: it labels the work
  /// from now, over a typed label too. With nothing running it starts
  /// tracking; a ticket whose prefix is linked to a project switches the
  /// timer to that project. False, with `ticketError` set, if it didn't
  /// take.
  @discardableResult
  func setTicket(_ raw: String, now: Date = Date()) -> Bool {
    let number = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    guard !number.isEmpty else { return false }
    guard number.count <= 32, !number.contains(where: \.isWhitespace) else {
      ticketError = "A ticket is one word, like ABC-123."
      return false
    }
    reload(now: now)
    if running?.isMeeting == true {
      ticketError = "Tickets label work, so set this one after the meeting."
      return false
    }
    // The project its prefix is linked to, else the timer's own.
    let place = try? store.place(dir: nil, app: nil, title: number, tickets: true)
    let target = place?.via == .ticket ? place?.target : nil
    let done: UUID? = write { try store.setTicket(number, target: target, at: now, now: now) }
    ticketError = done == nil ? "Couldn't set \(number)." : nil
    if done != nil { didSetTicket?() }
    return done != nil
  }

  /// Completes `number`: the running work it labels loses the label from
  /// now, and it leaves the list.
  func completeTicket(_ number: String, now: Date = Date()) {
    let done: Void? = write { try store.completeTicket(number, at: now, now: now) }
    ticketError = done == nil ? "Couldn't complete \(number)." : nil
  }

  /// Opens a completed ticket again, without labeling anything.
  func reopenTicket(_ number: String, now: Date = Date()) {
    write { try store.reopenTicket(number, now: now) }
  }

  func clearTicketError() { ticketError = nil }

  /// Logs a meeting titled `title` for `target` from `since`, when the
  /// call began (clamped to after the running entry started, and not past
  /// `now`): the running entry ends there, even if it's for the same
  /// project, and the meeting runs from then. An unassigned timer gets the
  /// project for its time so far. A meeting logged since `since`, for this
  /// call, moves to `target` instead. Returns what puts it back, or nil if
  /// nothing changed: a meeting for `target` already runs.
  func startMeeting(
    _ target: ShiftStore.Target?, title: String, since: Date, now: Date = Date()
  ) -> (() -> Void)? {
    reload(now: now)
    let old = running
    if let old, old.isMeeting, runningTarget == target { return nil }
    // A meeting logged for this call moves, whole, rather than splitting.
    if let old, old.isMeeting, old.start >= since, let target {
      let done: Void? = write {
        try store.editEntry(
          old.id, project: target.project, workspace: target.workspace, start: old.start,
          end: nil, note: title)
      }
      guard done != nil else { return nil }
      return { [weak self] in
        self?.write {
          try self?.store.editEntry(
            old.id, project: old.projectId, workspace: old.workspaceId, start: old.start,
            end: nil, note: old.note)
        }
      }
    }
    let at = old.map { min(now, max(since, $0.start.addingTimeInterval(1))) } ?? min(since, now)
    guard
      let new = write({ () throws -> UUID in
        if let old, old.projectId == nil, let target {
          try store.editEntry(
            old.id, project: target.project, workspace: target.workspace, start: old.start,
            end: nil, note: old.note)
        }
        return try store.startMeeting(
          project: target?.project, workspace: target?.workspace, title: title, at: at)
      })
    else { return nil }
    return { [weak self] in
      self?.write {
        guard let self else { return }
        try self.store.deleteEntry(new)
        guard let old else { return }
        try self.store.editEntry(
          old.id, project: old.projectId, workspace: old.workspaceId, start: old.start, end: nil,
          note: old.note)
      }
    }
  }

  /// Ends the running meeting at `end` (clamped to after it started, and
  /// not past `now`) and, with `resume`, starts a timer for `back` from
  /// then: what ran before the call. Returns what puts it back, or nil if
  /// no meeting runs.
  func endMeeting(
    at end: Date, resume: Bool, back: ShiftStore.Target?, now: Date = Date()
  ) -> (() -> Void)? {
    reload(now: now)
    guard let meeting = running, meeting.isMeeting else { return nil }
    let at = min(now, max(end, meeting.start.addingTimeInterval(1)))
    guard
      let new = write({ () throws -> UUID? in
        guard resume else {
          try store.stopEntry(now: at)
          return nil
        }
        return try store.startEntry(project: back?.project, workspace: back?.workspace, now: at)
      })
    else { return nil }
    return { [weak self] in
      self?.write {
        guard let self else { return }
        if let new { try self.store.deleteEntry(new) }
        try self.store.editEntry(
          meeting.id, project: meeting.projectId, workspace: meeting.workspaceId,
          start: meeting.start, end: nil, note: meeting.note)
      }
    }
  }

  /// Works on `target` from `since` (clamped to after the running entry
  /// started, and not past `now`) as a layer over the running call: the
  /// meeting, or the work already over it, ends there. Returns what puts
  /// it back, or nil if nothing changed: no call, or one that needs your
  /// attention.
  func layer(_ target: ShiftStore.Target, since: Date, now: Date = Date()) -> (() -> Void)? {
    reload(now: now)
    guard let old = running, let call, !call.isFocusMeeting, runningTarget != target || old.isMeeting
    else { return nil }
    let at = min(now, max(since, old.start.addingTimeInterval(1)))
    guard
      let new = write({
        try store.startInMeeting(
          call.id, project: target.project, workspace: target.workspace, at: at)
      })
    else { return nil }
    return reopen(old, deleting: new)
  }

  /// Picks the running call back up from `since` (clamped as `layer`
  /// does): the work over it ends there, and the meeting runs again on its
  /// own project. Returns what puts it back, or nil if no work runs over a
  /// meeting.
  func rejoin(since: Date, now: Date = Date()) -> (() -> Void)? {
    reload(now: now)
    guard let old = running, old.isLayered, let call else { return nil }
    let at = min(now, max(since, old.start.addingTimeInterval(1)))
    guard
      let new = write({
        try store.startInMeeting(call.id, project: nil, workspace: nil, rejoin: true, at: at)
      })
    else { return nil }
    return reopen(old, deleting: new)
  }

  /// The call that work runs over ended at `end` (clamped as `layer`
  /// does): the work goes on from then as plain work on its project.
  /// Returns what puts it back, or nil if no work runs over a meeting.
  func leaveCall(at end: Date, now: Date = Date()) -> (() -> Void)? {
    reload(now: now)
    guard let old = running, old.isLayered else { return nil }
    let at = min(now, max(end, old.start.addingTimeInterval(1)))
    guard
      let new = write({
        try store.startEntry(
          project: old.projectId, workspace: old.workspaceId, note: old.note, now: at)
      })
    else { return nil }
    return reopen(old, deleting: new)
  }

  /// Marks the meeting `entry` is part of as needing your attention, or
  /// not. Meetings with its title later take it on.
  func setFocus(_ entry: ShiftStore.Entry, _ focus: Bool) {
    guard let id = entry.callId else { return }
    write { try store.setMeetingFocus(id, focus) }
  }

  /// What takes back starting `new` after `old`: `new` goes and `old`
  /// runs again.
  private func reopen(_ old: ShiftStore.Entry, deleting new: UUID) -> () -> Void {
    return { [weak self] in
      self?.write {
        guard let self else { return }
        try self.store.deleteEntry(new)
        try self.store.editEntry(
          old.id, project: old.projectId, workspace: old.workspaceId, start: old.start, end: nil,
          note: old.note)
      }
    }
  }

  /// Retitles the running meeting, once its title is known.
  func retitleMeeting(_ title: String, now: Date = Date()) {
    reload(now: now)
    guard let meeting = running, meeting.isMeeting, meeting.note != title else { return }
    write {
      try store.editEntry(
        meeting.id, project: meeting.projectId, workspace: meeting.workspaceId,
        start: meeting.start, end: nil, note: title)
    }
  }

  func stop(now: Date = Date()) {
    write { try store.stopEntry(now: now) }
  }

  /// Creates a project, or returns the one that already has that name.
  func createProject(named name: String) -> UUID? {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return nil }
    if let existing = projects.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
      return existing.id
    }
    return write { try store.createProject(name: name) }
  }

  @discardableResult
  private func write<T>(_ body: () throws -> T) -> T? {
    defer {
      reload()
      didChange?()
    }
    do {
      return try body()
    } catch {
      log("tracking:", error)
      return nil
    }
  }
}
