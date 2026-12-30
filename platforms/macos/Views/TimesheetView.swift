import AppKit
import SwiftUI

/// The main window: the week at a glance as a strip of day bars, then its
/// shifts and entries by day, editable in place, with totals by project and
/// client. A project's color carries through all three. Days you don't work
/// stay out of the way unless there's time on them.
struct TimesheetView: View {
  @Bindable var model: TimesheetModel
  /// The week's totals, in the inspector.
  @AppStorage("timesheet.showsTotals") private var showsTotals = true
  /// The rows have the keyboard: arrows move the selection, Delete deletes.
  @FocusState private var rowsFocused: Bool

  var body: some View {
    TimelineView(.periodic(from: .now, by: 30)) { context in
      let now = context.date
      ScrollViewReader { proxy in
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            WeekStrip(model: model, now: now) { day in
              withAnimation(.snappy) {
                model.expand(day)
                proxy.scrollTo(day, anchor: .top)
              }
            }
            .padding(.bottom, 6)
            if let error = model.error {
              Label(error, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.callout)
            }
            ForEach(model.visibleDays, id: \.self) { day in
              DaySection(
                model: model, day: day, now: now, isFocused: rowsFocused,
                focus: { rowsFocused = true }
              )
              .id(day)
            }
          }
          .padding(20)
          // A click on nothing in particular clears the selection.
          .background {
            Color.clear
              .contentShape(Rectangle())
              .onTapGesture {
                model.selection = nil
                rowsFocused = true
              }
          }
        }
        .focusable()
        .focused($rowsFocused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
          switch direction {
          case .up: model.moveSelection(by: -1, now: now)
          case .down: model.moveSelection(by: 1, now: now)
          default: return
          }
          if let selection = model.selection {
            withAnimation(.snappy) { proxy.scrollTo(selection, anchor: nil) }
          }
        }
        .onDeleteCommand { model.deleteSelection(now: now) }
        .onCopyCommand {
          guard let selection = model.selection, let text = model.text(of: selection, now: now)
          else { return [] }
          return [NSItemProvider(object: text as NSString)]
        }
        .onKeyPress(.return) {
          guard let selection = model.selection else { return .ignored }
          model.editRequest = selection
          return .handled
        }
        .onKeyPress(.escape) {
          guard model.selection != nil else { return .ignored }
          model.selection = nil
          return .handled
        }
      }
      .navigationTitle(WeekTitle.range(model.week))
      .navigationSubtitle(subtitle(now: now))
      .toolbar { toolbar(now: now) }
      .inspector(isPresented: $showsTotals) {
        WeekTotals(model: model, now: now)
          .inspectorColumnWidth(min: 220, ideal: 260, max: 360)
      }
      // Running work adds to today's focus as the minutes go by, and the
      // figures follow the organization shown.
      .task(id: "\(Int(now.timeIntervalSince1970) / 60) \(model.organizationFilter?.uuidString ?? "all")") {
        model.refreshFocus(now: now)
      }
    }
  }

  /// Week paging like Calendar's, the days you work, and the totals.
  @ToolbarContentBuilder private func toolbar(now: Date) -> some ToolbarContent {
    ToolbarItem(placement: .primaryAction) {
      ControlGroup {
        Button(action: model.previousWeek) {
          Label("Previous Week", systemImage: "chevron.left")
        }
        .keyboardShortcut(.leftArrow, modifiers: .command)
        .help("Previous week (⌘←)")
        Button("Today") { model.showWeek(containing: now) }
        .keyboardShortcut("t", modifiers: .command)
        .help("Go to this week (⌘T)")
        Button(action: model.nextWeek) {
          Label("Next Week", systemImage: "chevron.right")
        }
        .keyboardShortcut(.rightArrow, modifiers: .command)
        .help("Next week (⌘→)")
      }
    }
    ToolbarItem(placement: .primaryAction) {
      AddMenu(model: model, day: addDay(now: now), now: now) { item in
        model.selection = item
        rowsFocused = true
      }
    }
    ToolbarItem(placement: .primaryAction) {
      OrganizationFilter(model: model)
    }
    ToolbarItem(placement: .primaryAction) {
      WorkDaysMenu(model: model)
    }
    ToolbarItem(placement: .primaryAction) {
      Button {
        showsTotals.toggle()
      } label: {
        Label("Totals", systemImage: "sidebar.trailing")
      }
      .keyboardShortcut("i", modifiers: [.command, .option])
      .help(showsTotals ? "Hide the week's totals (⌥⌘I)" : "Show the week's totals (⌥⌘I)")
    }
  }
}

extension TimesheetView {
  /// "6h 30m tracked", with personal time apart: it's never worked.
  fileprivate func subtitle(now: Date) -> String {
    let personal = model.personal(now: now)
    let tracked = "\(TimesheetFormat.duration(model.total(now: now))) tracked"
    guard personal > 0 else { return tracked }
    if model.hidesShifts { return "\(TimesheetFormat.duration(personal)) personal" }
    return "\(tracked), \(TimesheetFormat.duration(personal)) personal"
  }

  /// Where the toolbar's + adds: the selected row's day, else today if
  /// it's this week, else the first day shown.
  fileprivate func addDay(now: Date) -> Date {
    if let selection = model.selection, let day = model.day(of: selection) { return day }
    if model.week.contains(now) { return model.calendar.startOfDay(for: now) }
    return model.visibleDays.first ?? model.week.start
  }
}

enum WeekTitle {
  /// "Oct 26 – Nov 1".
  static func range(_ week: DateInterval) -> String {
    let last = week.end.addingTimeInterval(-1)
    return "\(week.start.formatted(.dateTime.month(.abbreviated).day())) – "
      + last.formatted(.dateTime.month(.abbreviated).day())
  }
}

/// Whose time the timesheet shows: every organization's, or one. Shows only
/// with more than one.
struct OrganizationFilter: View {
  @Bindable var model: TimesheetModel

  var body: some View {
    let orgs = model.sheet.organizations
    if orgs.count > 1 {
      // A menu like the days menu beside it, so the toolbar gives it the
      // same button and padding; a menu-style Picker draws it cramped.
      Menu {
        Picker("Organization", selection: $model.organizationFilter) {
          Text("All Organizations").tag(UUID?.none)
          Divider()
          ForEach(orgs) { org in
            Text(org.isPersonal ? "\(org.name) (personal)" : org.name).tag(UUID?.some(org.id))
          }
        }
        .pickerStyle(.inline)
        .labelsHidden()
      } label: {
        Label(model.filteredOrganization?.name ?? "All Organizations", systemImage: "building.2")
          // The toolbar shows only icons unless told otherwise, and the
          // name is what says whose time this is.
          .labelStyle(.titleAndIcon)
      }
      .help("Show one organization's time, or all of it")
    }
  }
}

/// Which days the timesheet shows. A day off with time on it shows anyway.
struct WorkDaysMenu: View {
  let model: TimesheetModel

  var body: some View {
    if let preferences = model.preferences {
      let hidden = model.hiddenDays
      Menu {
        Section("Days You Work") {
          ForEach(model.days, id: \.self) { day in
            let iso = Preferences.isoWeekday(day, calendar: model.calendar)
            Toggle(
              day.formatted(.dateTime.weekday(.wide)),
              isOn: Binding(
                get: { preferences.workDays.contains(iso) },
                set: { on in
                  if on { preferences.workDays.insert(iso) } else { preferences.workDays.remove(iso) }
                }))
          }
        }
      } label: {
        Label(
          hidden.isEmpty
            ? "All Days"
            : "\(hidden.count) Day\(hidden.count == 1 ? "" : "s") Hidden",
          systemImage: hidden.isEmpty ? "calendar" : "calendar.badge.minus")
      }
      .help("Choose the days you work; the others are hidden when they have no time")
    }
  }
}

/// The week at a glance: a bar per day, stacked by project, inside an
/// outline of the time on shift, on a shared scale with a faint line at a
/// full day. Clicking a day jumps to it.
struct WeekStrip: View {
  let model: TimesheetModel
  let now: Date
  let select: (Date) -> Void

  static let barHeight: CGFloat = 72
  /// The scale tops out at a full day unless a day runs longer.
  static let fullDay: TimeInterval = 8 * 60 * 60

  var body: some View {
    let days = model.visibleDays
    let scale = max(
      Self.fullDay,
      days.map { max(model.total(on: $0, now: now), model.worked(on: $0, now: now)) }.max() ?? 0)
    VStack(alignment: .trailing, spacing: 4) {
      HStack(alignment: .bottom, spacing: 6) {
        ForEach(days, id: \.self) { day in
          DayColumn(model: model, day: day, now: now, scale: scale) { select(day) }
        }
      }
      .background(alignment: .top) {
        // The full-day line, at the height a full day reaches: below the
        // column's 6pt top padding and the bar frame's 2pt of headroom.
        Rectangle()
          .fill(.quaternary)
          .frame(height: 1)
          .padding(.top, 6 + 2 + Self.barHeight * (1 - Self.fullDay / scale))
          .allowsHitTesting(false)
      }
      if !model.hidesShifts {
        WeekLegend()
      }
    }
  }
}

/// What a day bar's parts mean: the outline is time on shift, the colors
/// time tracked to projects.
struct WeekLegend: View {
  var body: some View {
    HStack(spacing: 12) {
      HStack(spacing: 4) {
        RoundedRectangle(cornerRadius: 2, style: .continuous)
          .fill(.primary.opacity(0.12))
          .overlay(
            RoundedRectangle(cornerRadius: 2, style: .continuous)
              .strokeBorder(.primary.opacity(0.25), lineWidth: 1)
          )
          .frame(width: 8, height: 10)
        Text("On shift")
      }
      HStack(spacing: 4) {
        RoundedRectangle(cornerRadius: 2, style: .continuous)
          .fill(.secondary)
          .frame(width: 8, height: 10)
        Text("Tracked to projects")
      }
    }
    .font(.caption2)
    .foregroundStyle(.secondary)
    .help(
      "Gray outline: time on shift, breaks left out. Colors: time tracked to projects. "
        + "Gray showing above the colors is shift time not tracked to a project; "
        + "colors above the outline are time tracked off the clock.")
    .accessibilityElement(children: .combine)
  }
}

struct DayColumn: View {
  let model: TimesheetModel
  let day: Date
  let now: Date
  let scale: TimeInterval
  let action: () -> Void

  @State private var hovered = false

  var body: some View {
    let total = model.total(on: day, now: now)
    let isToday = Calendar.current.isDate(day, inSameDayAs: now)
    let isFuture = day > now

    Button(action: action) {
      VStack(spacing: 6) {
        bar(total: total)
          .frame(width: 36, height: WeekStrip.barHeight + 2, alignment: .bottom)
        VStack(spacing: 1) {
          Text(day.formatted(.dateTime.weekday(.abbreviated)))
            .font(.callout.weight(isToday ? .semibold : .regular))
            .foregroundStyle(isToday ? Color.accentColor : isFuture ? .secondary : .primary)
          Text(total > 0 ? TimesheetFormat.duration(total) : " ")
            .font(.system(.caption, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
      }
      .padding(.top, 6)
      .padding(.bottom, 4)
      .frame(maxWidth: .infinity)
      .contentShape(Rectangle())
      .background(
        hovered ? AnyShapeStyle(.quinary) : AnyShapeStyle(.clear),
        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .help(summary(total: total) + "\nClick to show \(day.formatted(.dateTime.weekday(.wide))).")
    .accessibilityLabel(day.formatted(.dateTime.weekday(.wide).month().day()))
    .accessibilityValue(summary(total: total))
  }

  /// The bar in words: time on shift (the outline), time tracked (the
  /// colors), and where the two part ways.
  private func summary(total: TimeInterval) -> String {
    let worked = model.worked(on: day, now: now)
    var lines: [String] = []
    if worked > 0 { lines.append("\(TimesheetFormat.duration(worked)) on shift (outline)") }
    lines.append("\(TimesheetFormat.duration(total)) tracked to projects (colors)")
    if worked > 0 {
      let untracked = model.shownShifts(on: day).reduce(0) { $0 + model.untracked($1, now: now) }
      let offClock = total - (worked - untracked)
      if untracked >= 60 { lines.append("\(TimesheetFormat.duration(untracked)) of the shift untracked") }
      if offClock >= 60 { lines.append("\(TimesheetFormat.duration(offClock)) tracked off the clock") }
    }
    return lines.joined(separator: "\n")
  }

  /// Segments bottom up, biggest project first and personal time last, in
  /// an outline as tall as the shift; an empty day is a stub. The stack is
  /// exactly as tall as the time tracked, so gray above it is shift time
  /// not tracked, and color above the outline is time tracked off the clock.
  @ViewBuilder private func bar(total: TimeInterval) -> some View {
    let worked = model.worked(on: day, now: now)
    if total <= 0 && worked <= 0 {
      Capsule().fill(.quaternary).frame(height: 3)
    } else {
      let all = model.totalsByProject(on: day, now: now)
      let isPersonal = { (row: (project: UUID?, seconds: TimeInterval)) in
        model.organizationOf(project: row.project)?.tracking == .auto
      }
      let rows = all.filter { !isPersonal($0) } + all.filter(isPersonal)
      // The shift, a lighter column the projects stack up inside.
      ZStack(alignment: .bottom) {
        if worked > 0 {
          RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(.primary.opacity(0.12))
            .overlay(
              RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(.primary.opacity(0.25), lineWidth: 1)
            )
            .frame(height: max(4, WeekStrip.barHeight * worked / scale))
            .help("\(TimesheetFormat.duration(worked)) on shift")
        }
        // Each segment takes exactly its share of the height; the gap
        // between segments comes out of the segment below it, not on top,
        // so the stack never grows past the time tracked.
        VStack(spacing: 0) {
          ForEach(Array(rows.reversed().enumerated()), id: \.offset) { i, row in
            let height = WeekStrip.barHeight * row.seconds / scale
            let gap: CGFloat = i == 0 ? 0 : 1.5
            Rectangle()
              .fill(ProjectColor.color(row.project, in: model))
              .frame(height: max(1, height - gap))
              .padding(.top, min(gap, max(0, height - 1)))
          }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        .padding(.horizontal, worked > 0 ? 4 : 0)
      }
    }
  }
}

struct DaySection: View {
  let model: TimesheetModel
  let day: Date
  let now: Date
  /// Whether the timesheet has the keyboard, for the selection's color.
  let isFocused: Bool
  let focus: () -> Void

  @State private var headerHovered = false

  var body: some View {
    let rows = model.rows(on: day)
    let shifts = model.shownShifts(on: day)
    let empty = rows.isEmpty && shifts.isEmpty
    let collapsed = model.isCollapsed(day)
    let (title, detail) = Self.title(day, now: now)
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        // Room for the chevron either way, so titles line up.
        Image(systemName: "chevron.right")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
          .rotationEffect(.degrees(collapsed ? 0 : 90))
          .frame(width: 12)
          .opacity(empty ? 0 : 1)
        Text(title)
          .font(.headline)
          .foregroundStyle(empty ? .secondary : .primary)
        Text(detail)
          .foregroundStyle(.secondary)
        if !model.isWorkDay(day) {
          Text("Day off")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(.quinary, in: Capsule())
        }
        Spacer()
        if empty {
          Text("No time")
            .foregroundStyle(.tertiary)
        } else {
          Text(TimesheetFormat.duration(model.total(on: day, now: now)))
            .font(.system(.body, design: .rounded).weight(.medium))
            .monospacedDigit()
            .help("Tracked to projects")
        }
        // The toolbar's + adds to the selected day; this one, on hover,
        // to any day.
        AddMenu(model: model, day: day, now: now) { item in
          model.selection = item
          focus()
        }
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
        .opacity(headerHovered ? 1 : 0)
      }
      .onHover { headerHovered = $0 }
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      // The header folds the day; Option-click folds or opens every day.
      // The + menu keeps its own clicks.
      .contentShape(Rectangle())
      .onTapGesture {
        guard !empty else { return }
        let all = NSEvent.modifierFlags.contains(.option)
        withAnimation(.snappy) { model.toggleCollapsed(day, all: all) }
      }
      .accessibilityElement(children: .contain)
      .accessibilityAddTraits(empty ? [] : .isButton)
      .accessibilityHint(empty ? "" : collapsed ? "Shows the day" : "Hides the day")
      .accessibilityAction {
        if !empty { withAnimation(.snappy) { model.toggleCollapsed(day) } }
      }
      .help(empty ? "" : collapsed ? "Show this day (Option-click: every day)" : "Hide this day (Option-click: every day)")

      if !empty, let figures = model.focus(on: day),
        let line = FocusFormat.line(figures, projectName: { model.label(project: $0, workspace: nil) })
      {
        Label(line, systemImage: "scope")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.tail)
          .padding(.leading, 24)
          .help(
            "Switches: moves between tickets or projects. Detours: away under 15 minutes and back. Meetings: ones that began between work. Longest: work on one thing with no switch, meeting, or gap over 5 minutes."
          )
      }

      if !empty && !collapsed {
        GroupedRows(minRowHeight: 38, rowInset: 4) {
          if !shifts.isEmpty {
            ShiftBlock(
              model: model, day: day, shifts: shifts, now: now, isFocused: isFocused, focus: focus)
          }
          ForEach(rows) { row in
            Group {
              switch row {
              case .entry(let entry):
                EntryRow(model: model, entry: entry, now: now)
              case .brk(let brk, let shift):
                BreakLine(
                  model: model, shift: shift, brk: brk, lunch: model.lunch(of: shift, now: now),
                  now: now)
              }
            }
            .selectableRow(model, row.id, isFocused: isFocused, focus: focus)
            .padding(.vertical, 2)
          }
        }
        .transition(.opacity)
      }
    }
  }

  /// ("Today", "Friday, Oct 30"), ("Yesterday", …), or ("Wednesday", "Oct 28").
  static func title(_ day: Date, now: Date, calendar: Calendar = .current) -> (String, String) {
    let full = day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
    if calendar.isDate(day, inSameDayAs: now) { return ("Today", full) }
    if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: y) {
      return ("Yesterday", full)
    }
    return (
      day.formatted(.dateTime.weekday(.wide)), day.formatted(.dateTime.month(.abbreviated).day())
    )
  }
}

/// The "+" on a day: an hour of project time, a meeting, a shift you forgot
/// to clock in for, or a break on the day's shift.
struct AddMenu: View {
  let model: TimesheetModel
  let day: Date
  let now: Date
  /// Selects what was added.
  let added: (TimesheetModel.Item) -> Void

  var body: some View {
    let name = day.formatted(.dateTime.weekday(.wide))
    Menu {
      Section(name) {
        Button("Add Time") {
          model.expand(day)
          if let id = model.addEntry(on: day, now: now) { added(.entry(id)) }
        }
        Button("Add Meeting") {
          model.expand(day)
          if let id = model.addMeeting(on: day, now: now) { added(.entry(id)) }
        }
        Button("Add Shift") {
          model.expand(day)
          if let id = model.addShift(on: day, now: now) { added(.shift(id)) }
        }
        .disabled(model.shiftSlot(on: day, now: now) == nil)
        Button("Add Break") {
          guard let shift = model.shifts(on: day).last else { return }
          model.expand(day)
          if let id = model.addBreak(to: shift, now: now) { added(.brk(id)) }
        }
        .disabled(model.shifts(on: day).isEmpty)
      }
    } label: {
      Label("Add", systemImage: "plus")
    }
    .menuIndicator(.hidden)
    .fixedSize()
    .help("Add time, a meeting, a shift, or a break on \(name)")
  }
}

struct EntryRow: View {
  let model: TimesheetModel
  let entry: ShiftStore.Entry
  let now: Date

  @State private var note = ""
  @State private var hovered = false
  @FocusState private var noteFocused: Bool
  /// Typing a ticket that isn't on the list, from the right-click menu.
  @State private var askingTicket = false
  @State private var typedTicket = ""

  var body: some View {
    let times = model.times(of: entry)
    let invalid = times.end.map { !TimesheetModel.isValid(start: times.start, end: $0) } ?? false
    let running = entry.end == nil

    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 10) {
        Capsule()
          .fill(ProjectColor.color(entry.projectId, in: model))
          .frame(width: 4, height: 22)
          .frame(width: 16)

        HStack(spacing: 4) {
          TimeField(
            "Start", times.start, focusRequested: model.editRequest == .entry(entry.id),
            onFocused: { model.editRequest = nil }, set: { model.setStart(entry, to: $0) })
          Text("–").foregroundStyle(.secondary)
          if let end = times.end {
            TimeField("End", end, set: { model.setEnd(entry, to: $0) })
          } else {
            RunningLabel()
          }
        }
        // A running entry's "now" is narrower than a time; keep the columns.
        .frame(minWidth: 146, alignment: .leading)

        Text(TimesheetFormat.duration((times.end ?? now).timeIntervalSince(times.start)))
          .font(.system(.body, design: .rounded))
          .monospacedDigit()
          .foregroundStyle(invalid ? .red : running ? .primary : .secondary)
          .frame(width: 62, alignment: .trailing)

        ProjectPicker(model: model, entry: entry)
          .frame(width: 140, alignment: .leading)

        if entry.isMeeting {
          Image(systemName: "video")
            .foregroundStyle(.secondary)
            .help(
              entry.isFocusMeeting
                ? "A focus meeting: its note is its title, and nothing layers over it"
                : "A meeting: its note is its title")
        } else if entry.isLayered {
          Image(systemName: "square.3.layers.3d.down.right")
            .foregroundStyle(.secondary)
            .help(
              "Worked on during \(model.meetingTitle(of: entry) ?? "a meeting"), which still counts as attended. This time counts here, once."
            )
        }

        // The prompt shows where you're pointing, not on every row.
        TextField(
          entry.isMeeting ? "Title" : "Note", text: $note,
          prompt: hovered || noteFocused
            ? Text(entry.isMeeting ? "Meeting title" : "Add a note") : Text(""))
          .textFieldStyle(.plain)
          .focused($noteFocused)
          .onSubmit { model.setNote(entry, to: note) }

        if running {
          Button { model.stop(entry) } label: {
            Label("Stop", systemImage: "stop.fill")
          }
          .controlSize(.small)
          .help("Stop this timer now")
        }

        Button { model.delete(entry) } label: {
          Image(systemName: "trash")
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help("Delete this time")
        .opacity(hovered ? 1 : 0)
        .accessibilityHidden(!hovered)
      }
      if invalid {
        Text("Times must be in order and at most 16 hours apart. This isn't saved yet.")
          .font(.caption)
          .foregroundStyle(.red)
          .padding(.leading, 26)
      }
    }
    .padding(.vertical, invalid ? 6 : 0)
    .contentShape(Rectangle())
    .onHover { hovered = $0 }
    .contextMenu {
      if running { Button("Stop") { model.stop(entry) } }
      Button("Copy") { copy(model.text(of: .entry(entry.id), now: now)) }
      Button(entry.isMeeting ? "Not a Meeting" : "Mark as Meeting") {
        model.setMeeting(entry, !entry.isMeeting)
      }
      if entry.isMeeting {
        Toggle(
          "Focus Meeting",
          isOn: Binding(
            get: { entry.isFocusMeeting }, set: { model.setMeetingFocus(entry, $0) }))
      } else {
        EntryTicketMenu(model: model, entry: entry) { askingTicket = true }
      }
      Divider()
      Button("Delete", role: .destructive) { model.delete(entry) }
    }
    .alert("Ticket", isPresented: $askingTicket) {
      TextField("ABC-123", text: $typedTicket)
      Button("Set") {
        _ = model.setTicket(entry, typedTicket)
        typedTicket = ""
      }
      Button("Cancel", role: .cancel) { typedTicket = "" }
    } message: {
      Text("Label this time with a ticket.")
    }
    .onAppear { note = entry.note ?? "" }
    .onChange(of: entry.note) { _, new in
      if !noteFocused { note = new ?? "" }
    }
    .onChange(of: noteFocused) { _, focused in
      if !focused { model.setNote(entry, to: note) }
    }
  }
}

/// "now", with a dot that breathes while the timer runs.
struct RunningLabel: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var dim = false

  var body: some View {
    HStack(spacing: 5) {
      Circle()
        .fill(.green)
        .frame(width: 7, height: 7)
        .opacity(dim ? 0.35 : 1)
      Text("now")
    }
    .help("Running")
    .onAppear {
      guard !reduceMotion else { return }
      withAnimation(.easeInOut(duration: 1.2).repeatForever()) { dim = true }
    }
  }
}

/// Which project, and optionally workspace, an entry is for.
struct ProjectPicker: View {
  let model: TimesheetModel
  let entry: ShiftStore.Entry

  var body: some View {
    Menu {
      Button("No Project") { model.setProject(entry, project: nil, workspace: nil) }
      if !model.sheet.projects.isEmpty { Divider() }
      ForEach(ProjectGroup.of(model.sheet.projects, in: model.sheet.organizations)) { group in
        Section {
          ForEach(group.projects) { project in
            let workspaces = model.workspaces(of: project.id)
            if workspaces.isEmpty {
              Button(project.name) { model.setProject(entry, project: project.id, workspace: nil) }
            } else {
              Menu(project.name) {
                Button(project.name) {
                  model.setProject(entry, project: project.id, workspace: nil)
                }
                Divider()
                ForEach(workspaces) { ws in
                  Button(ws.name) { model.setProject(entry, project: project.id, workspace: ws.id) }
                }
              }
            }
          }
        } header: {
          if let title = group.title { Text(title) }
        }
      }
      Divider()
      Button("New Project…") {
        // Let the menu close first; a modal from inside it doesn't take keys.
        DispatchQueue.main.async {
          if let id = NewProjectPrompt.run(create: model.createProject(named:)) {
            model.setProject(entry, project: id, workspace: nil)
          }
        }
      }
    } label: {
      Text(model.label(project: entry.projectId, workspace: entry.workspaceId) ?? "No project")
        .lineLimit(1)
        .foregroundStyle(entry.projectId == nil ? .secondary : .primary)
    }
    .menuStyle(.borderlessButton)
    .fixedSize(horizontal: false, vertical: true)
  }
}

/// The sidebar: where the week's time went.
struct WeekTotals: View {
  let model: TimesheetModel
  let now: Date

  var body: some View {
    let total = model.total(now: now)
    ScrollView {
      VStack(alignment: .leading, spacing: 22) {
        // An organization with no shift has only personal time.
        let personalOnly = model.hidesShifts
        VStack(alignment: .leading, spacing: 0) {
          Text(personalOnly ? "Personal" : "Tracked")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
          Text(TimesheetFormat.duration(personalOnly ? model.personal(now: now) : total))
            .font(.system(size: 28, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .contentTransition(.numericText())
        }
        .accessibilityElement(children: .combine)

        let worked = model.worked(now: now)
        if let goal = model.weeklyGoal, !model.hidesShifts {
          TotalsList(title: "Weekly Goal") {
            ProgressView(value: min(worked, goal), total: goal)
              .tint(worked >= goal ? .green : .accentColor)
              .accessibilityLabel("Weekly goal")
            FigureRow(name: "Goal", seconds: goal)
            if worked >= goal {
              FigureRow(name: "Over goal", seconds: worked - goal)
            } else {
              FigureRow(name: "Left", seconds: goal - worked)
            }
          }
        }
        if worked > 0 {
          TotalsList(title: "Shifts") {
            FigureRow(name: "Worked", seconds: worked)
            let over = model.over(now: now)
            if over > 0 {
              FigureRow(name: "Over", seconds: over)
                .help("Time past each shift's length")
            }
            FigureRow(name: "Untracked", seconds: model.untracked(now: now))
              .help("Time on shift with no project entry")
          }
        }

        let byProject = model.totalsByProject(now: now)
        if !personalOnly {
          TotalsList(title: "Projects") {
            if byProject.isEmpty {
              Text("Time you add shows up here by project.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            ProjectTotals(model: model, rows: byProject, of: total)
          }
        }

        if !model.focus.tickets.isEmpty {
          TotalsList(title: "Tickets") {
            TicketTotals(model: model)
          }
        }

        let week = model.weekFocusTotals
        if week.workSecs >= 60 {
          TotalsList(title: "Focus") {
            FigureRow(name: "On tickets", seconds: TimeInterval(week.ticketSecs))
              .help("Work labeled with a ticket")
            CountRow(name: "Switches", count: week.switches)
              .help("Moves from one ticket or project to another")
            CountRow(name: "Detours", count: week.detours)
              .help("Away from a ticket or project under 15 minutes, then back")
            CountRow(name: "Meetings between work", count: week.meetings)
            FigureRow(name: "Longest stretch", seconds: TimeInterval(week.longestSecs))
              .help(
                "The longest time on one ticket or project, with no switch, meeting, or gap over 5 minutes"
                  + (week.longestTicket.map { ": \($0)" } ?? ""))
          }
        }

        let byClient = model.totalsByClient(now: now)
        if byClient.contains(where: { $0.client != nil }) {
          TotalsList(title: "Clients") {
            ForEach(byClient, id: \.client) { row in
              TotalRow(
                color: .secondary, name: row.client.flatMap { model.client($0)?.name } ?? "No client",
                secondary: row.client == nil, seconds: row.seconds, of: total)
            }
          }
        }

        let personal = model.personal(now: now)
        let byPersonal = model.personalByProject(now: now)
        if !byPersonal.isEmpty {
          TotalsList(title: "Personal") {
            FigureRow(name: "Not worked", seconds: personal)
              .help("Time on organizations that track themselves: never on the clock")
            ProjectTotals(model: model, rows: byPersonal, of: personal)
          }
        }
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 20)
    }
  }
}

/// The week's time by project, under each project's organization while
/// every organization shows and more than one has time.
struct ProjectTotals: View {
  let model: TimesheetModel
  let rows: [(project: UUID?, seconds: TimeInterval)]
  /// What each row's bar is a share of.
  let total: TimeInterval

  init(
    model: TimesheetModel, rows: [(project: UUID?, seconds: TimeInterval)], of total: TimeInterval
  ) {
    self.model = model
    self.rows = rows
    self.total = total
  }

  var body: some View {
    let groups = model.byOrganization(rows)
    let grouped = groups.contains { $0.organization != nil }
    ForEach(groups) { group in
      VStack(alignment: .leading, spacing: 12) {
        if let org = group.organization {
          HStack(alignment: .firstTextBaseline) {
            Text(org.name)
              .font(.callout.weight(.semibold))
            Spacer()
            Text(TimesheetFormat.duration(group.seconds))
              .font(.system(.callout, design: .rounded).weight(.semibold))
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }
          .padding(.top, 4)
          .accessibilityElement(children: .combine)
        }
        ForEach(group.projects, id: \.project) { row in
          TotalRow(
            color: ProjectColor.color(row.project, in: model),
            name: model.label(project: row.project, workspace: nil) ?? "No project",
            secondary: row.project == nil, seconds: row.seconds, of: total)
        }
        .padding(.leading, grouped && group.organization != nil ? 10 : 0)
      }
    }
  }
}

struct TotalsList<Content: View>: View {
  let title: String
  @ViewBuilder var content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(title)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.secondary)
      content
    }
  }
}

/// A name and its time, plain.
struct FigureRow: View {
  let name: String
  let seconds: TimeInterval

  var body: some View {
    HStack(alignment: .firstTextBaseline) {
      Text(name)
      Spacer()
      Text(TimesheetFormat.duration(seconds))
        .font(.system(.body, design: .rounded))
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
  }
}

/// A name and its time, over a bar showing its share of the week.
struct TotalRow: View {
  let color: Color
  let name: String
  let secondary: Bool
  let seconds: TimeInterval
  let total: TimeInterval

  init(color: Color, name: String, secondary: Bool, seconds: TimeInterval, of total: TimeInterval) {
    self.color = color
    self.name = name
    self.secondary = secondary
    self.seconds = seconds
    self.total = total
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(alignment: .firstTextBaseline) {
        Text(name)
          .foregroundStyle(secondary ? .secondary : .primary)
          .lineLimit(1)
        Spacer()
        Text(TimesheetFormat.duration(seconds))
          .font(.system(.body, design: .rounded))
          .monospacedDigit()
          .foregroundStyle(.secondary)
          .fixedSize()
      }
      GeometryReader { geo in
        ZStack(alignment: .leading) {
          Capsule().fill(.quinary)
          Capsule()
            .fill(color)
            .frame(width: max(4, geo.size.width * CGFloat(total > 0 ? seconds / total : 0)))
        }
      }
      .frame(height: 4)
    }
    .accessibilityElement(children: .combine)
  }
}

enum ProjectColor {
  /// For projects without a color of their own, picked by age so a
  /// project keeps its color as others are added. Mid tones that hold up
  /// in light and dark. Also the swatches offered when picking one.
  static let paletteHex = [
    "#4A90E2", "#F08A3C", "#34A770", "#9B6BE0", "#E0598B", "#22A6A6", "#D9A520", "#7D8BA6",
  ]
  static let palette: [Color] = paletteHex.map { parse($0)! }

  /// Unassigned time.
  static let none = Color.secondary.opacity(0.45)

  static func color(_ project: UUID?, in names: some ProjectNames) -> Color {
    guard let project else { return none }
    if let own = names.project(project)?.color.flatMap(parse) { return own }
    guard let rank = names.rank(of: project) else { return none }
    return palette[rank % palette.count]
  }

  /// A `#rrggbb` color.
  static func parse(_ hex: String) -> Color? {
    guard hex.count == 7, hex.hasPrefix("#"), let v = UInt32(hex.dropFirst(), radix: 16)
    else { return nil }
    return Color(
      red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255,
      blue: Double(v & 0xff) / 255)
  }

  /// `color` as `#RRGGBB`, in sRGB.
  static func hex(_ color: Color) -> String? {
    guard let c = NSColor(color).usingColorSpace(.sRGB) else { return nil }
    func byte(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
    return String(
      format: "#%02X%02X%02X", byte(c.redComponent), byte(c.greenComponent), byte(c.blueComponent))
  }
}

/// Asks for a new project's name and passes it to `create`, which returns
/// the project's id (an existing one if the name is taken).
@MainActor
enum NewProjectPrompt {
  @discardableResult
  static func run(create: (String) -> UUID?) -> UUID? {
    let alert = NSAlert()
    alert.messageText = "New Project"
    alert.informativeText = "Time tracked against it shows up in the TUI and CLI too."
    alert.addButton(withTitle: "Create")
    alert.addButton(withTitle: "Cancel")
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.placeholderString = "Name"
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    return create(field.stringValue)
  }
}

/// An entry's ticket, from its right-click menu: one of the week's open
/// tickets, a new one, or none.
struct EntryTicketMenu: View {
  let model: TimesheetModel
  let entry: ShiftStore.Entry
  /// Asks for a ticket that isn't on the list.
  let typeOne: () -> Void

  var body: some View {
    let current = TimesheetModel.ticket(of: entry)
    Menu("Ticket") {
      ForEach(model.openTickets, id: \.self) { number in
        Toggle(
          number,
          isOn: Binding(
            get: { current == number }, set: { if $0 { _ = model.setTicket(entry, number) } }))
      }
      if !model.openTickets.isEmpty { Divider() }
      Button("Other Ticket…", action: typeOne)
      if current != nil {
        Button("No Ticket") { _ = model.setTicket(entry, nil) }
      }
    }
  }
}

/// The week's tickets with their time, each over a bar of its share.
/// Right-click one to complete, reopen, rename, or take it off the list.
struct TicketTotals: View {
  let model: TimesheetModel

  @State private var renaming: String?
  @State private var newName = ""

  var body: some View {
    let tickets = model.focus.tickets
    let total = TimeInterval(tickets.reduce(0) { $0 + $1.weekSecs })
    VStack(alignment: .leading, spacing: 12) {
      ForEach(tickets) { ticket in
        TotalRow(
          color: ticket.isDone ? .secondary : .accentColor, name: ticket.number,
          secondary: ticket.isDone || ticket.weekSecs == 0, seconds: TimeInterval(ticket.weekSecs),
          of: total
        )
        .help(helpText(for: ticket))
        .contextMenu {
          if ticket.isDone {
            Button("Reopen") { model.reopenTicket(ticket.number) }
          } else {
            Button("Complete") { model.completeTicket(ticket.number) }
          }
          Button("Rename…") {
            newName = ticket.number
            renaming = ticket.number
          }
          Divider()
          Button("Take Off the List") { model.forgetTicket(ticket.number) }
        }
      }
    }
    .alert(
      "Rename \(renaming ?? "")",
      isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    ) {
      TextField("ABC-123", text: $newName)
      Button("Rename") {
        if let old = renaming { _ = model.renameTicket(old, to: newName) }
        renaming = nil
      }
      Button("Cancel", role: .cancel) { renaming = nil }
    } message: {
      Text("Its time reads as the new number. Into a ticket you have, the two become one.")
    }
  }

  private func helpText(for ticket: ShiftStore.WeekTicket) -> String {
    let all = TimesheetFormat.duration(TimeInterval(ticket.totalSecs))
    return ticket.isDone ? "Completed; \(all) in all" : "Open; \(all) in all"
  }
}

/// A name and a count, plain.
struct CountRow: View {
  let name: String
  let count: Int

  var body: some View {
    HStack(alignment: .firstTextBaseline) {
      Text(name)
      Spacer()
      Text("\(count)")
        .font(.system(.body, design: .rounded))
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
  }
}
