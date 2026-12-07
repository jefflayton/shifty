import Foundation

/// Sets your Teams status when a break starts and puts it back when it
/// ends, as Settings > Breaks > Teams Status says. The app calls `update`
/// every couple of seconds. What it set is kept in UserDefaults, so a
/// relaunch during a break still puts it back.
@MainActor
final class TeamsStatusController {
  /// The last thing that went wrong, for Settings; cleared when it works.
  nonisolated static let problemKey = "teams.status.problem"
  private static let appliedKey = "teams.status.applied"

  private let preferences: Preferences
  private let defaults: UserDefaults
  private var follower: TeamsStatusFollower
  /// A set or a put back is running.
  private var busy = false

  init(preferences: Preferences, defaults: UserDefaults = .standard) {
    self.preferences = preferences
    self.defaults = defaults
    follower = TeamsStatusFollower(
      applied: defaults.string(forKey: Self.appliedKey).flatMap(TeamsStatusMethod.init))
  }

  func update(onBreak: Bool) {
    guard !busy,
      let step = follower.next(
        enabled: preferences.teamsStatus, onBreak: onBreak,
        status: preferences.teamsBreakStatus, method: preferences.teamsStatusMethod)
    else { return }
    save()
    busy = true
    Task { @MainActor in
      defer { busy = false }
      do {
        switch step {
        case .set(let status, let method):
          try await set(status, method: method)
          follower.didSet(method)
          save()
          log("teams status:", status.label)
        case .restore(let method):
          try await restore(method)
          log("teams status: back")
        }
        defaults.removeObject(forKey: Self.problemKey)
      } catch {
        log("teams status:", error)
        let when = Date().formatted(date: .omitted, time: .shortened)
        let what: String
        if case .set = step { what = "set" } else { what = "put back" }
        defaults.set(
          "Couldn't \(what) your Teams status at \(when): \(error.localizedDescription)",
          forKey: Self.problemKey)
      }
    }
  }

  private func set(_ status: TeamsBreakStatus, method: TeamsStatusMethod) async throws {
    switch method {
    case .teamsApp:
      try await TeamsApp.run(status.command)
    case .microsoft365:
      try await GraphPresence.shared.set(
        status, clientID: preferences.graphClientID, tenant: preferences.graphTenant)
    }
  }

  private func restore(_ method: TeamsStatusMethod) async throws {
    switch method {
    case .teamsApp:
      try await TeamsApp.run(TeamsBreakStatus.backCommand)
    case .microsoft365:
      try await GraphPresence.shared.clear(
        clientID: preferences.graphClientID, tenant: preferences.graphTenant)
    }
  }

  private func save() {
    defaults.set(follower.applied?.rawValue, forKey: Self.appliedKey)
  }
}
