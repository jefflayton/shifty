import SwiftUI

/// What the running timer is for, and a menu to pick a project to track.
struct TrackingSection: View {
  let tracking: TrackingModel
  /// Offers to link where you are to the timer's project.
  var autoSwitch: AutoSwitchModel? = nil

  var body: some View {
    let running = tracking.running
    FormSection("Tracking") {
      EmptyView()
    } content: {
      HStack(spacing: 8) {
        Circle()
          .fill(running == nil ? Color.clear : ProjectColor.color(running?.projectId, in: tracking))
          .overlay(Circle().strokeBorder(.tertiary, lineWidth: running == nil ? 1 : 0))
          .frame(width: 8, height: 8)
        TrackingMenu(tracking: tracking)
        Spacer(minLength: 8)
        if let running {
          TimelineView(.periodic(from: .now, by: 30)) { context in
            Text(ShiftSummary.duration(context.date.timeIntervalSince(running.start)))
              .font(.system(.body, design: .rounded))
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }
          .help("Since \(running.start.formatted(date: .omitted, time: .shortened))")
          Button { tracking.stop() } label: {
            Image(systemName: "stop.circle.fill")
              .symbolRenderingMode(.hierarchical)
              .font(.title3)
          }
          .buttonStyle(.borderless)
          .help("Stop the timer now; the TUI and CLI see it too")
          .accessibilityLabel("Stop tracking")
        }
      }
      if let running, running.isMeeting || running.isLayered {
        MeetingLine(tracking: tracking, autoSwitch: autoSwitch, running: running)
      }
      if let autoSwitch, let here = autoSwitch.unlinked, let running,
        let name = tracking.label(project: running.projectId, workspace: running.workspaceId)
      {
        HStack(spacing: 6) {
          Image(systemName: "link")
            .foregroundStyle(.secondary)
          Text("\(here.name) isn't linked to a project")
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
          Spacer(minLength: 8)
          Button("Link to \(name)") { autoSwitch.linkSeen() }
            .buttonStyle(.link)
            .help("Auto-switch tracks \(name) whenever you're in \(here.name)")
        }
        .font(.caption)
      }
    }
  }
}

/// The meeting going on: in it, or working over it as a layer, with
/// whether it needs your attention.
private struct MeetingLine: View {
  let tracking: TrackingModel
  let autoSwitch: AutoSwitchModel?
  let running: ShiftStore.Entry

  var body: some View {
    let title = tracking.call?.note ?? running.note ?? AutoSwitchModel.untitled
    let focus = tracking.call?.isFocusMeeting ?? running.isFocusMeeting
    HStack(spacing: 6) {
      Image(systemName: running.isLayered ? "square.3.layers.3d.down.right" : "video")
        .foregroundStyle(.secondary)
      Text(running.isLayered ? "During \(title)" : "In a meeting: \(title)")
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .help(
          running.isLayered
            ? "You're working through \(title): this project gets the time, and the meeting still counts as attended"
            : "Logged as a meeting; it ends with the call, or when you stop or switch the timer")
      Spacer(minLength: 8)
      Toggle(
        "Focus Meeting",
        isOn: Binding(
          get: { focus },
          set: { on in
            if let autoSwitch { autoSwitch.setFocus(on) } else { tracking.setFocus(running, on) }
          })
      )
      .toggleStyle(.checkbox)
      .help(
        focus
          ? "Needs your attention: work elsewhere doesn't layer over it. Meetings named \(title) stay this way."
          : "Turn on if \(title) needs your attention, so work elsewhere doesn't layer over it. Meetings named \(title) keep it.")
    }
    .font(.caption)
  }
}

/// The projects to track, with workspaces as submenus.
struct TrackingMenu: View {
  let tracking: TrackingModel

  var body: some View {
    let running = tracking.running
    Menu {
      if running?.projectId == nil && !tracking.projects.isEmpty {
        // Says what picking does, since it differs by state.
        Text(running == nil ? "Start Tracking" : "Assign This Timer To")
      }
      ForEach(ProjectGroup.of(tracking.projects, in: tracking.organizations)) { group in
        Section {
          ForEach(group.projects) { project in
            let workspaces = tracking.workspaces(of: project.id)
            if workspaces.isEmpty {
              item(project.name, project: project.id, workspace: nil)
            } else {
              Menu(project.name) {
                item(project.name, project: project.id, workspace: nil)
                Divider()
                ForEach(workspaces) { ws in
                  item(ws.name, project: project.id, workspace: ws.id)
                }
              }
            }
          }
        } header: {
          if let title = group.title { Text(title) }
        }
      }
      if running == nil {
        Divider()
        Button("Start Without a Project") { tracking.choose(project: nil, workspace: nil) }
      }
      Divider()
      Button("New Project…") {
        // Let the menu close first; a modal from inside it doesn't take keys.
        DispatchQueue.main.async {
          if let id = NewProjectPrompt.run(create: tracking.createProject(named:)) {
            tracking.choose(project: id, workspace: nil)
          }
        }
      }
    } label: {
      Text(title(running))
        .lineLimit(1)
    }
    .menuStyle(.borderlessButton)
    .fixedSize(horizontal: false, vertical: true)
    .help(running == nil ? "Start tracking a project" : "Change what this timer is for")
  }

  private func title(_ running: ShiftStore.Entry?) -> String {
    // A menu's label can't be dimmed, so the idle one says what it does.
    guard let running else { return "Start tracking…" }
    return tracking.label(project: running.projectId, workspace: running.workspaceId)
      ?? "No project"
  }

  /// A project or workspace; checked if it's what the timer is for.
  private func item(_ title: String, project: UUID, workspace: UUID?) -> some View {
    let current =
      tracking.running.map { $0.projectId == project && $0.workspaceId == workspace } ?? false
    return Toggle(
      title,
      isOn: Binding(
        get: { current },
        set: { _ in tracking.choose(project: project, workspace: workspace) }))
  }
}
