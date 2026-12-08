import AppKit
import SwiftUI

/// The focus, in the menu bar: what you mean to work on, set in one step,
/// and ended with Done or Switched. Optional: with none set, it's a field
/// and nothing else changes.
struct FocusSection: View {
  let focus: FocusModel
  let tracking: TrackingModel

  var body: some View {
    FormSection("Focus") {
      if focus.isSet {
        Menu {
          Button("Rename…") { rename() }
          Button("Forget This Focus", role: .destructive) { focus.discard() }
        } label: {
          Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
      }
    } content: {
      if let row = focus.current {
        CurrentFocus(focus: focus, tracking: tracking, row: row)
      } else {
        NewFocus(focus: focus, tracking: tracking)
      }
      if let line = focus.today.day.line {
        Text("Today: \(line)")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(2)
          .frame(maxWidth: .infinity, alignment: .leading)
          .help(
            "Time away under \(TimesheetFormat.duration(focus.preferences.focusDetour)) is a detour; longer is off focus. Meetings pause the focus."
          )
      }
    }
  }

  private func rename() {
    guard let row = focus.current else { return }
    // Let the menu close first; a modal from inside it doesn't take keys.
    DispatchQueue.main.async {
      if let note = FocusPrompt.rename(row.focus.note) {
        focus.edit(row.focus, note: note, project: row.focus.projectId)
      }
    }
  }
}

/// The focus that's set: what it is, how it's going, and how it ends.
private struct CurrentFocus: View {
  let focus: FocusModel
  let tracking: TrackingModel
  let row: ShiftStore.FocusRow

  var body: some View {
    let f = row.focus
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 8) {
        Image(systemName: "scope")
          .foregroundStyle(f.projectId.map { ProjectColor.color($0, in: tracking) } ?? .secondary)
        Text(f.note)
          .fontWeight(.medium)
          .lineLimit(2)
        Spacer(minLength: 8)
      }
      Text(detail)
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
      HStack(spacing: 8) {
        Button {
          focus.end(.done)
        } label: {
          Label("Done", systemImage: "checkmark").frame(maxWidth: .infinity)
        }
        .help("You finished it: it counts as done")
        Button {
          focus.end(.switched)
        } label: {
          Label("Switched", systemImage: "arrow.triangle.branch").frame(maxWidth: .infinity)
        }
        .help("You moved on to something else before finishing")
      }
      .padding(.top, 4)
    }
    .padding(.vertical, 6)
  }

  private var detail: String {
    var parts: [String] = []
    if let id = row.focus.projectId, let name = tracking.label(project: id, workspace: nil) {
      parts.append(name)
    }
    parts.append("since \(row.focus.start.formatted(date: .omitted, time: .shortened))")
    parts.append(row.stats.line)
    return parts.joined(separator: " · ")
  }
}

/// A field for what you mean to work on, on the project where you are
/// unless you pick another, and recent ones to go back to. Starting it puts
/// the timer there, and labels that time with it.
private struct NewFocus: View {
  let focus: FocusModel
  let tracking: TrackingModel
  @State private var note = ""
  /// The project picked; nil follows where you are.
  @State private var project: UUID?? = nil

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        TextField("What are you focusing on?", text: $note)
          .textFieldStyle(.roundedBorder)
          .onSubmit(start)
        FocusProjectPicker(tracking: tracking, chosen: $project, following: focus.suggestedProject)
        Button("Start", action: start)
          .buttonStyle(.borderedProminent)
          .disabled(isBlank)
          .help(
            isBlank
              ? "Type what you're focusing on first"
              : "Start this focus (or press Return): the timer goes to its project, and that time is labeled with it"
          )
      }
      if !focus.recent.isEmpty {
        HStack(spacing: 6) {
          Text("Back to")
            .foregroundStyle(.secondary)
          ForEach(focus.recent) { old in
            Button(old.note) { focus.resume(old) }
              .buttonStyle(.bordered)
              .controlSize(.small)
              .lineLimit(1)
              .help("Focus on \(old.note) again")
          }
        }
        .font(.caption)
      }
    }
    .padding(.vertical, 6)
  }

  private var isBlank: Bool {
    note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private func start() {
    guard !isBlank else { return }
    focus.set(note, project: project)
    note = ""
    project = nil
  }
}

/// Which project the focus is on: where you are, unless you pick another.
private struct FocusProjectPicker: View {
  let tracking: TrackingModel
  @Binding var chosen: UUID??
  /// Where you are's project (else the timer's), used while nothing's
  /// picked.
  let following: UUID?

  var body: some View {
    let current = chosen ?? following
    Menu {
      Button("Where You Are") { chosen = nil }
      Button("Any Project") { chosen = .some(nil) }
      Divider()
      ForEach(ProjectGroup.of(tracking.projects, in: tracking.organizations)) { group in
        Section {
          ForEach(group.projects) { project in
            Button(project.name) { chosen = .some(project.id) }
          }
        } header: {
          if let title = group.title { Text(title) }
        }
      }
    } label: {
      Image(systemName: "circle.fill")
        .foregroundStyle(current.map { ProjectColor.color($0, in: tracking) } ?? .secondary)
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help(
      current.flatMap { tracking.label(project: $0, workspace: nil) }.map { "On \($0)" }
        ?? "On any project: everything you track counts")
  }
}

/// A small modal to rename the focus.
@MainActor
enum FocusPrompt {
  static func rename(_ note: String) -> String? {
    let alert = NSAlert()
    alert.messageText = "Rename Focus"
    alert.addButton(withTitle: "Rename")
    alert.addButton(withTitle: "Cancel")
    let field = NSTextField(string: note)
    field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    NSApp.activate()
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : text
  }
}
