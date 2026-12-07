import Foundation

/// When lunch has to happen, counted in time worked. California, for one,
/// requires an unpaid meal break to start before the end of the fifth hour
/// of work; this lets you set your own window instead of building in one
/// state's rules.
struct LunchRule: Codable, Equatable {
  var isEnabled = false
  /// Worked time before lunch is worth taking.
  var earliest: TimeInterval = 3 * 3600
  /// Worked time lunch has to start by.
  var latest: TimeInterval = 5 * 3600
  /// Shorter breaks are rests, not lunch. Reminders are alarms.
  var minimum: TimeInterval = 30 * 60
  /// An SF Symbol for lunch; nil for the fork and knife.
  var icon: String?
  /// Whether starting and ending lunch from the menu bar offers the clock
  /// links, as Clock Out and Clock In do. Lunch is usually clocked out for.
  var clockLink = true

  init() {}

  /// The symbol lunch shows.
  var symbol: String { BreakIcon.symbol(icon, or: BreakIcon.lunch) }

  /// The rule, if it's on and makes sense.
  var active: LunchRule? {
    isEnabled && earliest >= 0 && earliest < latest && minimum > 0 ? self : nil
  }

  /// Where lunch falls on a shift, or nil if it's too short to need one.
  /// The core's `Lunch.plan`, for the menu bar's own shift.
  /// - Parameters:
  ///   - worked: the shift's work, not counting breaks: its length while
  ///     you're on it, what you actually worked once it's over.
  ///   - breaks: its breaks; the one in progress has no end.
  func plan(clockIn: Date, worked: TimeInterval, breaks: [LunchPlan.Span], now: Date) -> LunchPlan? {
    guard worked > latest else { return nil }
    // The first break that's lunch (see `takes`). Breaks before lunch push
    // the window later; lunch itself doesn't.
    var before: [(Date, Date)] = []
    var lunch: LunchPlan.Span?
    for b in breaks.sorted(by: { $0.start < $1.start }) {
      if takes(b, clockIn: clockIn, before: before, now: now) {
        lunch = b
        break
      }
      before.append((b.start, b.end ?? max(now, b.start)))
    }
    return LunchPlan(
      opens: ShiftTimes.afterWork(earliest, clockIn: clockIn, breaks: before),
      closes: ShiftTimes.afterWork(latest, clockIn: clockIn, breaks: before),
      lunch: lunch)
  }

  /// Whether `b`, with the breaks `before` it, is lunch: long enough (or the
  /// one you're on), and started in the window, planned ahead or not. One
  /// before the window opens is a rest. One after it closes is a late lunch
  /// once you've started it, unless it's a one-off break, which is
  /// something else, like the dentist.
  private func takes(_ b: LunchPlan.Span, clockIn: Date, before: [(Date, Date)], now: Date) -> Bool {
    guard b.end.map({ $0.timeIntervalSince(b.start) >= minimum }) ?? true else { return false }
    if b.start < ShiftTimes.afterWork(earliest, clockIn: clockIn, breaks: before) { return false }
    if b.start <= ShiftTimes.afterWork(latest, clockIn: clockIn, breaks: before) { return true }
    return b.start <= now && !b.isOneOff
  }

  /// Why a lunch alarm won't ring on a shift with `plan`, for when it won't.
  func quietReason(_ plan: LunchPlan?) -> String {
    guard active != nil else { return "Lunch off" }
    guard let plan else { return "Not needed" }
    return plan.lunch?.end == nil ? "On break" : "Had lunch"
  }

  // Stored as whole minutes, so the TUI and CLI can read it without
  // fractions.
  private enum CodingKeys: String, CodingKey {
    case isEnabled = "enabled"
    case earliest = "earliest_mins"
    case latest = "latest_mins"
    case minimum = "minimum_mins"
    case icon
    case clockLink = "clock_link"
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = LunchRule()
    isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? defaults.isEnabled
    func minutes(_ key: CodingKeys) throws -> TimeInterval? {
      try c.decodeIfPresent(Int.self, forKey: key).map { TimeInterval($0 * 60) }
    }
    earliest = try minutes(.earliest) ?? defaults.earliest
    latest = try minutes(.latest) ?? defaults.latest
    minimum = try minutes(.minimum) ?? defaults.minimum
    icon = try c.decodeIfPresent(String.self, forKey: .icon)
    clockLink = try c.decodeIfPresent(Bool.self, forKey: .clockLink) ?? defaults.clockLink
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    func minutes(_ t: TimeInterval) -> Int { Int((t / 60).rounded()) }
    try c.encode(isEnabled, forKey: .isEnabled)
    try c.encode(minutes(earliest), forKey: .earliest)
    try c.encode(minutes(latest), forKey: .latest)
    try c.encode(minutes(minimum), forKey: .minimum)
    try c.encodeIfPresent(icon, forKey: .icon)
    try c.encode(clockLink, forKey: .clockLink)
  }
}

/// Lunch on one shift: the window it has to start in, and the break that
/// was lunch, if there's been one.
struct LunchPlan: Equatable {
  struct Span: Equatable {
    var start: Date
    /// nil while it's running.
    var end: Date?
    /// A one-off break, like the dentist: never a late lunch.
    var isOneOff = false
  }

  var opens: Date
  var closes: Date
  var lunch: Span?

  enum Status: Equatable {
    /// The window hasn't opened yet.
    case upcoming
    /// Time to take lunch.
    case open
    /// On lunch now.
    case onLunch
    case taken
    /// Lunch started after the window closed.
    case late
    /// The window closed with no lunch.
    case missed
  }

  func status(now: Date) -> Status {
    if let lunch {
      if lunch.end == nil { return .onLunch }
      return lunch.start > closes ? .late : .taken
    }
    if now < opens { return .upcoming }
    return now < closes ? .open : .missed
  }
}

extension ShiftTimes {
  /// When `seconds` of work since `clockIn` is done, with `breaks` not
  /// counting as work. The core's clock-out calculation, with any length.
  static func afterWork(_ seconds: TimeInterval, clockIn start: Date, breaks: [(Date, Date)])
    -> Date
  {
    let intervals = breaks.map {
      ShiftInterval(
        in_ts: Int64($0.0.timeIntervalSince1970), out_ts: Int64($0.1.timeIntervalSince1970))
    }
    let out = intervals.withUnsafeBufferPointer { buf in
      // The core's C function; the parameter is `start` so it isn't shadowed.
      clockIn(Int64(seconds.rounded()), Int64(start.timeIntervalSince1970), buf.baseAddress, buf.count)
    }
    return Date(timeIntervalSince1970: TimeInterval(out))
  }
}
