import Foundation
import Observation

/// What the project views need to name and color a project.
protocol ProjectNames {
  func project(_ id: UUID) -> ShiftStore.Project?
  /// The project's place among all projects, for its default color.
  func rank(of project: UUID) -> Int?
}

extension Array where Element == ShiftStore.Project {
  /// A project's place among these, oldest first, so a default color stays
  /// put as projects are added. Ids are UUIDv7, so they sort by creation.
  func rank(of project: UUID) -> Int? {
    map(\.id).sorted { $0.uuidString < $1.uuidString }.firstIndex(of: project)
  }
}

/// Projects by organization, for menus: each organization's in turn, with
/// its name when there's more than one. A project whose organization is
/// gone goes with the first on the shift, as the core has it.
struct ProjectGroup: Identifiable {
  /// The organization's; nil for projects none has.
  var id: UUID?
  /// Nil when everything's in one group.
  var title: String?
  var projects: [ShiftStore.Project]

  static func of(
    _ projects: [ShiftStore.Project], in organizations: [ShiftStore.Organization]
  ) -> [ProjectGroup] {
    let fallback = organizations.first { $0.tracking == .shift } ?? organizations.first
    var groups = organizations.map { org in
      ProjectGroup(id: org.id, title: org.name, projects: [])
    }
    var loose: [ShiftStore.Project] = []
    for project in projects {
      let org =
        project.organizationId.flatMap { id in organizations.first { $0.id == id } } ?? fallback
      if let org, let i = groups.firstIndex(where: { $0.id == org.id }) {
        groups[i].projects.append(project)
      } else {
        loose.append(project)
      }
    }
    if !loose.isEmpty { groups.append(ProjectGroup(id: nil, title: nil, projects: loose)) }
    groups.removeAll { $0.projects.isEmpty }
    if groups.count == 1 { groups[0].title = nil }
    return groups
  }
}

/// Every project, to rename, recolor, or delete. The CLI and TUI see the
/// same ones.
@Observable final class ProjectsModel: ProjectNames {
  private(set) var list = ShiftStore.Projects()
  /// What's linked to each project: repos, folders, and apps.
  private(set) var links: [ShiftStore.Link] = []
  /// The last problem, shown until the next successful change.
  private(set) var error: String?
  /// The links sheet open over the projects, if any.
  var sheet: LinkSheet?

  /// A sheet for linking or unlinking several things at once.
  enum LinkSheet: Identifiable {
    /// Every link of a project, to unlink several.
    case links(project: UUID)
    /// The repos in a folder, to link several to a project.
    case repos(project: UUID, folder: String, choices: [RepoChoice])

    var id: String {
      switch self {
      case .links(let project): return "links/\(project)"
      case .repos(let project, let folder, _): return "repos/\(project)/\(folder)"
      }
    }
  }

  /// A repo (or Situ folder) found in a folder, to tick and link.
  struct RepoChoice: Identifiable, Hashable {
    var path: String
    var name: String
    /// Already linked to the project the sheet is for.
    var linked: Bool
    /// The other project it's linked to, if one is.
    var elsewhere: String?

    var id: String { path }
  }

  @ObservationIgnored let store: ShiftStore

  init(store: ShiftStore) {
    self.store = store
  }

  var projects: [ShiftStore.Project] { list.projects }

  func reload(now: Date = Date()) {
    do {
      let fresh = try store.projects(now: now)
      if fresh != list { list = fresh }
      let freshLinks = try store.links()
      if freshLinks != links { links = freshLinks }
    } catch {
      self.error = "Couldn't read your projects (\(error))."
    }
  }

  func project(_ id: UUID) -> ShiftStore.Project? { list.projects.first { $0.id == id } }
  func rank(of project: UUID) -> Int? { list.projects.rank(of: project) }
  func client(_ id: UUID) -> ShiftStore.Client? { list.clients.first { $0.id == id } }
  func usage(of project: UUID) -> ShiftStore.Usage? { list.usage.first { $0.projectId == project } }

  func workspaces(of project: UUID) -> [ShiftStore.Workspace] {
    list.workspaces.filter { $0.projectId == project }
  }

  /// Renames `project`. Returns whether the name was taken: an empty name
  /// or one another project has is refused.
  @discardableResult
  func rename(_ project: ShiftStore.Project, to name: String) -> Bool {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let project = self.project(project.id), name != project.name else { return true }
    guard !name.isEmpty else {
      error = "A project needs a name."
      return false
    }
    if let other = existing(named: name), other.id != project.id {
      error = "There's already a project called \u{201C}\(other.name)\u{201D}."
      return false
    }
    return write {
      try store.editProject(project.id, name: name, client: project.clientId, color: project.color)
    } != nil
  }

  /// Sets `project`'s color (`#rrggbb`), or nil to go back to its default.
  func setColor(_ project: ShiftStore.Project, to hex: String?) {
    guard let project = self.project(project.id), hex != project.color else { return }
    write {
      try store.editProject(project.id, name: project.name, client: project.clientId, color: hex)
    }
  }

  /// Deletes `project` and its workspaces; its time stays, unassigned.
  func delete(_ project: ShiftStore.Project) {
    write { try store.deleteProject(project.id) }
  }

  /// Creates a project in `organization` (nil: the default one), or
  /// returns the one that already has that name.
  @discardableResult
  func create(named name: String, in organization: UUID? = nil) -> UUID? {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return nil }
    if let existing = existing(named: name) { return existing.id }
    return write { try store.createProject(name: name, organization: organization) }
  }

  // MARK: Organizations

  var organizations: [ShiftStore.Organization] { list.organizations }

  func organization(_ id: UUID) -> ShiftStore.Organization? {
    list.organizations.first { $0.id == id }
  }

  /// Where new projects go, and a project without one belongs: the first
  /// organization on the shift, else the first.
  var defaultOrganization: ShiftStore.Organization? {
    list.organizations.first { $0.tracking == .shift } ?? list.organizations.first
  }

  func organizationOf(_ project: ShiftStore.Project) -> ShiftStore.Organization? {
    if let id = project.organizationId, let org = organization(id) { return org }
    return defaultOrganization
  }

  func projects(in organization: ShiftStore.Organization) -> [ShiftStore.Project] {
    list.projects.filter { self.organizationOf($0)?.id == organization.id }
  }

  /// Moves `project`, and its time, to `organization`.
  func move(_ project: ShiftStore.Project, to organization: ShiftStore.Organization) {
    guard organizationOf(project)?.id != organization.id else { return }
    write { try store.moveProject(project.id, to: organization.id) }
  }

  /// Adds an organization. Nil if the name is empty or taken.
  @discardableResult
  func createOrganization(named name: String, tracking: ShiftStore.Tracking) -> UUID? {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else {
      error = "An organization needs a name."
      return nil
    }
    if let other = existingOrganization(named: name) {
      error = "There's already an organization called \u{201C}\(other.name)\u{201D}."
      return nil
    }
    return write { try store.createOrganization(name: name, tracking: tracking) }
  }

  /// Renames `organization`. False if the name is empty or taken.
  @discardableResult
  func rename(_ organization: ShiftStore.Organization, to name: String) -> Bool {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let org = self.organization(organization.id), name != org.name else { return true }
    guard !name.isEmpty else {
      error = "An organization needs a name."
      return false
    }
    if let other = existingOrganization(named: name), other.id != org.id {
      error = "There's already an organization called \u{201C}\(other.name)\u{201D}."
      return false
    }
    return write {
      try store.editOrganization(org.id, name: name, tracking: org.tracking, color: org.color)
    } != nil
  }

  /// Puts `organization` on the shift, or has it track itself: its time is
  /// then personal, never worked.
  func setTracking(_ organization: ShiftStore.Organization, to tracking: ShiftStore.Tracking) {
    guard let org = self.organization(organization.id), org.tracking != tracking else { return }
    write { try store.editOrganization(org.id, name: org.name, tracking: tracking, color: org.color) }
  }

  /// Where a deleted organization's projects go: the first other one on
  /// the shift, else the first other. Nil for the only one.
  func successor(of organization: ShiftStore.Organization) -> ShiftStore.Organization? {
    let others = list.organizations.filter { $0.id != organization.id }
    return others.first { $0.tracking == .shift } ?? others.first
  }

  /// Deletes `organization`; its projects and their time move to its
  /// successor.
  func delete(_ organization: ShiftStore.Organization) {
    guard let to = successor(of: organization) else {
      error = "\(organization.name) is the only organization."
      return
    }
    write { try store.deleteOrganization(organization.id, moveTo: to.id) }
  }

  private func existingOrganization(named name: String) -> ShiftStore.Organization? {
    list.organizations.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
  }

  func clearError() { error = nil }

  func links(of project: UUID) -> [ShiftStore.Link] {
    links.filter { $0.projectId == project }
  }

  /// Links the repo or folder at `dir` to `project`. Returns what it linked
  /// by: its Situ ids, its git remote, or its path.
  @discardableResult
  func link(dir: String, to project: UUID) -> ShiftStore.Via? {
    write { try store.link(dir: dir, to: .init(project: project)) }
  }

  func link(app bundleID: String, to project: UUID) {
    write { try store.link(app: bundleID, to: .init(project: project)) }
  }

  /// Links a keyword to `project`: a window titled with it, like a Rex
  /// session or tab, is the project's. False if it can't be one.
  @discardableResult
  func link(keyword: String, to project: UUID) -> Bool {
    let word = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !word.isEmpty, word.utf8.count <= 64, !word.contains(where: \.isNewline) else {
      error = "A keyword is 1 to 64 characters on one line."
      return false
    }
    return write { try store.link(keyword: word, to: .init(project: project)) } != nil
  }

  /// Links each keyword in `text`, a pasted list (one a line, or split at
  /// commas), to `project`. False if none could be one; ones that can't
  /// (too long) are skipped, and said so.
  @discardableResult
  func link(keywords text: String, to project: UUID) -> Bool {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
    guard let kept = write({ try store.link(keywords: text, to: .init(project: project)) }) else {
      error = "A keyword is 1 to 64 characters; put each on its own line or between commas."
      return false
    }
    if kept.skipped > 0 {
      error =
        "Added \(kept.added), and skipped \(kept.skipped) over 64 characters."
    }
    return true
  }

  /// `project`'s keywords, as kept (trimmed, lowercase).
  func keywords(of project: UUID) -> [String] {
    links(of: project).filter { $0.provider == "keyword" }.map(\.externalId)
  }

  /// Makes `text` (one a line, or split at commas) the whole list of
  /// `project`'s keywords: ones left out are unlinked from it, new ones
  /// linked. Other projects keep theirs.
  @discardableResult
  func setKeywords(_ text: String, of project: UUID) -> Bool {
    guard let change = write({ try store.setKeywords(text, of: project) }) else { return false }
    if change.skipped > 0 {
      error = "Skipped \(change.skipped) over 64 characters."
    }
    return true
  }

  /// Unlinks each of `links` from its project.
  func unlink(_ links: [ShiftStore.Link]) {
    guard !links.isEmpty else { return }
    write { for link in links { try store.unlink(link) } }
  }

  /// Links each folder in `dirs` to `project`, as `link(dir:to:)` does.
  /// Returns how many it linked.
  @discardableResult
  func link(dirs: [String], to project: UUID) -> Int {
    var linked = 0
    var failed: [String] = []
    for dir in dirs {
      do {
        _ = try store.link(dir: dir, to: .init(project: project))
        linked += 1
      } catch {
        failed.append((dir as NSString).lastPathComponent)
      }
    }
    reload()
    error = failed.isEmpty ? nil : "Couldn't link \(failed.joined(separator: ", "))."
    return linked
  }

  /// The repos in `folder`, one level down (a folder with `.git` or a Situ
  /// `situ.toml`), by name; `folder` itself if it's one and holds none.
  func repos(in folder: String, for project: UUID) -> [RepoChoice] {
    let fm = FileManager.default
    func isRepo(_ path: String) -> Bool {
      fm.fileExists(atPath: (path as NSString).appendingPathComponent(".git"))
        || fm.fileExists(atPath: (path as NSString).appendingPathComponent("situ.toml"))
    }
    var paths: [String] = []
    for name in (try? fm.contentsOfDirectory(atPath: folder)) ?? [] where !name.hasPrefix(".") {
      let path = (folder as NSString).appendingPathComponent(name)
      var dir: ObjCBool = false
      if fm.fileExists(atPath: path, isDirectory: &dir), dir.boolValue, isRepo(path) {
        paths.append(path)
      }
    }
    if paths.isEmpty && isRepo(folder) { paths = [folder] }
    return paths.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { path in
      let target = (try? store.place(dir: path, app: nil))?.target
      let other = target.flatMap { $0.project == project ? nil : self.project($0.project)?.name }
      return RepoChoice(
        path: path, name: (path as NSString).lastPathComponent,
        linked: target?.project == project, elsewhere: other)
    }
  }

  /// Links a ticket prefix (ABC) to `project`: a ticket like ABC-123 in a
  /// Rex tab or session tracks it. False if it can't be one.
  @discardableResult
  func link(ticketPrefix prefix: String, to project: UUID) -> Bool {
    guard let pre = Self.ticketPrefix(prefix) else {
      error = "A ticket prefix is a letter, then letters, digits, or underscores, like ABC."
      return false
    }
    return write { try store.link(ticketPrefix: pre, to: .init(project: project)) } != nil
  }

  /// `raw` as a ticket prefix, as the core keeps it: trimmed, uppercase,
  /// without a dash at the end; nil if it can't be one (a letter, then 1 to
  /// 15 letters, digits, or underscores).
  static func ticketPrefix(_ raw: String) -> String? {
    var word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while word.hasSuffix("-") { word.removeLast() }
    guard (2...16).contains(word.count), let first = word.first, first.isASCII, first.isLetter,
      word.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") })
    else { return nil }
    return word.uppercased()
  }

  /// Removes `link` from its project; other projects linked to the same
  /// repo, folder, or app keep theirs.
  func unlink(_ link: ShiftStore.Link) {
    write { try store.unlink(link) }
  }

  private func existing(named name: String) -> ShiftStore.Project? {
    list.projects.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
  }

  /// Runs a store write, then reloads; a failure is shown, not thrown.
  @discardableResult
  private func write<T>(_ body: () throws -> T) -> T? {
    do {
      let value = try body()
      error = nil
      reload()
      return value
    } catch {
      self.error = "Couldn't save that change (\(error))."
      reload()
      return nil
    }
  }
}
