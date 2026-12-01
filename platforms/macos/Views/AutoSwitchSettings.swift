import SwiftUI

/// Settings for following your work with the timer: on or off, how long
/// before it offers, and the hooks that tell it which folder you're in.
struct AutoSwitchSettings: View {
  @Bindable var preferences: Preferences
  @AppStorage("autoSwitch.shell") private var shell: HookShell = .zsh
  @State private var tool = CommandLineTool.status

  /// What the hook line runs: the command once it's in PATH.
  private var command: String {
    tool == .installed ? CommandLineTool.name : CommandLineTool.bundled
  }

  var body: some View {
    Section {
      Toggle("Switch projects as you work", isOn: $preferences.autoSwitch)
      Picker("Offer to switch after", selection: $preferences.autoSwitchDelay) {
        ForEach(Preferences.autoSwitchDelays, id: \.self) { Text(Self.seconds($0)).tag($0) }
      }
      .disabled(!preferences.autoSwitch)
      Picker("Count down for", selection: $preferences.autoSwitchCountdown) {
        ForEach(Preferences.autoSwitchCountdowns, id: \.self) { Text(Self.seconds($0)).tag($0) }
      }
      .disabled(!preferences.autoSwitch)
      Toggle("Offer to log Teams calls as meetings", isOn: $preferences.meetingSwitch)
        .disabled(!preferences.autoSwitch)
      Toggle("Log them without asking", isOn: $preferences.meetingAutoLog)
        .disabled(!preferences.autoSwitch || !preferences.meetingSwitch)
      MeetingCalendarToggle(preferences: preferences)
    } footer: {
      Text(
        "While a timer runs, staying in a repo, folder, or app linked to another project brings up an offer to switch at the top of the screen. When it counts down, the timer switches, from when you got there. Clocked in with no timer, it offers to start one. Link repos, folders, and apps to projects in the Projects window. Places nothing links to change nothing.\n\nWhen a Teams call starts, it offers to log it as a meeting, from when the call began: on the project a keyword in its title names, else on the running timer's. It waits for you instead of counting down, unless it logs them without asking. When the call ends, so does the meeting, and what ran before picks up again. It's named for the Calendar event going on when it began, if you let it, else for what Teams shows; a call with no event is \u{201C}Call with\u{201D} whoever Teams names. Meetings are on the Meetings page."
      )
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }

    Section {
      Toggle("Track your own projects by themselves", isOn: $preferences.personalTracking)
      Picker("Stop after idle for", selection: $preferences.personalIdle) {
        ForEach(Preferences.personalIdles, id: \.self) { Text(Self.seconds($0)).tag($0) }
      }
      .disabled(!preferences.personalTracking)
    } header: {
      Text("Personal Projects")
    } footer: {
      Text(
        "Projects in an organization that tracks itself, like Personal, need no clocking in. Off the clock, staying in a repo, folder, app, or keyword linked to one starts its timer, from when you got there, and moving to another moves it. It stops when you go idle (at when you last touched a key or the mouse), when the Mac sleeps or locks, when you clock in, or when you stay in a project on the shift. This time is personal: it never counts as worked, or toward the weekly goal. Set an organization's tracking in the Projects window."
      )
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }

    Section {
      Picker("Shell", selection: $shell) {
        ForEach(HookShell.allCases) { Text($0.label).tag($0) }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      CommandLineToolRow(status: $tool, compact: true)
      HStack(alignment: .firstTextBaseline) {
        Text(shell.line(cli: command))
          .font(.system(.callout, design: .monospaced))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
        Button("Copy") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(shell.line(cli: command), forType: .string)
        }
      }
    } header: {
      Text("Terminals")
    } footer: {
      Text(
        "Add this line to \(shell.config) so the menu bar knows which folder your terminal is in. It works in any terminal, including VS Code's and Zed's."
      )
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }

    Section {
      Toggle("Follow Rex tabs and sessions", isOn: $preferences.followRex)
        .disabled(!preferences.autoSwitch)
      TextField("Remote hosts", text: $preferences.rexHosts, prompt: Text("devbox"))
        .disabled(!preferences.autoSwitch || !preferences.followRex)
      if preferences.autoSwitch && preferences.followRex {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
          if let problem = RexWatcher.problem {
            Label(problem, systemImage: "exclamationmark.triangle")
              .foregroundStyle(.secondary)
          } else {
            Label("Listening to Rex", systemImage: "checkmark.circle.fill")
              .foregroundStyle(.green)
          }
        }
      }
    } header: {
      Text("Rex")
    } footer: {
      Text(
        "Rex's sessions on a remote host run their shells there, so the hook above can't reach this Mac, and switching side tabs shows no prompt. With this on, Shifty runs a small Rex script on this Mac that hears which tab and session you switch to, on this Mac and on each remote host you list (their names from `rex hosts`, separated by commas). Name a tab or session with a project's keyword and auto-switch follows it."
      )
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }

    Section {
      TimelineView(.periodic(from: .now, by: 2)) { _ in
        LabeledContent("Read editor windows") {
          if FocusWatcher.canReadWindows {
            Label("Allowed", systemImage: "checkmark.circle.fill")
              .foregroundStyle(.green)
          } else {
            Button("Allow…") { FocusWatcher.askToReadWindows() }
          }
        }
      }
    } header: {
      Text("Editors")
    } footer: {
      Text(
        "For VS Code, Zed, and other editors, Shifty reads which folder the front window has open. That needs Accessibility access in System Settings."
      )
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
  }

  static func seconds(_ s: TimeInterval) -> String {
    s < 60 ? "\(Int(s)) seconds" : s == 60 ? "1 minute" : "\(Int(s / 60)) minutes"
  }
}

/// A shell to set up the prompt hook in.
enum HookShell: String, CaseIterable, Identifiable {
  case zsh, fish, bash, nvim

  var id: Self { self }

  var label: String {
    switch self {
    case .zsh: "zsh"
    case .fish: "fish"
    case .bash: "bash"
    case .nvim: "Neovim"
    }
  }

  var config: String {
    switch self {
    case .zsh: "~/.zshrc"
    case .fish: "~/.config/fish/config.fish"
    case .bash: "~/.bashrc"
    case .nvim: "your init.lua"
    }
  }

  /// The config line that loads `shifty hook` from `cli`: a command name,
  /// or a path, which gets quoted.
  func line(cli: String) -> String {
    let quoted =
      cli.contains("/") ? "'" + cli.replacingOccurrences(of: "'", with: "'\\''") + "'" : cli
    switch self {
    case .zsh: return "eval \"$(\(quoted) hook zsh)\""
    case .bash: return "eval \"$(\(quoted) hook bash)\""
    case .fish: return "\(quoted) hook fish | source"
    case .nvim: return "load(vim.fn.system({ \(quoted), \"hook\", \"nvim\" }))()"
    }
  }
}

/// Whether the `shifty` command is in your PATH, with a button to put it
/// there or take it out.
struct CommandLineToolRow: View {
  @Binding var status: CommandLineTool.Status
  /// In the Terminals section: only says something when there's something
  /// to do.
  var compact = false

  var body: some View {
    Group {
      switch status {
      case .missing:
        Label(
          "This build of Shifty is missing its command line tool, so hooks can't run. Rebuild it with zig build macos.",
          systemImage: "exclamationmark.triangle.fill"
        )
        .foregroundStyle(.orange)
        .fixedSize(horizontal: false, vertical: true)
      case .installed:
        if !compact {
          LabeledContent("\(CommandLineTool.name) command") {
            HStack {
              Text(CommandLineTool.link).foregroundStyle(.secondary)
              Button("Uninstall") { run { CommandLineTool.uninstall() } }
            }
          }
        }
      case .notInstalled, .taken:
        LabeledContent {
          Button(status == .notInstalled ? "Install…" : "Replace…") {
            run { CommandLineTool.install() }
          }
        } label: {
          Text("\(CommandLineTool.name) command")
          if case .taken(let other) = status {
            Text("\(CommandLineTool.link) is another copy, at \(other).")
          } else {
            Text("Run \(CommandLineTool.name) from any terminal\(compact ? ", and use a shorter line below" : "").")
          }
        }
      }
    }
    .onAppear { status = CommandLineTool.status }
  }

  private func run(_ action: () -> Bool) {
    _ = action()
    status = CommandLineTool.status
  }
}

/// Names Teams calls for the Calendar event going on when they began,
/// asking for Calendar access when turned on.
struct MeetingCalendarToggle: View {
  @Bindable var preferences: Preferences
  @State private var canRead = CalendarLookup.canRead

  var body: some View {
    Toggle("Name meetings from Calendar", isOn: $preferences.meetingCalendar)
      .disabled(!preferences.autoSwitch || !preferences.meetingSwitch)
      .onChange(of: preferences.meetingCalendar) { _, on in
        guard on else { return }
        CalendarLookup.shared.askToRead { canRead = $0 }
      }
      .onAppear { canRead = CalendarLookup.canRead }
    if preferences.meetingCalendar && !canRead {
      Text("Shifty can't read your calendars. Allow it in System Settings > Privacy & Security > Calendars.")
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}
