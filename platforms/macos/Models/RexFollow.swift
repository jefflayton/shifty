import Foundation

/// Following Rex's tabs and sessions, which its window's title can't always
/// tell: a session on a remote host runs its shells there, so the prompt
/// hook never reaches this Mac, and switching side tabs shows no prompt.
/// Shifty runs the `rex do` script from `shifty hook rex` on this Mac, once
/// for this Mac's Rex server and once for each remote host. The script
/// hears the tab and session you switch to in the Rex app on this Mac, and
/// nothing else (not the iPhone app, the `rex` command, or agents working
/// in other sessions), and records them in the store
/// (`ShiftStore.rexFocus`). Auto switch reads keywords in the tab, then
/// the session.
enum RexFollow {
  static let bundleID = "com.superlogical.rex"

  /// Whether `app` is Rex, or part of it (Rex Server).
  static func isRex(_ app: String?) -> Bool {
    guard let app else { return false }
    return app == bundleID || app.hasPrefix(bundleID + ".")
  }

  /// Host labels (from `rex hosts`) in `text`, split at commas and spaces,
  /// each once, in order.
  static func hosts(_ text: String) -> [String] {
    var out: [String] = []
    for part in text.split(whereSeparator: { $0 == "," || $0.isWhitespace }) {
      let host = String(part)
      if !out.contains(host) { out.append(host) }
    }
    return out
  }

  /// The servers to listen to: this Mac's (nil), then each host's.
  static func servers(hosts: [String]) -> [String?] {
    [nil] + hosts.map { Optional($0) }
  }

  /// The `rex` arguments that run `script` on this Mac for every session on
  /// `server` (nil for this Mac's), calling `cli` with what it hears. It
  /// never starts a server that isn't running.
  static func arguments(script: String, server: String?, cli: String) -> [String] {
    var args = ["--autostart=false"]
    if let server { args += ["-S", server] }
    args += ["do", script, "--all", "shifty=\(cli)"]
    if let server { args.append("server=\(server)") }
    return args
  }

  /// The titles to match keywords in, in turn: with Rex in front, the tab
  /// the script last heard, then its session, so the tab you're on picks
  /// before its session does; else the window's own title.
  static func titles(app: String?, window: String?, focus: ShiftStore.RexFocus?) -> [String] {
    guard isRex(app), let focus, !focus.title.isEmpty else { return window.map { [$0] } ?? [] }
    var out: [String] = []
    for part in [focus.window, focus.session] where !part.isEmpty && !out.contains(part) {
      out.append(part)
    }
    return out
  }

  /// The title to show and name things by: with Rex in front, the tab and
  /// session the script last heard, else the window's own.
  static func title(app: String?, window: String?, focus: ShiftStore.RexFocus?) -> String? {
    guard isRex(app), let focus, !focus.title.isEmpty else { return window }
    return focus.title
  }

  /// The place for `dir` in `app`, matching keywords in each of `titles`
  /// in turn: the first title with a keyword (or, with `tickets`, a ticket
  /// whose prefix a project has) picks, and is the title returned, so a
  /// Rex tab's keyword beats its session's. With none in any, the place by
  /// `dir` and `app` alone, titled `shown`.
  ///
  /// With `tickets`, the place's `ticket` is the first ticket number in any
  /// of `titles` (a tab's before its session's), the label the work takes,
  /// unless its prefix names another project than the one picked.
  static func place(
    _ store: ShiftStore, dir: String?, app: String?, titles: [String], shown: String?,
    tickets: Bool = false
  ) throws -> (place: ShiftStore.Place, title: String?) {
    var picked: (place: ShiftStore.Place, title: String?)?
    var last: ShiftStore.Place?
    var ticket: (number: String, from: ShiftStore.Place)?
    for title in titles {
      let found = try store.place(dir: dir, app: app, title: title, tickets: tickets)
      if ticket == nil, let number = found.ticket { ticket = (number: number, from: found) }
      if picked == nil, found.via == .keyword || found.via == .ticket {
        picked = (place: found, title: Optional(title))
      }
      last = found
      if picked != nil, ticket != nil || !tickets { break }
    }
    var out: (place: ShiftStore.Place, title: String?)
    if let picked {
      out = picked
    } else {
      let base = try last ?? store.place(dir: dir, app: app, title: nil)
      out = (place: base, title: shown)
    }
    out.place.ticket = nil
    if let ticket, ticket.from.via != .ticket || ticket.from.target == out.place.target {
      out.place.ticket = ticket.number
    }
    return out
  }
}
