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
  /// in turn: the first title with a keyword picks, and is the title
  /// returned, so a Rex tab's keyword beats its session's. With no keyword
  /// in any, the place by `dir` and `app` alone, titled `shown`.
  static func place(
    _ store: ShiftStore, dir: String?, app: String?, titles: [String], shown: String?
  ) throws -> (place: ShiftStore.Place, title: String?) {
    var last: ShiftStore.Place?
    for title in titles {
      let found = try store.place(dir: dir, app: app, title: title)
      if found.via == .keyword { return (found, title) }
      last = found
    }
    return (try last ?? store.place(dir: dir, app: app, title: nil), shown)
  }
}
