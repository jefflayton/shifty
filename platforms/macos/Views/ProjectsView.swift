import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Every project by organization, to rename, recolor, move, or delete, with
/// how much each has been used.
struct ProjectsView: View {
  @Bindable var model: ProjectsModel
  @State private var selection: UUID?
  /// The project the delete confirmation is for.
  @State private var deleting: ShiftStore.Project?
  /// The organization the delete confirmation is for.
  @State private var deletingOrganization: ShiftStore.Organization?

  var body: some View {
    List(selection: $selection) {
      if model.organizations.isEmpty {
        ForEach(model.projects) { project in row(project) }
      } else {
        ForEach(model.organizations) { org in
          Section {
            let projects = model.projects(in: org)
            ForEach(projects) { project in row(project) }
            if projects.isEmpty {
              Text(
                org.isPersonal
                  ? "Your own projects go here. Their time tracks itself and never counts as worked."
                  : "No projects yet. Move one here, or add one from this organization's menu."
              )
              .font(.callout)
              .foregroundStyle(.tertiary)
            }
          } header: {
            OrganizationHeader(model: model, organization: org) { deletingOrganization = org }
          }
        }
      }
    }
    .listStyle(.inset)
    .overlay {
      // With organizations, their sections say what goes in them.
      if model.projects.isEmpty && model.organizations.isEmpty {
        ContentUnavailableView {
          Label("No Projects", systemImage: "folder")
        } description: {
          Text("Projects sort your time by what it's for. Pick one on any entry in the timesheet.")
        } actions: {
          Button("New Project") { NewProjectPrompt.run(create: { model.create(named: $0) }) }
        }
      }
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if let error = model.error {
        Label(error, systemImage: "exclamationmark.triangle.fill")
          .foregroundStyle(.red)
          .font(.callout)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 16)
          .padding(.vertical, 8)
          .background(.bar)
      }
    }
    .onDeleteCommand {
      deleting = model.projects.first { $0.id == selection }
    }
    .sheet(item: $model.sheet) { sheet in
      switch sheet {
      case .links(let project):
        LinksSheet(model: model, project: project)
      case .repos(let project, let folder, let choices):
        RepoSheet(model: model, project: project, folder: folder, choices: choices)
      }
    }
    .navigationTitle("Projects")
    .navigationSubtitle(
      model.projects.count == 1 ? "1 project" : "\(model.projects.count) projects")
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        Button {
          OrganizationPrompt.create(model: model)
        } label: {
          Label("New Organization", systemImage: "building.2")
        }
        .help("New organization: a company you work for, or your own projects")
      }
      ToolbarItem(placement: .primaryAction) {
        Button {
          if let id = NewProjectPrompt.run(create: { model.create(named: $0) }) { selection = id }
        } label: {
          Label("New Project", systemImage: "plus")
        }
        .keyboardShortcut("n", modifiers: .command)
        .help("New project (⌘N)")
      }
    }
    .alert(
      "Delete \u{201C}\(deletingOrganization?.name ?? "")\u{201D}?",
      isPresented: Binding(
        get: { deletingOrganization != nil }, set: { if !$0 { deletingOrganization = nil } }),
      presenting: deletingOrganization
    ) { org in
      Button("Delete Organization", role: .destructive) { model.delete(org) }
      Button("Cancel", role: .cancel) {}
    } message: { org in
      Text(OrganizationHeader.deleteMessage(model: model, organization: org))
    }
    .alert(
      "Delete \u{201C}\(deleting?.name ?? "")\u{201D}?",
      isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
      presenting: deleting
    ) { project in
      Button("Delete Project", role: .destructive) { model.delete(project) }
      Button("Cancel", role: .cancel) {}
    } message: { project in
      Text(
        ProjectRow.deleteMessage(
          usage: model.usage(of: project.id), workspaces: model.workspaces(of: project.id)))
    }
  }

  private func row(_ project: ShiftStore.Project) -> some View {
    ProjectRow(model: model, project: project) { deleting = project }
      .tag(project.id)
  }
}

/// An organization's name and how it tracks, with its menu.
struct OrganizationHeader: View {
  let model: ProjectsModel
  let organization: ShiftStore.Organization
  /// Asks to delete it.
  let onDelete: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      Text(organization.name)
      Text(organization.isPersonal ? "Tracks itself, personal" : "On the shift")
        .fontWeight(.regular)
        .foregroundStyle(.tertiary)
      Spacer()
      Menu {
        items
      } label: {
        Image(systemName: "ellipsis.circle")
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      .help("Add a project, rename, change how it tracks, or delete")
    }
    .contextMenu { items }
  }

  @ViewBuilder private var items: some View {
    Button("New Project in \(organization.name)…") {
      NewProjectPrompt.run(create: { model.create(named: $0, in: organization.id) })
    }
    Button("Rename…") { OrganizationPrompt.rename(organization, model: model) }
    Toggle(
      "Tracks Itself (Personal)",
      isOn: Binding(
        get: { organization.tracking == .auto },
        set: { model.setTracking(organization, to: $0 ? .auto : .shift) }))
    Divider()
    Button("Delete…", role: .destructive, action: onDelete)
      .disabled(model.organizations.count < 2)
  }

  static func deleteMessage(model: ProjectsModel, organization: ShiftStore.Organization) -> String {
    let count = model.projects(in: organization).count
    let to = model.successor(of: organization)?.name ?? "another organization"
    switch count {
    case 0: return "It has no projects."
    case 1: return "Its project and its time move to \(to)."
    default: return "Its \(count) projects and their time move to \(to)."
    }
  }
}

/// Asking for an organization's name, and whether it tracks itself.
enum OrganizationPrompt {
  static func create(model: ProjectsModel) {
    let alert = NSAlert()
    alert.messageText = "New Organization"
    alert.informativeText =
      "A company you work for shares the shift with the others: clocking in and out, breaks, and the weekly goal. Your own projects can track themselves instead, from the window you're in, and never count as worked time."
    let field = NSTextField(frame: NSRect(x: 0, y: 30, width: 280, height: 24))
    field.placeholderString = "Name"
    let auto = NSButton(
      checkboxWithTitle: "Tracks itself (personal, no shift)", target: nil, action: nil)
    auto.frame = NSRect(x: 0, y: 0, width: 280, height: 20)
    let box = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 54))
    box.addSubview(field)
    box.addSubview(auto)
    alert.accessoryView = box
    alert.addButton(withTitle: "Add")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    model.createOrganization(named: field.stringValue, tracking: auto.state == .on ? .auto : .shift)
  }

  static func rename(_ organization: ShiftStore.Organization, model: ProjectsModel) {
    let alert = NSAlert()
    alert.messageText = "Rename \(organization.name)"
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.stringValue = organization.name
    alert.accessoryView = field
    alert.addButton(withTitle: "Rename")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    model.rename(organization, to: field.stringValue)
  }
}

struct ProjectRow: View {
  let model: ProjectsModel
  let project: ShiftStore.Project
  /// Asks to delete it.
  let onDelete: () -> Void

  @State private var name = ""
  @State private var hovered = false
  @FocusState private var nameFocused: Bool

  var body: some View {
    let usage = model.usage(of: project.id)
    let workspaces = model.workspaces(of: project.id)

    HStack(spacing: 12) {
      SwatchButton(model: model, project: project)

      VStack(alignment: .leading, spacing: 2) {
        TextField("Name", text: $name)
          .textFieldStyle(.plain)
          .font(.body.weight(.medium))
          .focused($nameFocused)
          .onSubmit(commit)
        let client = project.clientId.flatMap { model.client($0)?.name }
        let links = model.links(of: project.id)
        if client != nil || !workspaces.isEmpty || !links.isEmpty {
          HStack(spacing: 10) {
            if let client { Text(client) }
            if !workspaces.isEmpty {
              Label(workspaces.map(\.name).joined(separator: ", "), systemImage: "folder")
                .labelStyle(.titleAndIcon)
                .help("Workspaces")
            }
            if !links.isEmpty {
              Label(links.map(LinkName.name).joined(separator: ", "), systemImage: "link")
                .labelStyle(.titleAndIcon)
                .help(
                  "Auto-switch tracks this project in "
                    + links.map(LinkName.detail).joined(separator: ", "))
            }
          }
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
        }
      }

      Spacer(minLength: 12)

      VStack(alignment: .trailing, spacing: 2) {
        if let usage {
          Text(TimesheetFormat.duration(TimeInterval(usage.seconds)))
            .font(.system(.body, design: .rounded).weight(.medium))
            .monospacedDigit()
          Text("Last used \(Self.lastUsed(usage.lastUsed))")
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
          Text("No time yet")
            .foregroundStyle(.tertiary)
        }
      }

      LinkMenu(model: model, project: project)
        .opacity(hovered ? 1 : 0)
        .accessibilityHidden(!hovered)

      Button(action: onDelete) {
        Image(systemName: "trash").foregroundStyle(.secondary)
      }
      .buttonStyle(.borderless)
      .help("Delete this project")
      .opacity(hovered ? 1 : 0)
      .accessibilityHidden(!hovered)
    }
    // One height for every row, caption line or not. The list measures a
    // row once, so a row that gains or loses its caption (a link added or
    // moved) would keep its old height and clip or float.
    .frame(height: 38)
    .padding(.vertical, 4)
    .contentShape(Rectangle())
    .onHover { hovered = $0 }
    .contextMenu {
      Button("Rename") { nameFocused = true }
      LinkMenu.items(model: model, project: project)
      if model.organizations.count > 1 {
        Menu("Move To") {
          ForEach(model.organizations) { org in
            Button(org.isPersonal ? "\(org.name) (personal)" : org.name) {
              model.move(project, to: org)
            }
            .disabled(model.organizationOf(project)?.id == org.id)
          }
        }
      }
      Divider()
      Button("Delete…", role: .destructive, action: onDelete)
    }
    .onAppear { name = project.name }
    .onChange(of: project.name) { _, new in
      if !nameFocused { name = new }
    }
    .onChange(of: nameFocused) { _, focused in
      if !focused { commit() }
    }
  }

  private func commit() {
    if !model.rename(project, to: name) { name = project.name }
  }

  static func lastUsed(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
    if calendar.isDate(date, inSameDayAs: now) { return "today" }
    if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: y) {
      return "yesterday"
    }
    if calendar.isDate(date, equalTo: now, toGranularity: .year) {
      return date.formatted(.dateTime.month(.abbreviated).day())
    }
    return date.formatted(.dateTime.month(.abbreviated).day().year())
  }

  static func deleteMessage(usage: ShiftStore.Usage?, workspaces: [ShiftStore.Workspace]) -> String {
    var parts: [String] = []
    if let usage, usage.seconds > 0 {
      parts.append(
        "Its \(TimesheetFormat.duration(TimeInterval(usage.seconds))) of time stays on your timesheet, under No project."
      )
    } else {
      parts.append("It has no time recorded.")
    }
    if !workspaces.isEmpty {
      parts.append(
        workspaces.count == 1
          ? "Its workspace \u{201C}\(workspaces[0].name)\u{201D} is deleted too."
          : "Its \(workspaces.count) workspaces are deleted too.")
    }
    return parts.joined(separator: " ")
  }
}

/// A project's color; click to pick another.
struct SwatchButton: View {
  let model: ProjectsModel
  let project: ShiftStore.Project

  @State private var picking = false
  @State private var hovered = false

  var body: some View {
    let color = ProjectColor.color(project.id, in: model)
    Button { picking = true } label: {
      Circle()
        .fill(color)
        .frame(width: 18, height: 18)
        .overlay(Circle().strokeBorder(.primary.opacity(hovered ? 0.35 : 0.1), lineWidth: 1))
        .padding(3)
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .help("Change color")
    .accessibilityLabel("Color")
    .popover(isPresented: $picking, arrowEdge: .bottom) {
      ColorChoices(model: model, project: project)
    }
  }
}

/// The palette, the project's default, and any color at all.
struct ColorChoices: View {
  let model: ProjectsModel
  let project: ShiftStore.Project

  var body: some View {
    let current = ProjectColor.color(project.id, in: model)
    VStack(alignment: .leading, spacing: 12) {
      LazyVGrid(columns: Array(repeating: GridItem(.fixed(26), spacing: 8), count: 4), spacing: 8) {
        ForEach(ProjectColor.paletteHex, id: \.self) { hex in
          let chosen = project.color?.caseInsensitiveCompare(hex) == .orderedSame
          Button { model.setColor(project, to: hex) } label: {
            Circle()
              .fill(ProjectColor.parse(hex)!)
              .frame(width: 22, height: 22)
              .padding(2)
              .overlay(Circle().strokeBorder(chosen ? Color.primary : .clear, lineWidth: 2))
              .contentShape(Circle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(hex)
        }
      }
      Divider()
      Button("Custom Color…") {
        CustomColor.shared.pick(NSColor(current)) { [model, project] in
          model.setColor(project, to: ProjectColor.hex(Color(nsColor: $0)))
        }
      }
      .buttonStyle(.link)
      if project.color != nil {
        Button("Use Default Color") { model.setColor(project, to: nil) }
          .buttonStyle(.link)
      }
    }
    .padding(14)
    .fixedSize()
  }
}

/// The system color panel, applying what's picked to one project. Outlives
/// the popover that opened it.
@MainActor
final class CustomColor: NSObject {
  static let shared = CustomColor()
  private var apply: ((NSColor) -> Void)?

  func pick(_ initial: NSColor, apply: @escaping (NSColor) -> Void) {
    self.apply = nil
    let panel = NSColorPanel.shared
    panel.showsAlpha = false
    panel.isContinuous = true
    panel.color = initial
    self.apply = apply
    panel.setTarget(self)
    panel.setAction(#selector(changed(_:)))
    panel.makeKeyAndOrderFront(nil)
  }

  @objc private func changed(_ panel: NSColorPanel) { apply?(panel.color) }
}

/// Linking a project to the repos, folders, apps, keywords, and ticket
/// prefixes auto-switch tracks it by. A repo can link to several projects.
struct LinkMenu: View {
  let model: ProjectsModel
  let project: ShiftStore.Project

  var body: some View {
    Menu {
      Self.items(model: model, project: project)
    } label: {
      Image(systemName: "link")
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("Link repos, folders, an app, keywords, or a ticket prefix, or unlink them")
  }

  @ViewBuilder static func items(model: ProjectsModel, project: ShiftStore.Project) -> some View {
    Button("Link Repos or Folders…") {
      let dirs = pickDirectories()
      if !dirs.isEmpty { model.link(dirs: dirs, to: project.id) }
    }
    Button("Link Repos in a Folder…") {
      if let folder = pickFolder(for: project.name) {
        model.sheet = .repos(
          project: project.id, folder: folder, choices: model.repos(in: folder, for: project.id))
      }
    }
    Button("Link App…") {
      if let app = pick(directory: false), let id = Bundle(path: app)?.bundleIdentifier {
        model.link(app: id, to: project.id)
      }
    }
    Button("Edit Keywords…") {
      if let words = askKeywords(for: project.name, current: model.keywords(of: project.id)) {
        model.setKeywords(words, of: project.id)
      }
    }
    Button("Add Ticket Prefix…") {
      if let prefix = askTicketPrefix(for: project.name) {
        model.link(ticketPrefix: prefix, to: project.id)
      }
    }
    let links = model.links(of: project.id)
    if !links.isEmpty {
      Menu("Unlink") {
        ForEach(links) { link in
          Button(LinkName.detail(link)) { model.unlink(link) }
        }
        Divider()
        let keywords = links.filter { $0.provider == "keyword" }
        if keywords.count > 1 {
          Button("All \(keywords.count) Keywords") { model.unlink(keywords) }
        }
        Button("Choose Several…") { model.sheet = .links(project: project.id) }
      }
    }
  }

  /// The project's keywords as a list to edit: words or phrases that name
  /// it in a window's title, one a line (commas split them too). Deleting
  /// a line unlinks it. Nil if cancelled or unchanged.
  private static func askKeywords(for name: String, current: [String]) -> String? {
    let alert = NSAlert()
    alert.messageText = "Keywords for \(name)"
    alert.informativeText =
      "When a window's title has one of these, like a Rex session or tab named for the project, auto-switch tracks \(name). They beat a repo's links. One a line: add lines to link more, delete a line to unlink it. A list pasted in works, commas too."
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 110))
    scroll.hasVerticalScroller = true
    scroll.borderType = .bezelBorder
    let text = NSTextView(frame: scroll.contentView.bounds)
    text.isRichText = false
    text.isAutomaticQuoteSubstitutionEnabled = false
    text.isAutomaticDashSubstitutionEnabled = false
    text.isAutomaticTextReplacementEnabled = false
    text.font = .systemFont(ofSize: NSFont.systemFontSize)
    text.autoresizingMask = [.width]
    text.isVerticallyResizable = true
    text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
    text.textContainer?.widthTracksTextView = true
    let before = current.joined(separator: "\n")
    text.string = before.isEmpty ? "" : before + "\n"
    scroll.documentView = text
    alert.accessoryView = scroll
    alert.addButton(withTitle: "Save")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = text
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let words = text.string.trimmingCharacters(in: .whitespacesAndNewlines)
    return words == before ? nil : words
  }

  /// A ticket prefix, like ABC for tickets ABC-123.
  private static func askTicketPrefix(for name: String) -> String? {
    let alert = NSAlert()
    alert.messageText = "Add a ticket prefix for \(name)"
    alert.informativeText =
      "When the Rex tab or session you're on has a ticket with this prefix, like ABC-123 for ABC, auto-switch tracks \(name), and the ticket labels the time. It beats keywords."
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.placeholderString = "ABC"
    alert.accessoryView = field
    alert.addButton(withTitle: "Add")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let prefix = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    return prefix.isEmpty ? nil : prefix
  }

  /// Repos or folders, as many as you pick (⌘-click several in one
  /// folder).
  private static func pickDirectories() -> [String] {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = true
    panel.message =
      "Choose repos or folders; ⌘-click to pick several. Auto-switch tracks this project in each."
    panel.prompt = "Link"
    guard panel.runModal() == .OK else { return [] }
    return panel.urls.map(\.path)
  }

  /// A folder holding repos, to pick which to link.
  private static func pickFolder(for name: String) -> String? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.message = "Choose a folder of repos, like ~/code. Next, tick the ones that are \(name)'s."
    panel.prompt = "Choose"
    guard panel.runModal() == .OK else { return nil }
    return panel.url?.path
  }

  /// A folder, or an app in Applications.
  private static func pick(directory: Bool) -> String? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = directory
    panel.canChooseFiles = !directory
    panel.allowsMultipleSelection = false
    if directory {
      panel.message = "Choose a repo or folder. Auto-switch tracks this project in it."
      panel.prompt = "Link"
    } else {
      panel.message = "Choose an app. Auto-switch tracks this project in it."
      panel.prompt = "Link"
      panel.allowedContentTypes = [.applicationBundle]
      panel.directoryURL = URL(fileURLWithPath: "/Applications")
    }
    guard panel.runModal() == .OK else { return nil }
    return panel.url?.path
  }
}

/// How a link reads: a repo by name, a folder by name, an app by its name,
/// a keyword in quotes, a ticket prefix as its tickets start.
enum LinkName {
  static func name(_ link: ShiftStore.Link) -> String {
    switch link.provider {
    case "app": return appName(link.externalId)
    case "keyword": return "“\(link.externalId)”"
    case "ticket": return "\(link.externalId)-…"
    case "situ": return "Situ \(link.kind)"
    default: return (link.externalId as NSString).lastPathComponent
    }
  }

  /// The whole of it: `github.com/o/r`, a folder's path, an app's name.
  static func detail(_ link: ShiftStore.Link) -> String {
    switch link.provider {
    case "app": return appName(link.externalId)
    case "keyword": return "Keyword “\(link.externalId)”"
    case "ticket": return "Tickets \(link.externalId)-…"
    case "situ": return "Situ \(link.kind) \(link.externalId)"
    case "folder": return (link.externalId as NSString).abbreviatingWithTildeInPath
    default: return link.externalId
    }
  }

  static func appName(_ bundleID: String) -> String {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
      return bundleID
    }
    return FileManager.default.displayName(atPath: url.path)
      .replacingOccurrences(of: ".app", with: "")
  }
}

/// Every link of a project, grouped, to unlink several at once: select
/// them (⌘- or ⇧-click) and press Unlink or Delete.
struct LinksSheet: View {
  let model: ProjectsModel
  let project: UUID
  @State private var selection: Set<String> = []
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    let links = model.links(of: project)
    VStack(alignment: .leading, spacing: 12) {
      Text("Links for \(model.project(project)?.name ?? "this project")")
        .font(.headline)
      List(selection: $selection) {
        ForEach(Self.groups, id: \.title) { group in
          let these = links.filter { group.providers.contains($0.provider) }
          if !these.isEmpty {
            Section(group.title) {
              ForEach(these) { link in
                Text(LinkName.detail(link))
                  .lineLimit(1)
                  .truncationMode(.middle)
                  .tag(link.id)
              }
            }
          }
        }
      }
      .frame(minHeight: 220)
      .onDeleteCommand(perform: unlinkSelected)
      .overlay {
        if links.isEmpty { Text("Nothing's linked.").foregroundStyle(.tertiary) }
      }
      HStack {
        Button("Select All Keywords") {
          selection = Set(links.filter { $0.provider == "keyword" }.map(\.id))
        }
        .disabled(!links.contains { $0.provider == "keyword" })
        Spacer()
        Button("Done") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button(selection.count > 1 ? "Unlink \(selection.count)" : "Unlink", action: unlinkSelected)
          .keyboardShortcut(.defaultAction)
          .disabled(selection.isEmpty)
      }
    }
    .padding(16)
    .frame(width: 420, height: 380)
  }

  private func unlinkSelected() {
    model.unlink(model.links(of: project).filter { selection.contains($0.id) })
    selection = []
  }

  private struct Group: Hashable {
    var title: String
    var providers: Set<String>
  }

  /// Links by kind, in the order the menu adds them.
  private static let groups: [Group] = [
    Group(title: "Repos and Folders", providers: ["git", "folder", "situ"]),
    Group(title: "Apps", providers: ["app"]),
    Group(title: "Keywords", providers: ["keyword"]),
    Group(title: "Ticket Prefixes", providers: ["ticket"]),
  ]
}

/// The repos in a folder, to tick and link to a project at once. Ones
/// already linked to it are ticked and can't be unticked here.
struct RepoSheet: View {
  let model: ProjectsModel
  let project: UUID
  let folder: String
  let choices: [ProjectsModel.RepoChoice]
  @State private var picked: Set<String> = []
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    let name = model.project(project)?.name ?? "this project"
    let open = choices.filter { !$0.linked }
    VStack(alignment: .leading, spacing: 12) {
      Text("Link repos in \((folder as NSString).abbreviatingWithTildeInPath)")
        .font(.headline)
      Text("Tick the ones that are \(name)'s. Auto-switch tracks \(name) in each.")
        .font(.callout)
        .foregroundStyle(.secondary)
      List {
        ForEach(choices) { choice in
          Toggle(
            isOn: Binding(
              get: { choice.linked || picked.contains(choice.path) },
              set: { on in
                if on { picked.insert(choice.path) } else { picked.remove(choice.path) }
              })
          ) {
            HStack {
              Text(choice.name)
              Spacer()
              if choice.linked {
                Text("Linked").foregroundStyle(.tertiary)
              } else if let other = choice.elsewhere {
                Text("Now \(other)'s")
                  .foregroundStyle(.secondary)
                  .help("Linking it here keeps it linked to \(other) too")
              }
            }
          }
          .toggleStyle(.checkbox)
          .disabled(choice.linked)
        }
      }
      .frame(minHeight: 220)
      .overlay {
        if choices.isEmpty {
          Text("No repos here: a repo is a folder with .git or situ.toml in it.")
            .foregroundStyle(.tertiary)
            .multilineTextAlignment(.center)
            .padding()
        }
      }
      HStack {
        Button(picked.count == open.count && !open.isEmpty ? "Select None" : "Select All") {
          picked = picked.count == open.count ? [] : Set(open.map(\.path))
        }
        .disabled(open.isEmpty)
        Spacer()
        Button("Cancel") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button(picked.count > 1 ? "Link \(picked.count)" : "Link") {
          model.link(dirs: choices.map(\.path).filter { picked.contains($0) }, to: project)
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(picked.isEmpty)
      }
    }
    .padding(16)
    .frame(width: 440, height: 420)
  }
}
