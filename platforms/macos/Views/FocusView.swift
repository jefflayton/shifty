import AppKit
import SwiftUI

/// The main window's Focus page: the week's focuses by day, with each
/// day's line (time on focus, detours, time off focus, meetings, and how
/// focuses ended). It shares the timesheet's week.
struct FocusView: View {
  @Bindable var model: TimesheetModel
  let focus: FocusModel

  var body: some View {
    TimelineView(.periodic(from: .now, by: 30)) { context in
      let now = context.date
      // Read again after a rename or delete here.
      let _ = focus.revision
      let days = model.days.filter { $0 <= now }
        .map { FocusDayItem(day: $0, sum: focus.day($0, now: now)) }
        .filter { $0.sum.day.focuses > 0 }
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          if days.isEmpty {
            ContentUnavailableView {
              Label("No Focus This Week", systemImage: "scope")
            } description: {
              Text(
                "Set a focus from the menu bar: what you mean to work on. Time on other projects under \(TimesheetFormat.duration(focus.preferences.focusDetour)) is a detour; longer is off focus. Meetings pause it. End it with Done when you finish, or Switched when you move on."
              )
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
          }
          ForEach(days) { item in
            FocusDaySection(model: model, focus: focus, day: item.day, sum: item.sum, now: now)
          }
          Text(
            "Time away under \(TimesheetFormat.duration(focus.preferences.focusDetour)) is a detour; change it in Settings. A meeting pauses the focus: it's counted apart, and its time goes to its own project."
          )
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 6)
        }
        .padding(20)
      }
      .navigationTitle("Focus · \(WeekTitle.range(model.week))")
      .navigationSubtitle(subtitle(days.map { $0.sum }))
      .toolbar {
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
      }
    }
  }

  private func subtitle(_ days: [ShiftStore.FocusDay]) -> String {
    let on = days.reduce(Int64(0)) { $0 + $1.day.stats.onSecs }
    let all = days.reduce(Int64(0)) { $0 + $1.day.stats.focusSecs }
    guard all > 0 else { return "No focus" }
    return "\(TimesheetFormat.duration(TimeInterval(on))) of \(TimesheetFormat.duration(TimeInterval(all))) on focus"
  }
}

private struct FocusDayItem: Identifiable {
  let day: Date
  let sum: ShiftStore.FocusDay

  var id: Date { day }
}

/// One day's focuses, under its line.
private struct FocusDaySection: View {
  let model: TimesheetModel
  let focus: FocusModel
  let day: Date
  let sum: ShiftStore.FocusDay
  let now: Date

  var body: some View {
    let (title, detail) = DaySection.title(day, now: now)
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Text(title).font(.headline)
        Text(detail).foregroundStyle(.secondary)
        Spacer()
        Text(TimesheetFormat.duration(TimeInterval(sum.day.stats.onSecs)))
          .font(.system(.body, design: .rounded).weight(.medium))
          .monospacedDigit()
          .help("On focus")
      }
      .padding(.horizontal, 6)
      if let line = sum.day.line {
        Text(line)
          .font(.callout)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 6)
      }
      GroupedRows(minRowHeight: 44, rowInset: 10) {
        ForEach(sum.focuses) { row in
          FocusRowView(model: model, focus: focus, row: row, dayEnd: dayEnd)
            .padding(.vertical, 4)
        }
      }
    }
  }

  private var dayEnd: Date {
    model.calendar.date(byAdding: .day, value: 1, to: model.calendar.startOfDay(for: day))!
  }
}

/// A focus on a day: what it was, when, what it added up to, and how it
/// ended.
private struct FocusRowView: View {
  let model: TimesheetModel
  let focus: FocusModel
  let row: ShiftStore.FocusRow
  let dayEnd: Date

  var body: some View {
    let f = row.focus
    HStack(spacing: 10) {
      Circle()
        .fill(f.projectId.map { ProjectColor.color($0, in: model) } ?? ProjectColor.none)
        .frame(width: 8, height: 8)
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(f.note).fontWeight(.medium).lineLimit(1)
          if let project = f.projectId, let name = model.label(project: project, workspace: nil) {
            Text(name).foregroundStyle(.secondary).lineLimit(1)
          }
        }
        Text(row.stats.line)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: 12)
      HStack(spacing: 4) {
        TimeField("Start", f.start, set: setStart)
        Text("–").foregroundStyle(.secondary)
        if let end = f.end {
          TimeField("End", end, set: setEnd)
        } else {
          RunningLabel()
        }
      }
      .frame(minWidth: 146, alignment: .leading)
      OutcomeBadge(outcome: ended ? f.outcome : nil, open: f.end == nil)
    }
    .contentShape(Rectangle())
    .contextMenu {
      Button("Rename…") {
        DispatchQueue.main.async {
          if let note = FocusPrompt.rename(f.note) {
            focus.edit(f, note: note, project: f.projectId)
          }
        }
      }
      if f.end == nil {
        Button("End as Done") { focus.end(.done) }
        Button("End as Switched") { focus.end(.switched) }
      } else {
        Button("Mark as Done") { focus.edit(f, note: f.note, project: f.projectId, outcome: .done) }
          .disabled(f.outcome == .done)
        Button("Mark as Switched") {
          focus.edit(f, note: f.note, project: f.projectId, outcome: .switched)
        }
        .disabled(f.outcome == .switched)
      }
      Divider()
      Button("Delete", role: .destructive) { focus.delete(f) }
    }
  }

  /// Whether it ended this day.
  private var ended: Bool { row.focus.end.map { $0 < dayEnd } ?? false }

  /// Moves the start to `time` on the same day; an ended focus keeps its
  /// end.
  private func setStart(_ time: Date) {
    let f = row.focus
    save(start: ShiftTimes.on(f.start, timeOf: time, calendar: model.calendar), end: f.end)
  }

  /// Moves the end to `time`; one at or before the start is the next day,
  /// as on the timesheet.
  private func setEnd(_ time: Date) {
    let f = row.focus
    save(
      start: f.start,
      end: TimesheetModel.end(after: f.start, timeOf: time, calendar: model.calendar))
  }

  /// A change that would end it before it starts, start it later than
  /// now, or run into another focus is refused, and the time goes back.
  private func save(start: Date, end: Date?) {
    if !focus.setTimes(row.focus, start: start, end: end) { NSSound.beep() }
  }
}

/// How a focus ended: done, switched, or still going.
private struct OutcomeBadge: View {
  let outcome: ShiftStore.Focus.Outcome?
  let open: Bool

  var body: some View {
    Group {
      switch outcome {
      case .done:
        Label("Done", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
      case .switched:
        Label("Switched", systemImage: "arrow.triangle.branch").foregroundStyle(.orange)
      case nil:
        if open {
          Label("Now", systemImage: "scope").foregroundStyle(.tint)
        } else {
          Label("Went on", systemImage: "arrow.right").foregroundStyle(.secondary)
        }
      }
    }
    .font(.caption)
    .labelStyle(.titleAndIcon)
    .frame(width: 90, alignment: .leading)
  }
}
